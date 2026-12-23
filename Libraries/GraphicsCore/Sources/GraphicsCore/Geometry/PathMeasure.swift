private extension Point2D {
    func mix(_ other: Self, _ t: Double = 0.5) -> Self {
        Self(x: x + (other.x - x) * t, y: y + (other.y - y) * t)
    }

    func distance(_ other: Self) throws -> Double {
        let dx = abs(other.x - x), dy = abs(other.y - y)
        let scale = max(dx, dy)
        if scale == 0 { return 0 }
        let ratio = min(dx, dy) / scale
        let length = scale * (1 + ratio * ratio).squareRoot()
        try requireFinite(length)
        return length
    }
}

private struct Edge: Sendable {
    let from, to: Point2D
    let start, end: Double
}

private struct PathBuilder {
    var edges: [Edge] = []
    var closures: [Edge] = []
    var length = 0.0
    var low = Point2D(x: .infinity, y: .infinity)
    var high = Point2D(x: -.infinity, y: -.infinity)
    var work = 1 << 20

    mutating func include(_ p: Point2D) throws {
        try p.validate()
        low = Point2D(x: min(low.x, p.x), y: min(low.y, p.y))
        high = Point2D(x: max(high.x, p.x), y: max(high.y, p.y))
    }

    mutating func append(_ p: Point2D, _ q: Point2D) throws {
        if p == q { return }
        let end = try length + p.distance(q)
        try requireFinite(end)
        guard end > length else { throw GraphicsValueError.outOfRange }
        edges.append(Edge(from: p, to: q, start: length, end: end))
        length = end
    }

    // A Bézier coordinate is monotonic between successive roots of its derivative.
    mutating func curve(_ points: [Point2D], tolerance: Double) throws {
        for p in points { try p.validate() }
        for axis in [\Point2D.x, \Point2D.y] {
            let v = points.map { $0[keyPath: axis] }
            let u = v[1] - v[0], w = v[2] - v[1]
            let z = v.count == 4 ? v[3] - v[2] : 0
            try requireFinite(u, w, z)
            let scale = max(abs(u), abs(w), abs(z))
            if scale == 0 { continue }
            let c = u / scale, m = w / scale
            let a = v.count == 4 ? c - 2 * m + z / scale : 0
            let b = v.count == 4 ? 2 * (m - c) : m - c
            let roots: [Double]
            if a == 0 {
                roots = b == 0 ? [] : [-c / b]
            } else {
                let discriminant = b * b - 4 * a * c
                if discriminant < 0 { continue }
                let root = discriminant.squareRoot()
                let q = -0.5 * (b + (b < 0 ? -root : root))
                roots = q == 0 ? [0] : [q / a, c / q]
            }
            for t in roots where t > 0 && t < 1 {
                let p = points[0].mix(points[1], t), q = points[1].mix(points[2], t)
                let r = p.mix(q, t)
                try include(points.count == 3 ? r : r.mix(q.mix(points[2].mix(points[3], t), t), t))
            }
        }
        try flatten(points, tolerance: tolerance, depth: 0)
    }

    mutating func flatten(_ p: [Point2D], tolerance: Double, depth: Int) throws {
        guard work > 0, depth <= 32 else { throw ResourceError.limitExceeded }
        work -= 1
        let n = p.count - 1
        // Bound both lateral deviation and backtracking along the chord.
        var polygon = 0.0, deviation = 0.0
        for i in 1...n {
            polygon += try p[i - 1].distance(p[i])
            if i < n {
                let chord = p[0].mix(p[n], Double(i) / Double(n))
                deviation = max(deviation, try p[i].distance(chord))
            }
        }
        try requireFinite(polygon)
        if polygon == 0 { return }
        // A nonconstant loop needs at least two edges, even at coarse tolerance.
        if p[0] != p[n], deviation <= tolerance, polygon - (try p[0].distance(p[n])) <= tolerance {
            try append(p[0], p[n])
            return
        }
        let a = p[0].mix(p[1]), b = p[1].mix(p[2]), ab = a.mix(b)
        if n == 2 {
            try flatten([p[0], a, ab], tolerance: tolerance, depth: depth + 1)
            try flatten([ab, b, p[2]], tolerance: tolerance, depth: depth + 1)
        } else {
            let c = p[2].mix(p[3]), bc = b.mix(c), center = ab.mix(bc)
            try flatten([p[0], a, ab, center], tolerance: tolerance, depth: depth + 1)
            try flatten([center, bc, c, p[3]], tolerance: tolerance, depth: depth + 1)
        }
    }

    mutating func build(_ path: [PathElement2D], tolerance: Double) throws -> Rect2D {
        guard path.count <= work else { throw ResourceError.limitExceeded }
        work -= path.count
        var first: Point2D?, current: Point2D?
        func closeFill() {
            if let current, let first, current != first {
                closures.append(Edge(from: current, to: first, start: 0, end: 0))
            }
        }
        for element in path {
            if case let .move(p) = element {
                closeFill()
                try p.validate()
                first = p
                current = p
                continue
            }
            guard let start = current, let first else { throw GraphicsValueError.outOfRange }
            let end: Point2D
            switch element {
            case .move: continue
            case .close:
                end = first
                try append(start, end)
            case let .line(p):
                end = p
                try append(start, p)
            case let .quad(c, p):
                end = p
                try curve([start, c, p], tolerance: tolerance)
            case let .cubic(c, d, p):
                end = p
                try curve([start, c, d, p], tolerance: tolerance)
            }
            try include(start)
            try include(end)
            current = end
        }
        closeFill()
        if !low.x.isFinite {
            return Rect2D(origin: Point2D(x: 0, y: 0), size: Size2D(width: 0, height: 0))
        }
        let size = Size2D(width: high.x - low.x, height: high.y - low.y)
        try size.validate()
        return Rect2D(origin: low, size: size)
    }
}

public struct PathMeasure: Sendable {
    public let bounds: Rect2D
    public let length: Double
    private let edges, closures: [Edge]

    public init(_ path: [PathElement2D], tolerance: Double) throws {
        try requireFinite(tolerance)
        guard tolerance > 0 else { throw GraphicsValueError.outOfRange }
        var builder = PathBuilder()
        bounds = try builder.build(path, tolerance: tolerance)
        length = builder.length
        edges = builder.edges
        closures = builder.closures
    }

    public func sample(distance: Double) throws -> (point: Point2D, tangent: Point2D) {
        try requireFinite(distance)
        guard !edges.isEmpty, (0...length).contains(distance) else { throw GraphicsValueError.outOfRange }
        var lo = 0, hi = edges.count - 1
        while lo < hi {
            let i = (lo + hi) / 2
            if edges[i].end <= distance { lo = i + 1 } else { hi = i }
        }
        let edge = edges[lo]
        let span = try edge.from.distance(edge.to)
        let t = (distance - edge.start) / (edge.end - edge.start)
        return (distance == length ? edge.to : edge.from.mix(edge.to, t),
                Point2D(x: (edge.to.x - edge.from.x) / span, y: (edge.to.y - edge.from.y) / span))
    }

    public func contains(_ point: Point2D, rule: FillRule) -> Bool {
        guard point.x.isFinite, point.y.isFinite else { return false }
        var winding = 0
        for group in [edges, closures] {
            for edge in group {
                let a = edge.from, b = edge.to
                if point.y < min(a.y, b.y) || point.y > max(a.y, b.y) { continue }
                if a.y == b.y {
                    if (min(a.x, b.x)...max(a.x, b.x)).contains(point.x) { return true }
                    continue
                }
                let x = point.y == b.y ? b.x : a.x + (b.x - a.x) * ((point.y - a.y) / (b.y - a.y))
                if x == point.x { return true }
                if x > point.x && point.y < max(a.y, b.y) { winding += b.y > a.y ? 1 : -1 }
            }
        }
        return rule == .evenOdd ? !winding.isMultiple(of: 2) : winding != 0
    }

    public func strokeBounds(_ style: StrokeStyle) throws -> Rect2D {
        let cap = style.startCap == .square || style.endCap == .square ? 2.0.squareRoot() : 1
        let factor = style.join == .miter ? max(cap, style.miterLimit) : cap
        let pad = style.width * 0.5 * factor
        let origin = Point2D(x: bounds.origin.x - pad, y: bounds.origin.y - pad)
        let size = Size2D(width: bounds.size.width + 2 * pad, height: bounds.size.height + 2 * pad)
        try requireFinite(origin.x, origin.y, size.width, size.height, origin.x + size.width, origin.y + size.height)
        return Rect2D(origin: origin, size: size)
    }
}
