import Foundation
@_spi(Rendering) import GraphicsCore

/// Bounds of a continuous stroke on a sharp rectangle with straight joins.
struct RectangleStroke {
    private typealias Vector = SIMD2<Double>

    let box: Rect2D
    let style: StrokeStyle
    let toPen, penToLocal: Affine2D

    func bounds(in reference: Affine2D) throws -> Rect2D? {
        let horizontal = Vector(toPen.a, toPen.b), vertical = Vector(toPen.c, toPen.d)
        let horizontalLength = hypot(horizontal.x, horizontal.y), verticalLength = hypot(vertical.x, vertical.y)
        guard horizontalLength > 0, verticalLength > 0, horizontalLength.isFinite, verticalLength.isFinite else { return nil }
        let u = horizontal / horizontalLength, v = vertical / verticalLength
        let turn = u.x * v.y - u.y * v.x
        guard turn != 0 else { return nil }
        let outward = turn > 0 ? 1.0 : -1.0

        let clipLimit: Double?
        switch style.outlineJoin {
        case .miterClip(let limit): clipLimit = limit
        case .arcs: clipLimit = style.miterLimit // Both edges have zero curvature.
        case nil: clipLimit = nil
        }
        let miterLimit: Double? = clipLimit ?? (style.join == .miter ? style.miterLimit : nil)
        let radius = style.width / 2
        let penToReference = try Geometry64.compose(reference, penToLocal)
        let half = Vector(box.size.width / 2, box.size.height / 2)
        let center = reference.map(box.origin + Point2D(half.x, half.y))
        var extent = Vector.zero

        func includeCorner(_ corner: Vector, incoming: Vector, outgoing: Vector) throws {
            let projectedCorner = Self.mapVector(corner, in: reference)
            func include(_ penOffset: Vector) throws {
                let point = projectedCorner + Self.mapVector(penOffset * radius, in: penToReference)
                guard point.x.isFinite, point.y.isFinite else { throw SVGError.invalidGeometry }
                extent = .init(max(extent.x, abs(point.x)), max(extent.y, abs(point.y)))
            }

            let p = Vector(incoming.y, -incoming.x) * outward
            let q = Vector(outgoing.y, -outgoing.x) * outward
            try include(p)
            try include(q)
            guard let miterLimit else { return }

            let sum = incoming + outgoing, difference = incoming - outgoing
            let cosine = hypot(sum.x, sum.y) / 2, sine = hypot(difference.x, difference.y) / 2
            guard sine > 0 else { return }
            let ratio = 1 / cosine
            if ratio <= miterLimit {
                try include((difference / (2 * sine)) * ratio)
            } else if let clipLimit, clipLimit > cosine {
                // Intersect both outer edges with the limit plane. The bevel
                // vertices still bound the ends of the two stroke strips.
                let advance = (clipLimit - cosine) / sine
                try include(p + incoming * advance)
                try include(q - outgoing * advance)
            }
        }

        // The other two joins are opposite by central symmetry.
        try includeCorner(.init(half.x, -half.y), incoming: u, outgoing: v)
        try includeCorner(half, incoming: v, outgoing: -u)
        let origin = Point2D(center.x - extent.x, center.y - extent.y)
        let size = Size2D(width: 2 * extent.x, height: 2 * extent.y)
        guard origin.x.isFinite, origin.y.isFinite, size.width.isFinite, size.height.isFinite else {
            throw SVGError.invalidGeometry
        }
        return .init(origin: origin, size: size)
    }

    private static func mapVector(_ p: Vector, in transform: Affine2D) -> Vector {
        .init(transform.a * p.x + transform.c * p.y, transform.b * p.x + transform.d * p.y)
    }
}
