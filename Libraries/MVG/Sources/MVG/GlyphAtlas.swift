import struct GraphicsCore.Affine2D
import GraphicsCoreCG
import struct GraphicsCore.Rect2D
import struct GraphicsCore.Point2D
import CoreGraphics
import Foundation
import os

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
    let id = UUID()
    let box: Rect2D
    let pixels: [UInt8]
    let color: Bool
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

#if !MVG_HB_ONLY
private struct NativeKey: Hashable {
    let domain: UUID
    let glyph: GlyphKey
}
#endif

/// Only accessed on the renderer's preparation executor. Prepared pages own
/// immutable copies, so eviction never invalidates already submitted UVs.
final class GlyphAtlasCache {
    fileprivate let pool: ResourcePool
    private var leases = [CPULease]()
    init(pool: ResourcePool) { self.pool = pool }
    private var stamps = [StampKey: Stamp]()
    fileprivate func contains(_ key: StampKey) -> Bool { stamps[key] != nil }
    #if !MVG_HB_ONLY
    private var nativeLeases = [CPULease]()
    private var native = [NativeKey: NativeGlyph]()
    #endif
    private var groups = [InstanceKey: ([AtlasPage], CPULease)]()
    private var groupOrder = [InstanceKey]()
    private var groupBytes = 0
    private(set) var reused = 0
    private(set) var queries = 0
    private var bytes = 0

    #if !MVG_HB_ONLY
    func bounds(for key: GlyphKey, domain: UUID, run: RecordedRun) throws -> NativeGlyph {
        let id = NativeKey(domain: domain, glyph: key)
        if let cached = native[id] { return cached }
        queries += 1
        let glyph = try run.nativeGlyph(key)
        if native.count < 4096, let lease = try? pool.retainCPU(MemoryLayout<(NativeKey, NativeGlyph)>.stride) {
            nativeLeases.append(lease)
            native[id] = glyph
        }
        return glyph
    }
    #endif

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
        #if !MVG_HB_ONLY
        nativeLeases.removeAll()
        native.removeAll()
        #endif
        groups.removeAll()
        groupOrder.removeAll()
        groupBytes = 0
        clearStamps()
    }

    // A large page can exhaust the stamp table in a single replay. Frozen
    // groups own their pixels, so rolling over stamps must not evict them.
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
        guard stamp.pixels.count <= limit else { return stamp }
        if bytes + stamp.pixels.count > limit || stamps.count >= 32768 {
            clearStamps()
        }
        // A cache entry is optional. Do not evict a pinned plan to retain a stamp.
        guard let lease = try? pool.retainCPU(stamp.pixels.storageBytes + MemoryLayout<StampKey>.stride)
        else { return stamp }
        leases.append(lease)
        stamps[key] = stamp
        bytes += stamp.pixels.count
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
    var storageBytes: Int {
        stamps.reduce(stamps.storageBytes + indices.storageBytes + instances.storageBytes) {
            $0 + $1.pixels.storageBytes
        }
    }
    var bufferLength: Int { instances.count * MemoryLayout<GlyphInstance>.stride }
}

final class AtlasBuilder {
    private static let side = 1024
    private var slots = [StampKey: Int]()
    private var stamps = [Stamp]()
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

    fileprivate func add(_ stamp: Stamp, key: StampKey, at box: Rect2D, tint: SIMD4<Float>) throws -> Bool {
        guard stamp.color == color, instances.count < 65536 else { return false }
        let w = Int(box.width), h = Int(box.height)
        guard w <= Self.side, h <= Self.side else { throw MVGError.capacityExceeded }
        let index: Int
        if let existing = slots[key] {
            index = existing
        } else {
            if x + w > Self.side { y += row; x = 0; row = 0 }
            guard y + h <= Self.side else { return false }
            index = stamps.count
            slots[key] = index
            stamps.append(stamp)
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

    func freeze(canvas: Rect2D) -> AtlasPage {
        let height = y + row
        let cropped = bounds.intersection(canvas)
        for i in instances.indices {
            instances[i].destination.x -= Float(cropped.minX)
            instances[i].destination.y -= Float(cropped.minY)
        }
        return .init(id: UUID(), generation: generation, width: width, height: height, stamps: stamps, indices: indices,
                     instances: instances, bounds: cropped, color: color)
    }
}

extension PageReplay {
    func flushAtlas() {
        guard let builder = atlasBuilder else { return }
        atlasBuilder = nil
        let page = MVGFrameTrace.measure(.packing) { builder.freeze(canvas: canvas) }
        appendAtlas(page)
    }

    func appendAtlas(_ page: AtlasPage) {
        let rect = page.bounds
        scene.fill(.rect(0, 0, Float(rect.width), Float(rect.height)), with: .image(textures.count),
                   transform: .translation(Float(rect.minX), Float(rect.minY)))
        textures.append(.atlas(page))
    }

    private enum AtlasSource {
        case outline(RecordedPath)
        case bitmap(GlyphBitmap)
        #if !MVG_HB_ONLY
        case native(NativeGlyph)
        #endif

        var bounds: Rect2D {
            switch self {
            case .outline(let path): path.bounds
            case .bitmap(let glyph): glyph.boundsInEm
            #if !MVG_HB_ONLY
            case .native(let glyph): glyph.bounds
            #endif
            }
        }

        var isColor: Bool {
            switch self {
            case .outline: false
            case .bitmap(let glyph): glyph.isColor
            #if !MVG_HB_ONLY
            case .native(let glyph): glyph.color
            #endif
            }
        }

        func draw(in context: CGContext) throws {
            switch self {
            case .outline(let outline):
                context.setFillColor(gray: 1, alpha: 1)
                context.addPath(outline.cgPath)
                context.fillPath()
            case .bitmap(let bitmap):
                let rect = bitmap.boundsInEm
                context.translateBy(x: 0, y: rect.minY + rect.maxY)
                context.scaleBy(x: 1, y: -1)
                context.draw(bitmap.image, in: try GraphicsCG.rect(rect))
            #if !MVG_HB_ONLY
            case .native(let glyph):
                glyph.draw(in: context)
            #endif
            }
        }
    }

    private func outlineSource(_ outline: RecordedPath?, key: GlyphKey, local: Affine2D,
                               plan: PagePlan, run: RecordedRun) throws -> AtlasSource {
        if let outline { return .outline(outline) }
        let scale = max(hypot(local.a, local.b), hypot(local.c, local.d))
        guard let em = Int(exactly: ceil(scale)), (1...16384).contains(em) else {
            throw MVGError.capacityExceeded
        }
        let value = try bitmap(key, size: em, plan: plan, fonts: run.lease)
        guard value.boundsInEm.validMVGRect else { throw MVGError.invalidResource }
        return .bitmap(value)
    }

    func atlasGlyphs(_ run: RecordedRun, brush: RasterBrush, state: GraphicsState, matrix: Affine2D,
                     plan: PagePlan, indices: [Int]?) throws {
        guard run.stroke == nil, case .solid(let ink) = brush, state.blend == .normal
        else { throw MVGError.unsupportedFeature }
        #if MVG_HB_ONLY
        let domain = plan.id
        #else
        let domain = run.atlasDomain ?? plan.id
        #endif
        for offset in 0..<(indices?.count ?? run.glyphs.count) {
            try Task.checkCancellation()
            let i = indices?[offset] ?? offset
            let key = GlyphKey(font: run.font, glyph: run.glyphs[i].id.value)
            let transform = try matrix.compose(run.placement(at: i)).checked()
            // Snap in device pixels before splitting so negative positions and
            // the last quarter carry into the correct destination pixel.
            let snap = options.textRasterization == .quarterPixelAtlas && plan.outlines[key] != nil
            let x = snap ? (transform.tx * 4).rounded(.toNearestOrEven) / 4 : transform.tx
            let y = snap ? (transform.ty * 4).rounded(.toNearestOrEven) / 4 : transform.ty
            let origin = CGPoint(x: floor(x), y: floor(y))
            let phase = Point2D(x - origin.x, y - origin.y)
            let local = Affine2D(a: transform.a, b: transform.b, c: transform.c, d: transform.d,
                                 tx: phase.x, ty: phase.y)
            let identity = StampKey(domain: domain, glyph: key,
                                    linear: .init(local.a, local.b, local.c, local.d), phase: phase,
                                    raster: options.textRasterization, aa: options.textAntialiasing)
            let outline = plan.outlines[key]
            if outline?.path.isEmpty == true { continue }
            let source: AtlasSource
            #if !MVG_HB_ONLY
            if options.textRasterization == .nativeBitmap {
                source = .native(try atlasCache.bounds(for: key, domain: domain, run: run))
            } else {
                source = try outlineSource(outline, key: key, local: local, plan: plan, run: run)
            }
            #else
            source = try outlineSource(outline, key: key, local: local, plan: plan, run: run)
            #endif
            let inkBox = source.bounds.applying(local)
            let box = inkBox.integral.insetBy(dx: -2, dy: -2)
            let dest = box.offsetBy(dx: origin.x, dy: origin.y)
            guard !dest.intersection(canvas).isEmpty else { continue }
            let alpha = state.fill * ink.value.w
            let coverage = SIMD4(ink.value.x * alpha, ink.value.y * alpha, ink.value.z * alpha, alpha)
            if batchPageOutlines, let outline,
               box.width <= 96, box.height <= 96 {
                outlineBatch.items.append(.init(key: identity, destination: dest, tint: coverage,
                                                job: .init(path: outline, box: box, local: local)))
                if outlineBatch.items.count == OutlineBatch.limit { try flushOutlines() }
                continue
            }
            try flushOutlines()
            let stamp = try atlasCache.stamp(identity) {
                try Stamp.rasterize(box: box, local: local, color: source.isColor) { context in
                    try source.draw(in: context)
                }
            }
            try place(stamp, identity, dest, stamp.color ? SIMD4(repeating: state.fill) : coverage)
        }
    }

    private func place(_ stamp: Stamp, _ identity: StampKey, _ dest: Rect2D, _ tint: SIMD4<Float>) throws {
        if try atlasBuilder?.add(stamp, key: identity, at: dest, tint: tint) != true {
            flushAtlas()
            let builder = AtlasBuilder(color: stamp.color, generation: atlasCache.generation)
            guard try builder.add(stamp, key: identity, at: dest, tint: tint) else { throw MVGError.capacityExceeded }
            atlasBuilder = builder
        }
    }

    // Preserve painter order and cache accounting. Workers share immutable
    // outlines and own their bitmap contexts.
    func flushOutlines() throws {
        guard !outlineBatch.items.isEmpty else { return }
        defer { outlineBatch.items.removeAll(keepingCapacity: true) }
        let items = outlineBatch.items
        var jobs = [OutlineBatch.Job]()
        var slots = [StampKey: Int](minimumCapacity: items.count)
        jobs.reserveCapacity(items.count)
        var area = 0
        for item in items where !atlasCache.contains(item.key) && slots[item.key] == nil {
            slots[item.key] = jobs.count
            var job = item.job
            if items.count >= 16, item.key.raster == .quarterPixelAtlas {
                job.shape = outlineBatch.shape(for: item.key, path: job.path, pool: atlasCache.pool)
            }
            jobs.append(job)
            area += Int(item.job.box.width * item.job.box.height)
        }
        let ready = try OutlineBatch.render(jobs, area: area, pool: atlasCache.pool)
        defer { withExtendedLifetime(ready?.lease) {} }
        for item in items {
            try Task.checkCancellation()
            let stamp = try atlasCache.stamp(item.key) {
                if let ready, let slot = slots[item.key] { return ready.stamps[slot] }
                return try item.job.render()
            }
            try place(stamp, item.key, item.destination, item.tint)
        }
    }
}

private extension Stamp {
    static func rasterize(box: Rect2D, local: Affine2D, color: Bool,
                          draw: (CGContext) throws -> Void) throws -> Stamp {
        guard let w = Int(exactly: box.width), let h = Int(exactly: box.height),
              (1...1024).contains(w), (1...1024).contains(h),
              let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8,
                                      bytesPerRow: w * 4, space: space,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
              let data = context.data else { throw MVGError.capacityExceeded }
        context.translateBy(x: -box.minX, y: box.maxY)
        context.scaleBy(x: 1, y: -1)
        context.concatenate(try GraphicsCG.transform(local))
        try draw(context)
        let bytes = UnsafeRawBufferPointer(start: data, count: w * h * 4)
        // Keep Core Graphics rasterization identical. Only coverage is
        // sampled for tinted glyphs, so store its original byte in R8.
        let pixels = color ? Array(bytes) : [UInt8](unsafeUninitializedCapacity: w * h) { dst, count in
            for i in 0..<(w * h) { dst[i] = bytes[4 * i + 3] }
            count = w * h
        }
        return Stamp(box: box, pixels: pixels, color: color)
    }
}

struct OutlineBatch {
    static let limit = 256
    struct Item {
        let key: StampKey
        let destination: Rect2D
        let tint: SIMD4<Float>
        let job: Job
    }
    var items = [Item]()

    // Cache only the untransformed outline. StampKey still distinguishes
    // every transform and phase. This table dies with the page replay.
    private var shapes = [GlyphKey: Shape]()
    private var domain: UUID?
    private var shapeBytes = 0

    mutating func shape(for key: StampKey, path: RecordedPath, pool: ResourcePool) -> Shape? {
        if domain != key.domain {
            shapes.removeAll(keepingCapacity: true)
            domain = key.domain
            shapeBytes = 0
        }
        if let entry = shapes[key.glyph] { return entry }
        let cost = path.path.storageBytes + 256
        guard shapes.count < 1024, cost <= min(4 << 20, pool.budget.cpuBytes / 16) - shapeBytes,
              let lease = try? pool.retainCPU(cost) else { return nil }
        shapeBytes += cost
        let shape = Shape(lease: lease)
        shapes[key.glyph] = shape
        return shape
    }

    final class Shape: Sendable {
        private let lease: CPULease
        private let cached = OSAllocatedUnfairLock<CGPath?>(uncheckedState: nil)
        init(lease: CPULease) { self.lease = lease }
        func resolve(_ path: RecordedPath) -> CGPath {
            cached.withLockUnchecked { value in
                if let value { return value }
                let original = path.cgPath
                let result = original.copy() ?? original
                value = result
                return result
            }
        }
    }

    // Reuse the original RGBA rasterizer at the bottom-left of a worker-local
    // surface. Only those rows are cleared and copied into each independent R8 stamp.
    private struct Coverage {
        static let side = 96
        let context: CGContext
        let base: UnsafeMutableRawPointer
        init?() {
            guard let space = CGColorSpace(name: CGColorSpace.sRGB),
                  let ctx = CGContext(data: nil, width: Self.side, height: Self.side, bitsPerComponent: 8,
                    bytesPerRow: Self.side * 4, space: space,
                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
                  let data = ctx.data else { return nil }
            context = ctx
            base = data
            ctx.setFillColor(gray: 1, alpha: 1)
        }

        func draw(_ job: Job) throws -> Stamp {
            let box = job.box
            guard let w = Int(exactly: box.width), let h = Int(exactly: box.height),
                  (1...Self.side).contains(w), (1...Self.side).contains(h) else { return try job.render() }
            let bytes = base.advanced(by: 4 * Self.side * (Self.side - h))
            memset(bytes, 0, 4 * Self.side * h)
            context.saveGState()
            defer { context.restoreGState() }
            context.translateBy(x: -box.minX, y: box.maxY)
            context.scaleBy(x: 1, y: -1)
            context.concatenate(try GraphicsCG.transform(job.local))
            context.addPath(job.shape?.resolve(job.path) ?? job.path.cgPath)
            context.fillPath()
            let pixels = [UInt8](unsafeUninitializedCapacity: w * h) { dst, count in
                for row in 0..<h {
                    let src = UnsafeRawBufferPointer(start: bytes + row * 4 * Self.side, count: 4 * w)
                    for col in 0..<w { dst[row * w + col] = src[col * 4 + 3] }
                }
                count = w * h
            }
            return Stamp(box: box, pixels: pixels, color: false)
        }
    }

    struct Job: Sendable {
        let path: RecordedPath
        let box: Rect2D
        let local: Affine2D
        var shape: Shape? = nil

        func render() throws -> Stamp {
            try Stamp.rasterize(box: box, local: local, color: false) { context in
                context.setFillColor(gray: 1, alpha: 1)
                context.addPath(path.cgPath)
                context.fillPath()
            }
        }
    }

    static func render(_ jobs: [Job], area: Int, pool: ResourcePool) throws -> (stamps: [Stamp], lease: CPULease)? {
        guard jobs.count >= 16 else { return nil }
        let workers = min(6, ProcessInfo.processInfo.activeProcessorCount, jobs.count / 8)
        // Account for pending R8 coverage and one RGBA scratch bitmap per worker.
        let bytes = area + workers * 96 * 96 * 4 + jobs.count * MemoryLayout<Stamp>.stride
        guard workers > 1, let lease = try? pool.retainCPU(bytes) else { return nil }
        try Task.checkCancellation()
        // Complex outlines vary widely in cost. Claim small ranges dynamically,
        // keeping the scratch bitmap per worker and publishing in input order.
        let chunks = max(workers, jobs.count / 6)
        let results = OSAllocatedUnfairLock(initialState: (
            next: workers, parts: [Result<[Stamp], Error>?](repeating: nil, count: chunks)))
        let usesCoverage = jobs.contains { $0.shape != nil }
        DispatchQueue.concurrentPerform(iterations: workers) { worker in
            let scratch = usesCoverage ? Coverage() : nil
            var chunk = worker
            while chunk < chunks {
                let start = jobs.count * chunk / chunks
                let end = jobs.count * (chunk + 1) / chunks
                let part = Result {
                    try jobs[start..<end].map { job in
                        if let scratch, job.shape != nil { return try scratch.draw(job) }
                        return try job.render()
                    }
                }
                let completed = chunk
                chunk = results.withLock { state in
                    state.parts[completed] = part
                    defer { state.next += 1 }
                    return state.next
                }
            }
        }
        try Task.checkCancellation()
        let ordered = try results.withLock { state in
            var stamps = [Stamp]()
            stamps.reserveCapacity(jobs.count)
            for i in 0..<chunks {
                guard let part = state.parts[i] else { throw MVGError.invalidState }
                stamps += try part.get()
            }
            return stamps
        }
        return (ordered, lease)
    }
}
