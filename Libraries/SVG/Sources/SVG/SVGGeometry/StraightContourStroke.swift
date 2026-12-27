import Foundation
@_spi(Rendering) import GraphicsCore

struct StraightStrokeJoin {
    private let clipLimit, miterLimit: Double?

    init(_ style: StrokeStyle) {
        switch style.outlineJoin {
        case .miterClip(let limit): clipLimit = limit
        case .arcs: clipLimit = style.miterLimit // Both edges have zero curvature.
        case nil: clipLimit = nil
        }
        miterLimit = clipLimit ?? (style.join == .miter ? style.miterLimit : nil)
    }

    /// Emit the extensions to the bevel vertices in unit pen coordinates.
    func includeMiter(incoming: SIMD2<Double>, outgoing: SIMD2<Double>, p: SIMD2<Double>, q: SIMD2<Double>,
                      include: (SIMD2<Double>) throws -> Void) rethrows {
        guard let miterLimit else { return }
        let sum = incoming + outgoing, difference = incoming - outgoing
        let cosine = hypot(sum.x, sum.y) / 2, sine = hypot(difference.x, difference.y) / 2
        guard sine > 0 else { return }
        let ratio = 1 / cosine
        if ratio <= miterLimit {
            try include((difference / (2 * sine)) * ratio)
        } else if let clipLimit, clipLimit > cosine {
            // Intersect the two offset edges with the clipping plane.
            let advance = (clipLimit - cosine) / sine
            try include(p + incoming * advance)
            try include(q - outgoing * advance)
        }
    }
}

/// Additional support points from caps and joins in unit pen coordinates.
struct StrokeTerminals {
    typealias Vector = SIMD2<Double>

    private let style: StrokeStyle
    private let miter: StraightStrokeJoin
    private let axes: [Vector]

    init(_ style: StrokeStyle, penToReference: Affine2D) {
        self.style = style
        miter = StraightStrokeJoin(style)
        axes = [Vector(penToReference.a, penToReference.c), Vector(penToReference.b, penToReference.d)].compactMap { row in
            let length = hypot(row.x, row.y)
            return length > 0 ? row / length : nil
        }
    }

    /// Project a zero-length subpath's pen-aligned cap, excluding translation.
    static func pointPadding(_ cap: LineCap, radius: Double, projection: Affine2D) -> Vector {
        switch cap {
        case .butt: return .zero
        case .round:
            return Vector(hypot(projection.a, projection.c), hypot(projection.b, projection.d)) * radius
        case .square:
            return Vector(abs(projection.a) + abs(projection.c), abs(projection.b) + abs(projection.d)) * radius
        }
    }

    func include(incoming: Vector?, outgoing: Vector?, at include: (Vector) throws -> Void) rethrows {
        if let incoming, let outgoing {
            let turn = Self.cross(incoming, outgoing)
            let outward = turn < 0 ? -1.0 : 1.0
            let p = Self.normal(incoming) * outward, q = Self.normal(outgoing) * outward
            if style.outlineJoin == nil, style.join == .round {
                if turn != 0 {
                    try includeArc(where: { Self.cross(p, $0) * outward >= 0 && Self.cross($0, q) * outward >= 0 }, at: include)
                } else if Self.dot(incoming, outgoing) < 0 {
                    try includeArc(where: { Self.dot($0, incoming) >= 0 }, at: include)
                }
            } else {
                try miter.includeMiter(incoming: incoming, outgoing: outgoing, p: p, q: q, include: include)
            }
        } else if let outgoing {
            try includeCap(style.startCap, outward: -outgoing, at: include)
        } else if let incoming {
            try includeCap(style.endCap, outward: incoming, at: include)
        }
    }

    private func includeCap(_ cap: LineCap, outward: Vector, at include: (Vector) throws -> Void) rethrows {
        switch cap {
        case .butt: break
        case .square:
            let normal = Self.normal(outward)
            try include(outward + normal)
            try include(outward - normal)
        case .round:
            try includeArc(where: { Self.dot($0, outward) >= 0 }, at: include)
        }
    }

    private func includeArc(where contains: (Vector) -> Bool, at include: (Vector) throws -> Void) rethrows {
        // An axis extremum is inside the arc only when the corresponding
        // normalized row of the pen projection or its opposite lies on it.
        for direction in axes {
            if contains(direction) { try include(direction) }
            if contains(-direction) { try include(-direction) }
        }
    }

    static func normal(_ p: Vector) -> Vector { .init(p.y, -p.x) }
    static func cross(_ a: Vector, _ b: Vector) -> Double { a.x * b.y - a.y * b.x }
    static func dot(_ a: Vector, _ b: Vector) -> Double { a.x * b.x + a.y * b.y }
}

/// The undashed outline of a single open or closed contour of straight edges.
struct StraightContourStroke {
    private typealias Vector = SIMD2<Double>

    private let points, tangents: [Vector]
    private let closed: Bool
    private let style: StrokeStyle
    private let penToLocal: Affine2D

    var vertexCount: Int { points.count }

    init?(_ path: [PathElement2D], style: StrokeStyle, toPen: Affine2D, penToLocal: Affine2D) throws {
        guard case .move(let start)? = path.first else { return nil }
        let closed = if case .close? = path.last { true } else { false }
        var points = [Vector(start.x, start.y)]
        for (index, element) in path.dropFirst().dropLast(closed ? 1 : 0).enumerated() {
            if index.isMultiple(of: 512) { try Task.checkCancellation() }
            guard case .line(let end) = element else { return nil }
            let next = Vector(end.x, end.y)
            if points.last != next { points.append(next) }
        }
        if closed, points.last == points.first { points.removeLast() }
        guard points.count >= 2 else { return nil }

        var tangents = [Vector]()
        let edgeCount = closed ? points.count : points.count - 1
        tangents.reserveCapacity(edgeCount)
        for index in 0..<edgeCount {
            if index.isMultiple(of: 512) { try Task.checkCancellation() }
            let edge = Self.mapVector(points[(index + 1) % points.count] - points[index], in: toPen)
            let length = hypot(edge.x, edge.y)
            guard length.isFinite, length > 0 else { return nil }
            tangents.append(edge / length)
        }
        self.points = points
        self.tangents = tangents
        self.closed = closed
        self.style = style
        self.penToLocal = penToLocal
    }

    func bounds(in reference: Affine2D) throws -> Rect2D {
        let anchor = points[0]
        let origin = reference.map(Point2D(anchor.x, anchor.y))
        let penToReference = try Geometry64.compose(reference, penToLocal)
        let radius = style.width / 2
        let terminals = StrokeTerminals(style, penToReference: penToReference)
        var low = Vector.zero, high = Vector.zero

        for (index, point) in points.enumerated() {
            if index.isMultiple(of: 512) { try Task.checkCancellation() }
            let vertex = Self.mapVector(point - anchor, in: reference)
            func include(_ penOffset: Vector) throws {
                let position = vertex + Self.mapVector(penOffset * radius, in: penToReference)
                guard position.x.isFinite, position.y.isFinite else { throw SVGError.invalidGeometry }
                low = .init(min(low.x, position.x), min(low.y, position.y))
                high = .init(max(high.x, position.x), max(high.y, position.y))
            }
            func includeSides(_ tangent: Vector) throws {
                let normal = StrokeTerminals.normal(tangent)
                try include(normal)
                try include(-normal)
            }
            try include(.zero)
            let incoming = index > 0 ? tangents[index - 1] : (closed ? tangents.last : nil)
            let outgoing = index < tangents.count ? tangents[index] : nil
            if let incoming { try includeSides(incoming) }
            if let outgoing { try includeSides(outgoing) }
            try terminals.include(incoming: incoming, outgoing: outgoing, at: include)
        }
        let x = origin.x + low.x, y = origin.y + low.y, w = high.x - low.x, h = high.y - low.y
        guard x.isFinite, y.isFinite, w.isFinite, h.isFinite else { throw SVGError.invalidGeometry }
        return .init(origin: .init(x: x, y: y), size: .init(width: w, height: h))
    }

    private static func mapVector(_ p: Vector, in transform: Affine2D) -> Vector {
        .init(transform.a * p.x + transform.c * p.y, transform.b * p.x + transform.d * p.y)
    }
}
