import Foundation
import Metal

/// Rows are append-only. Trial packing never changes a live texture.
private struct Shelf {
    var x = 0, y = 0, row = 0

    mutating func place(_ stamp: Stamp, width: Int, height: Int) -> SIMD2<Int>? {
        let w = Int(stamp.box.width), h = Int(stamp.box.height)
        if x + w > width { y += row; x = 0; row = 0 }
        guard w <= width, y + h <= height else { return nil }
        defer { x += w; row = max(row, h) }
        return .init(x, y)
    }
}

struct AtlasBinding {
    let texture: any MTLTexture
    let positions: [SIMD2<Int>]
    let owner: ResidentGlyphSheet?
    var instances: ResidentInstances?
    var jobs = [Int]()

    static func upload(_ stamp: Stamp, at pos: SIMD2<Int>, to texture: any MTLTexture) {
        let w = Int(stamp.box.width), h = Int(stamp.box.height)
        stamp.pixels.withUnsafeBytes {
            texture.replace(region: MTLRegionMake2D(pos.x, pos.y, w, h), mipmapLevel: 0,
                            withBytes: $0.baseAddress!, bytesPerRow: w * (stamp.color ? 4 : 1))
        }
    }

    // AtlasBuilder validated this input order against the transient extent.
    static func transient(_ page: AtlasPage, texture: any MTLTexture) throws -> Self {
        var shelf = Shelf()
        var jobs = [Int]()
        if page.pageLocal { jobs.reserveCapacity(page.stamps.count) }
        let positions = try page.stamps.enumerated().map { i, stamp in
            guard let p = shelf.place(stamp, width: page.width, height: page.height)
            else { throw MVGError.capacityExceeded }
            if stamp.needsCompute { jobs.append(i) }
            else { upload(stamp, at: p, to: texture) }
            return p
        }
        MVGFrameTrace.current?.atlas(hits: 0, misses: 0, bytes: page.stamps.reduce(0) { $0 + $1.pixels.count })
        return .init(texture: texture, positions: positions, owner: nil, jobs: jobs)
    }
}

/// An immutable vertex buffer belongs to a single sheet's UV layout. A
/// submission retains the charge independently of eviction from the sheet.
final class ResidentInstances {
    let buffer: any MTLBuffer
    private let pool: ResourcePool
    let bytes: Int

    init?(buffer: any MTLBuffer, bytes: Int, pool: ResourcePool) {
        self.bytes = bytes
        guard pool.pinStorage(bytes) else { return nil }
        self.pool = pool
        self.buffer = buffer
    }

    deinit { pool.releasePinned(bytes) }
}

/// Metadata mutation is serialized by ResidentGlyphCache. MetalWork retains
/// the sheet through command completion, even across trim and eviction.
final class ResidentGlyphSheet {
    private let texture: any MTLTexture
    private let pool: ResourcePool
    let charge: Int
    private let color: Bool
    private var slots = [UInt64: SIMD2<Int>]()
    private var shelf = Shelf()
    private let localID: UUID?
    private weak var lifetime: AtlasPage.Lifetime?
    var retired: Bool { localID != nil && lifetime == nil }
    private var localPositions: [SIMD2<Int>]?
    private let metadata: CPULease

    init?(device: any MTLDevice, pool: ResourcePool, page: AtlasPage) {
        // A page-local atlas can reuse this sheet only for the same prepared
        // page. Match the transient shelf dimensions without reserving slack.
        localID = page.pageLocal ? page.id : nil
        lifetime = page.lifetime
        let width = page.pageLocal ? page.width : 1024
        let height = page.pageLocal ? page.height : (page.color && page.height <= 512 ? 512 : 1024)
        let d = Surface(width: width, height: height, coverageOnly: !page.color).descriptor
        if page.stamps.first?.needsCompute == true {
            d.storageMode = .private
            d.usage = [.shaderRead, .shaderWrite]
        } else {
            d.usage = .shaderRead
        }
        // Standalone textures can round up to a VM page beyond the heap
        // estimate. Reserve the rounded bound before allocating, then
        // return any unused padding once Metal reports the actual size.
        let heap = device.heapTextureSizeAndAlign(descriptor: d).size
        guard let size = try? pageAlignedAllocation(heap) else { return nil }
        let metadataBytes = page.pageLocal ? 4096 + page.stamps.count * 32 : 4096 * 64
        guard size <= pool.budget.gpuBytes / 8,
              let metadata = try? pool.retainCPU(metadataBytes), pool.pinStorage(size) else { return nil }
        guard let texture = device.makeTexture(descriptor: d), texture.allocatedSize <= size else {
            pool.releasePinned(size)
            return nil
        }
        self.metadata = metadata
        self.texture = texture
        self.pool = pool
        let retained = texture.allocatedSize > 0 ? texture.allocatedSize : size
        if retained < size { pool.releasePinned(size - retained) }
        self.charge = retained
        self.color = page.color
    }

    deinit { pool.releasePinned(charge) }

    private let instanceLock = NSLock()
    // A writable sheet has no other readers. Keep all its UVs private
    // until the producing submission completes, even for external queues.
    private var pending = false
    var ready: Bool { instanceLock.withLock { !pending } }
    func publish() { instanceLock.withLock { pending = false } }

    private var buffers = [UUID: ResidentInstances]()
    private var order = [UUID]()
    private var bufferedBytes = 0

    func retain(_ buffer: any MTLBuffer, for page: AtlasPage) -> ResidentInstances? {
        instanceLock.withLock {
            let limit = min(pool.budget.gpuBytes / 32, 1 << 20)
            // Some simulator drivers omit allocation telemetry. Charge the
            // same page-rounded estimate as the transient plan in that case.
            var bytes = buffer.allocatedSize
            if bytes == 0 {
                let heap = buffer.device.heapBufferSizeAndAlign(length: buffer.length, options: .storageModeShared)
                guard let estimate = try? pageAlignedAllocation(max(heap.size, buffer.length)) else { return nil }
                bytes = estimate
            }
            guard buffers[page.id] == nil, bytes > 0, bytes <= limit else { return nil }
            while order.count >= 32 || bufferedBytes + bytes > limit {
                if let old = buffers.removeValue(forKey: order.removeFirst()) { bufferedBytes -= old.bytes }
            }
            guard let entry = ResidentInstances(buffer: buffer, bytes: bytes, pool: pool) else { return nil }
            buffers[page.id] = entry
            order.append(page.id)
            bufferedBytes += entry.bytes
            return entry
        }
    }

    func bind(_ page: AtlasPage, writable: Bool) -> AtlasBinding? {
        guard color == page.color, ready,
              page.stamps.first?.needsCompute == (texture.storageMode == .private) else { return nil }
        if let cached = instanceLock.withLock({ buffers[page.id] }) {
            return .init(texture: texture, positions: [], owner: self, instances: cached)
        }
        // A page-local sheet is immutable after the first upload. Its
        // stamps are never shared, so one ordered UV array replaces the
        // cross-page stamp dictionary even if the vertex buffer was evicted.
        if let localID {
            guard localID == page.id else { return nil }
            if let localPositions {
                return .init(texture: texture, positions: localPositions, owner: self)
            }
            guard writable, let binding = try? AtlasBinding.transient(page, texture: texture) else { return nil }
            localPositions = binding.positions
            if !binding.jobs.isEmpty { instanceLock.withLock { pending = true } }
            return .init(texture: texture, positions: binding.positions, owner: self, jobs: binding.jobs)
        }
        guard !page.pageLocal else { return nil }
        var next = shelf
        var positions = [SIMD2<Int>]()
        positions.reserveCapacity(page.stamps.count)
        var missing = [Int]()
        for (i, stamp) in page.stamps.enumerated() {
            if let p = slots[stamp.id] { positions.append(p); continue }
            guard writable, slots.count + missing.count < 4096,
                  let p = next.place(stamp, width: texture.width, height: texture.height) else { return nil }
            positions.append(p)
            missing.append(i)
        }
        var bytes = 0
        var jobs = [Int]()
        for i in missing {
            let stamp = page.stamps[i]
            if stamp.needsCompute { jobs.append(i) }
            else { AtlasBinding.upload(stamp, at: positions[i], to: texture) }
            slots[stamp.id] = positions[i]
            bytes += stamp.pixels.count
        }
        if !jobs.isEmpty { instanceLock.withLock { pending = true } }
        shelf = next
        MVGFrameTrace.current?.atlas(hits: 0, misses: 0, bytes: bytes)
        return .init(texture: texture, positions: positions, owner: self, jobs: jobs)
    }
}

final class ResidentGlyphCache: @unchecked Sendable {
    private let lock = NSLock()
    private var sheets = [ResidentGlyphSheet]()

    func clear() { lock.withLock { sheets.removeAll() } }

    func bind(_ page: AtlasPage, device: any MTLDevice, pool: ResourcePool) -> AtlasBinding? {
        lock.withLock {
            // Retire abandoned producers and page-local sheets whose last
            // prepared window has gone away. In-flight work pins its sheet.
            for i in sheets.indices.reversed() where isKnownUniquelyReferenced(&sheets[i]) &&
                (!sheets[i].ready || sheets[i].retired) {
                sheets.remove(at: i)
            }
            // Prefer an existing complete match before duplicating any stamps.
            for extend in [false, true] {
                for i in sheets.indices.reversed() {
                    if extend && !isKnownUniquelyReferenced(&sheets[i]) { continue }
                    if let result = sheets[i].bind(page, writable: extend) {
                        if i != sheets.count - 1 { sheets.append(sheets.remove(at: i)) }
                        return result
                    }
                }
            }
            guard page.stamps.count <= 4096 else { return nil }
            // Size by actual texture bytes: a full portrait page spans several
            // R8 sheets. Keep a separate ceiling for metadata and search work.
            let limit = min(24 << 20, pool.budget.gpuBytes / 4)
            let needed = page.color ? (page.height <= 512 ? 2 : 4) << 20 : 1 << 20
            guard needed <= limit else { return nil }
            var used = sheets.reduce(0) { $0 + $1.charge }
            while !sheets.isEmpty && (sheets.count >= 24 || used + needed > limit) {
                used -= sheets.removeFirst().charge
            }
            guard let sheet = ResidentGlyphSheet(device: device, pool: pool, page: page),
                  let result = sheet.bind(page, writable: true) else { return nil }
            sheets.append(sheet)
            return result
        }
    }
}
