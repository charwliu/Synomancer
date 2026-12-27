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
        let positions = try page.stamps.map { stamp in
            guard let p = shelf.place(stamp, width: page.width, height: page.height)
            else { throw MVGError.capacityExceeded }
            upload(stamp, at: p, to: texture)
            return p
        }
        MVGFrameTrace.current?.atlas(hits: 0, misses: 0, bytes: page.stamps.reduce(0) { $0 + $1.pixels.count })
        return .init(texture: texture, positions: positions, owner: nil)
    }
}

/// Metadata mutation is serialized by ResidentGlyphCache. MetalWork retains
/// the sheet through command completion, even across trim and eviction.
final class ResidentGlyphSheet {
    private let texture: any MTLTexture
    private let pool: ResourcePool
    private let charge: Int
    private let color: Bool
    private var slots = [UUID: SIMD2<Int>]()
    private var shelf = Shelf()
    private let metadata: CPULease

    init?(device: any MTLDevice, pool: ResourcePool, page: AtlasPage) {
        let height = page.color && page.height <= 512 ? 512 : 1024
        let d = Surface(width: 1024, height: height, coverageOnly: !page.color).descriptor
        d.usage = .shaderRead
        let size = device.heapTextureSizeAndAlign(descriptor: d).size
        guard size <= pool.budget.gpuBytes / 8,
              let metadata = try? pool.retainCPU(4096 * 64), pool.pinAtlas(size) else { return nil }
        guard let texture = device.makeTexture(descriptor: d), texture.allocatedSize <= size else {
            pool.releasePinned(size)
            return nil
        }
        self.metadata = metadata
        self.texture = texture
        self.pool = pool
        self.charge = size
        self.color = page.color
    }

    deinit { pool.releasePinned(charge) }

    func bind(_ page: AtlasPage, writable: Bool) -> AtlasBinding? {
        guard color == page.color else { return nil }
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
        for i in missing {
            let stamp = page.stamps[i]
            AtlasBinding.upload(stamp, at: positions[i], to: texture)
            slots[stamp.id] = positions[i]
            bytes += stamp.pixels.count
        }
        shelf = next
        MVGFrameTrace.current?.atlas(hits: 0, misses: 0, bytes: bytes)
        return .init(texture: texture, positions: positions, owner: self)
    }
}

final class ResidentGlyphCache: @unchecked Sendable {
    private let lock = NSLock()
    private var sheets = [ResidentGlyphSheet]()

    func clear() { lock.withLock { sheets.removeAll() } }

    func bind(_ page: AtlasPage, device: any MTLDevice, pool: ResourcePool) -> AtlasBinding? {
        lock.withLock {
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
            if sheets.count == 2 { sheets.removeFirst() }
            guard let sheet = ResidentGlyphSheet(device: device, pool: pool, page: page),
                  let result = sheet.bind(page, writable: true) else { return nil }
            sheets.append(sheet)
            return result
        }
    }
}
