import GraphicsCore
import Metal

extension Stamp {
    /// Subdivide in device space. The GPU integrates these directed edges
    /// over pixel squares, including the transparent border of each slot.
    static func vector(_ outline: RecordedPath, box: Rect2D, local: Affine2D) throws -> Stamp {
        let edges = try vectorEdges(outline, box: box, local: local)
        return Stamp(box: box, pixels: [], color: false, edges: edges)
    }

    static func vectorEdges(_ outline: RecordedPath, box: Rect2D, local: Affine2D) throws -> [SIMD4<Float>] {
        guard (1...1024).contains(box.width), (1...1024).contains(box.height) else {
            throw MVGError.capacityExceeded
        }
        var edges = [SIMD4<Float>]()
        edges.reserveCapacity(min(65536, outline.path.count))
        let origin = Point2D(box.minX, box.minY)
        func point(_ p: Point2D) -> Point2D { local.mapPoint(p) - origin }
        func line(_ a: Point2D, _ b: Point2D) throws {
            let y = Float(a.y), end = Float(b.y)
            guard y != end else { return }
            guard edges.count < 65536 else { throw MVGError.capacityExceeded }
            edges.append(.init(Float(a.x), y, Float(b.x), end))
        }
        // The control points' deviations from a straight cubic bound
        // the interpolation error, including cusps and inflections.
        func cubic(_ a: Point2D, _ b: Point2D, _ c: Point2D, _ d: Point2D, _ depth: Int = 0) throws {
            let delta = (d - a) / 3
            let u = b - a - delta, v = c - d + delta
            if depth == 10 || max(abs(u.x), abs(u.y), abs(v.x), abs(v.y)) <= 0.05 {
                try line(a, d)
                return
            }
            let ab = (a + b) * 0.5, bc = (b + c) * 0.5, cd = (c + d) * 0.5
            let left = (ab + bc) * 0.5, right = (bc + cd) * 0.5
            let mid = (left + right) * 0.5
            try cubic(a, ab, left, mid, depth + 1)
            try cubic(mid, right, cd, d, depth + 1)
        }
        var cursor = Point2D.zero, start = cursor
        for element in outline.path {
            switch element {
            case .move(let p):
                try line(cursor, start)
                start = point(p)
                cursor = start
            case .line(let p):
                let end = point(p)
                try line(cursor, end)
                cursor = end
            case .quad(let p, let q):
                let control = point(p), end = point(q)
                try cubic(cursor, (cursor + control * 2) / 3, (end + control * 2) / 3, end)
                cursor = end
            case .cubic(let p, let q, let r):
                let end = point(r)
                try cubic(cursor, point(p), point(q), end)
                cursor = end
            case .close:
                try line(cursor, start)
                cursor = start
            }
        }
        try line(cursor, start)
        return edges
    }
}

extension Stamp {
    var computeLength: Int {
        needsCompute ? 32 + 16 * edges.count : 0
    }
}

struct GlyphCompute {
    let buffer: any MTLBuffer
    let texture: any MTLTexture
    let count: Int
    let height: Int

    func encode(_ encoder: any MTLComputeCommandEncoder) {
        encoder.setBuffer(buffer, offset: 0, index: 0)
        encoder.setTexture(texture, index: 0)
        encoder.dispatchThreadgroups(.init(width: count, height: (height + 3) / 4, depth: 1),
                                     threadsPerThreadgroup: .init(width: 32, height: 4, depth: 1))
    }

    init(device: any MTLDevice, page: AtlasPage, binding: AtlasBinding) throws {
        let jobs = binding.jobs
        // Bindings list each missing vector slot once. A partial cache hit
        // needs only the descriptors and edges of the outstanding jobs.
        let length = jobs.count == page.stamps.count ? page.computeLength
            : jobs.reduce(0) { $0 + page.stamps[$1].computeLength }
        guard length <= device.maxBufferLength,
              let input = device.makeBuffer(length: length, options: .storageModeShared)
        else { throw MVGError.capacityExceeded }
        let base = input.contents()
        var offset = 2 * jobs.count, rows = 0
        for (j, i) in jobs.enumerated() {
            let stamp = page.stamps[i], pos = binding.positions[i]
            let w = Int(stamp.box.width), h = Int(stamp.box.height)
            rows = max(rows, h)
            let rect = SIMD4<UInt32>(UInt32(pos.x), UInt32(pos.y), UInt32(w), UInt32(h))
            let range = SIMD4<UInt32>(UInt32(offset), UInt32(stamp.edges.count), 0, 0)
            base.storeBytes(of: rect, toByteOffset: 32 * j, as: SIMD4<UInt32>.self)
            base.storeBytes(of: range, toByteOffset: 32 * j + 16, as: SIMD4<UInt32>.self)
            stamp.edges.withUnsafeBytes {
                if let src = $0.baseAddress { (base + offset * 16).copyMemory(from: src, byteCount: $0.count) }
            }
            offset += stamp.edges.count
        }
        if let trace = MVGFrameTrace.current {
            trace.twoStrips(jobs.reduce(0) { $0 + ((33...64).contains(Int(page.stamps[$1].box.width)) ? 1 : 0) })
        }
        buffer = input
        texture = binding.texture
        count = jobs.count
        height = rows
    }
}
