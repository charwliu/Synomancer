import struct GraphicsCore.Affine2D
import struct GraphicsCore.Rect2D
import struct GraphicsCore.Point2D
import Foundation
import os
import GraphicsCoreHB

// HB face IDs include an immutable resource scope and instance. Custom
// snapshots may recycle IDs, so they stay isolated by recording.
private let hbAtlasDomain = UUID()

/// Offset-independent glyph identity. Integral scrolling reuses the same
/// coverage. Phase is exact or quantized according to the raster mode,
/// which keeps the two sets of entries separate.
struct StampKey: Hashable {
    let domain: UUID
    let glyph: GlyphKey
    let linear: SIMD4<Double>
    let phase: Point2D
    let raster: TextRasterization
    let aa: TextAntialiasing
}

// A stamp inherits the complete StampKey identity. A cache miss always gets
// a new ID, including when the CPU cache was purged between recordings.
struct Stamp: Sendable {
    // IDs are only compared inside this process, across all atlas builders.
    private static let sequence = OSAllocatedUnfairLock(initialState: UInt64(0))
    let id = Stamp.sequence.withLock { $0 += 1; return $0 }
    let box: Rect2D
    let pixels: [UInt8]
    let color: Bool
    // A font bitmap always has at least one byte. A degenerate
    // outline may have no edges and must still clear its entire slot.
    var edges: [SIMD4<Float>] = []
    var needsCompute: Bool { pixels.isEmpty }
    var storageBytes: Int { pixels.storageBytes + edges.storageBytes }
}

// A command index belongs to one immutable list. The first selected command
// and exact replay transform identify a contiguous, clip-local text group.
struct InstanceKey: Hashable {
    let list: UUID
    let first: Int
    let transform: Affine2D
    let canvas: Rect2D
    let indexed: Bool
    let raster: TextRasterization
    let aa: TextAntialiasing
}

/// Only accessed on the renderer's preparation executor. Prepared pages own
/// immutable copies, so eviction never invalidates already submitted UVs.
final class GlyphAtlasCache {
    private let pool: ResourcePool
    private var leases = [CPULease]()
    init(pool: ResourcePool) { self.pool = pool }
    private var stamps = [StampKey: Stamp]()
    private var groups = [InstanceKey: ([AtlasPage], CPULease)]()
    private var groupOrder = [InstanceKey]()
    private var groupBytes = 0
    private(set) var reused = 0
    private(set) var queries = 0
    private var bytes = 0


    func pages(for key: InstanceKey) -> [AtlasPage]? {
        guard let (pages, _) = groups[key] else { return nil }
        for page in pages { reused += page.instances.count }
        return pages
    }

    func store(_ pages: [AtlasPage], for key: InstanceKey) {
        let size = pages.reduce(pages.storageBytes + MemoryLayout<InstanceKey>.stride) { $0 + $1.storageBytes }
        let limit = min(32 << 20, pool.budget.cpuBytes / 8)
        guard !pages.isEmpty, size <= limit, groups[key] == nil else { return }
        while groupOrder.count >= 64 || groupBytes + size > limit {
            let old = groupOrder.removeFirst()
            if let entry = groups.removeValue(forKey: old) { groupBytes -= entry.1.bytes }
        }
        guard let lease = try? pool.retainCPU(size) else { return }
        groupOrder.append(key)
        groupBytes += size
        groups[key] = (pages, lease)
    }

    private(set) var hits = 0
    private(set) var misses = 0
    private(set) var generation = 0

    func clear() {
        groups.removeAll()
        groupOrder.removeAll()
        groupBytes = 0
        clearStamps()
    }

    // A large page can exhaust the stamp table in a single replay. Frozen
    // groups own their data, so rolling over stamps must not evict them.
    private func clearStamps() {
        stamps.removeAll()
        leases.removeAll()
        bytes = 0
        generation += 1
    }

    func stamp(_ key: StampKey, make: () throws -> Stamp) rethrows -> Stamp {
        if let cached = stamps[key] { hits += 1; return cached }
        let stamp = try make()
        misses += 1
        let limit = min(24 << 20, pool.budget.cpuBytes / 8)
        guard stamp.storageBytes <= limit else { return stamp }
        if bytes + stamp.storageBytes > limit || stamps.count >= 32768 {
            clearStamps()
        }
        // A cache entry is optional. Do not evict a pinned plan to retain a stamp.
        guard let lease = try? pool.retainCPU(stamp.storageBytes + MemoryLayout<StampKey>.stride)
        else { return stamp }
        leases.append(lease)
        stamps[key] = stamp
        bytes += stamp.storageBytes
        return stamp
    }
}

struct GlyphInstance: Sendable {
    var destination: SIMD4<Float>
    var source: SIMD4<Float>
    let tint: SIMD4<Float>
}

struct AtlasPage: Sendable {
    let id: UUID
    let generation: Int
    let width, height: Int
    let stamps: [Stamp]
    let indices: [Int]
    let instances: [GlyphInstance]
    let bounds: Rect2D
    let color: Bool
    // All copies of a prepared page share this token. A GPU sheet may
    // observe it without retaining the page's CPU geometry.
    final class Lifetime: Sendable {}
    let lifetime: Lifetime?
    var pageLocal: Bool { lifetime != nil }
    let computeLength: Int
    let storageBytes: Int

    init(id: UUID, generation: Int, width: Int, height: Int, stamps: [Stamp], indices: [Int],
         instances: [GlyphInstance], bounds: Rect2D, color: Bool, pageLocal: Bool = false) {
        self.id = id
        self.generation = generation
        self.width = width
        self.height = height
        self.stamps = stamps
        self.indices = indices
        self.instances = instances
        self.bounds = bounds
        self.color = color
        lifetime = pageLocal ? Lifetime() : nil
        // Freeze both costs after subdivision. Admission and retries reuse
        // the full upload size even when some slots are already resident.
        var storage = stamps.storageBytes + indices.storageBytes + instances.storageBytes
        var upload = 0
        for stamp in stamps {
            storage += stamp.storageBytes
            upload += stamp.computeLength
        }
        self.storageBytes = storage
        self.computeLength = upload
    }

    var bufferLength: Int { instances.count * MemoryLayout<GlyphInstance>.stride }
}

/// Immutable inputs to subdivision. The packing order is decided before any
/// worker starts, so completion order cannot change UVs, blending or glyph IDs.
struct AtlasOutline: Sendable {
    let path: RecordedPath
    let box: Rect2D
    let local: Affine2D

    func edges() throws -> [SIMD4<Float>] { try Stamp.vectorEdges(path, box: box, local: local) }

    static func expand(_ jobs: [Self], into stamps: inout [Stamp]) throws {
        guard !jobs.isEmpty else { return }
        guard jobs.count == stamps.count else { throw MVGError.invalidState }
        let batches = min(12, jobs.count / 32)
        if batches < 2 {
            for i in jobs.indices { stamps[i].edges = try jobs[i].edges() }
            return
        }
        typealias Batch = Result<[[SIMD4<Float>]], Error>
        let results = OSAllocatedUnfairLock(initialState: [Int: Batch]())
        DispatchQueue.concurrentPerform(iterations: batches) { batch in
            let start = jobs.count * batch / batches
            let end = jobs.count * (batch + 1) / batches
            let result = Batch { try jobs[start..<end].map { try $0.edges() } }
            results.withLock { $0[batch] = result }
        }
        try Task.checkCancellation()
        let completed = results.withLock { $0 }
        for batch in 0..<batches {
            let start = jobs.count * batch / batches
            guard let result = completed[batch] else { throw MVGError.invalidState }
            for (offset, edges) in try result.get().enumerated() { stamps[start + offset].edges = edges }
        }
    }
}

final class AtlasBuilder {
    private static let side = 1024
    private var slots = [StampKey: Int]()
    private var stamps = [Stamp]()
    private var jobs = [AtlasOutline]()
    private var indices = [Int]()
    private var instances = [GlyphInstance]()
    private var x = 0, y = 0, row = 0, width = 0
    private var bounds = Rect2D.null
    private let color: Bool
    private let generation: Int

    init(color: Bool, generation: Int) {
        self.color = color
        self.generation = generation
    }

    fileprivate func add(_ stamp: Stamp, key: StampKey, at box: Rect2D, tint: SIMD4<Float>, job: AtlasOutline?) throws -> Bool {
        guard stamp.color == color, instances.count < 65536 else { return false }
        if let first = stamps.first, first.needsCompute != stamp.needsCompute { return false }
        let w = Int(box.width), h = Int(box.height)
        guard w <= Self.side, h <= Self.side else { throw MVGError.capacityExceeded }
        let index: Int
        if let existing = slots[key] {
            index = existing
        } else {
            if job != nil && jobs.count >= 2048 { return false }
            if x + w > Self.side { y += row; x = 0; row = 0 }
            guard y + h <= Self.side else { return false }
            index = stamps.count
            // Reserve only temporary packing tables after 128 distinct outlines.
            // The retained stamp array must still grow with actual usage.
            if job != nil && index == 128 {
                let target = min(1024, Self.side * Self.side / max(1, w * h))
                slots.reserveCapacity(target)
                jobs.reserveCapacity(target)
            }
            slots[key] = index
            stamps.append(stamp)
            if let job { jobs.append(job) }
            x += w
            width = max(width, x)
            row = max(row, h)
        }
        indices.append(index)
        instances.append(.init(destination: .init(Float(box.minX), Float(box.minY), Float(w), Float(h)),
                               source: .init(0, 0, Float(w), Float(h)), tint: tint))
        bounds = bounds.union(box)
        return true
    }

    func freeze(canvas: Rect2D) throws -> AtlasPage {
        try AtlasOutline.expand(jobs, into: &stamps)
        let height = y + row
        let cropped = bounds.intersection(canvas)
        for i in instances.indices {
            instances[i].destination.x -= Float(cropped.minX)
            instances[i].destination.y -= Float(cropped.minY)
        }
        return .init(id: UUID(), generation: generation, width: width, height: height, stamps: stamps, indices: indices,
                     instances: instances, bounds: cropped, color: color, pageLocal: !jobs.isEmpty)
    }
}

extension PageReplay {
    func flushAtlas() throws {
        guard let builder = atlasBuilder else { return }
        atlasBuilder = nil
        let page = try MVGFrameTrace.measure(.packing) { try builder.freeze(canvas: canvas) }
        appendAtlas(page)
    }

    func appendAtlas(_ page: AtlasPage) {
        let rect = page.bounds
        scene.fill(.rect(0, 0, Float(rect.width), Float(rect.height)), with: .image(textures.count),
                   transform: .translation(Float(rect.minX), Float(rect.minY)))
        textures.append(.atlas(page))
    }

    func atlasGlyphs(_ run: RecordedRun, brush: RasterBrush, state: GraphicsState, matrix: Affine2D,
                     plan: PagePlan, indices: [Int]?) throws {
        guard run.stroke == nil, case .solid(let ink) = brush, state.blend == .normal
        else { throw MVGError.unsupportedFeature }
        let domain = run.lease is HBFonts ? hbAtlasDomain : plan.id
        for offset in 0..<(indices?.count ?? run.glyphs.count) {
            try Task.checkCancellation()
            let i = indices?[offset] ?? offset
            let key = GlyphKey(font: run.font, glyph: run.glyphs[i].id.value)
            let placement = try run.placement(at: i)
            let transform: Affine2D
            if matrix.b == 0, matrix.c == 0, placement.b == 0, placement.c == 0 {
                transform = try Affine2D(a: matrix.a * placement.a, b: 0, c: 0, d: matrix.d * placement.d,
                                         tx: matrix.a * placement.tx + matrix.tx,
                                         ty: matrix.d * placement.ty + matrix.ty).checkedGlyphPlacement()
            } else {
                transform = try matrix.compose(placement).checked()
            }
            // Snap in device pixels before splitting so negative positions and
            // the last quarter carry into the correct destination pixel.
            let snap = options.textRasterization == .quarterPixelAtlas && plan.outlines[key] != nil
            let x = snap ? (transform.tx * 4).rounded(.toNearestOrEven) / 4 : transform.tx
            let y = snap ? (transform.ty * 4).rounded(.toNearestOrEven) / 4 : transform.ty
            let origin = Point2D(x: floor(x), y: floor(y))
            let phase = Point2D(x - origin.x, y - origin.y)
            let local = Affine2D(a: transform.a, b: transform.b, c: transform.c, d: transform.d,
                                 tx: phase.x, ty: phase.y)
            let identity = StampKey(domain: domain, glyph: key,
                                    linear: .init(local.a, local.b, local.c, local.d), phase: phase,
                                    raster: options.textRasterization, aa: options.textAntialiasing)
            let outline = plan.outlines[key]
            if outline?.path.isEmpty == true { continue }
            let alpha = state.fill * ink.value.w
            let tint = SIMD4(ink.value.x * alpha, ink.value.y * alpha, ink.value.z * alpha, alpha)
            guard let outline else {
                // Embedded strikes are images already. Keep their draw in
                // paint order, even if a previous group owns the image slot.
                try flushAtlas()
                groupHasBitmap = true
                try glyphs(run, brush: brush, state: state, matrix: matrix, plan: plan, indices: [i])
                continue
            }
            let box = outline.bounds.applying(local).integral.insetBy(dx: -2, dy: -2)
            let dest = box.offsetBy(dx: origin.x, dy: origin.y)
            guard !dest.intersection(canvas).isEmpty else { continue }
            if options.textRasterization == .pageLocalAtlas {
                let job = AtlasOutline(path: outline, box: box, local: local)
                try place(Stamp(box: box, pixels: [], color: false), identity, dest, tint, job: job)
                continue
            }
            let stamp = try atlasCache.stamp(identity) {
                try Stamp.vector(outline, box: box, local: local)
            }
            try place(stamp, identity, dest, tint)
        }
    }

    private func place(_ stamp: Stamp, _ identity: StampKey, _ dest: Rect2D, _ tint: SIMD4<Float>, job: AtlasOutline? = nil) throws {
        if try atlasBuilder?.add(stamp, key: identity, at: dest, tint: tint, job: job) != true {
            try flushAtlas()
            let builder = AtlasBuilder(color: stamp.color, generation: atlasCache.generation)
            guard try builder.add(stamp, key: identity, at: dest, tint: tint, job: job) else { throw MVGError.capacityExceeded }
            atlasBuilder = builder
        }
    }
}
