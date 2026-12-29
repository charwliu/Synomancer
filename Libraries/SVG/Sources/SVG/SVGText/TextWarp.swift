import Foundation
import GraphicsCore

/// Input x is distance along the guide, y is signed distance along its normal.
/// Both renderers consume the resulting paths, never an affine glyph substitute.
struct TextWarp {
    let guide: PathMeasure
    let scale: Double
    let closed: Bool

    func point(_ p: Point2D) throws -> Point2D {
        guard p.x.isFinite, p.y.isFinite else { throw SVGError.invalidGeometry }
        let s = closed ? guide.wrappedDistance(p.x) : min(guide.length, max(0, p.x))
        let sample = try guide.sample(distance: s)
        // A centered chord avoids jumps in the normal at flattening vertices.
        let window = min(0.5 / scale, guide.length / 8)
        let radius = closed ? window : min(window, s, guide.length - s)
        var t = sample.tangent
        if radius > 0 {
            let before = closed ? guide.wrappedDistance(s - radius) : max(0, s - radius)
            let after = closed ? guide.wrappedDistance(s + radius) : min(guide.length, s + radius)
            let v = try guide.sample(distance: after).point - guide.sample(distance: before).point
            let length = hypot(v.x, v.y)
            if length > radius { t = Point2D(v.x / length, v.y / length) }
        }
        // Keep overhanging ink past the endpoints on the endpoint tangents.
        let extra = closed ? 0 : p.x - s
        let q = sample.point + Point2D(extra * t.x - p.y * t.y, extra * t.y + p.y * t.x)
        guard q.x.isFinite, q.y.isFinite else { throw SVGError.invalidGeometry }
        return q
    }

    /// A straight edge in glyph space can become a curve, including the
    /// closing edge of a contour. Bound sampling by the viewport and quota.
    func path(_ source: [PathElement2D], remaining: inout Int) throws -> [PathElement2D] {
        var ends: [Int] = []
        return try path(source, glyphEnds: &ends, remaining: &remaining)
    }

    /// Remap glyph boundaries as edges subdivide. A move begins a contour,
    /// not necessarily a new glyph. Empty glyphs share an end index.
    func path(_ source: [PathElement2D], glyphEnds: inout [Int], remaining: inout Int) throws -> [PathElement2D] {
        var ordinal = 0
        var output: [PathElement2D] = []
        var current = Point2D.zero, start = Point2D.zero
        func emit(_ edge: PathElement2D) throws {
            guard remaining > 0 else { throw SVGError.limitExceeded }
            if output.count.isMultiple(of: 256) { try Task.checkCancellation() }
            remaining -= 1
            output.append(edge)
        }
        func interpolate(_ a: Point2D, _ b: Point2D, _ t: Double) -> Point2D {
            Point2D(a.x + (b.x - a.x) * t, a.y + (b.y - a.y) * t)
        }
        func distance(_ a: Point2D, _ b: Point2D) -> Double { hypot(a.x - b.x, a.y - b.y) }
        func trace(_ end: Point2D, speed: Double, at: (Double) -> Point2D) throws {
            let steps = ceil(speed * scale)
            guard steps.isFinite, steps <= Double(remaining), steps < Double(Int.max) else {
                throw SVGError.limitExceeded
            }
            let count = max(1, Int(steps))
            for i in 1..<count {
                try emit(.line(point(at(Double(i) / Double(count)))))
            }
            try emit(.line(point(end)))
            current = end
        }
        for (index, edge) in source.enumerated() {
            while ordinal < glyphEnds.count && glyphEnds[ordinal] == index {
                glyphEnds[ordinal] = output.count
                ordinal += 1
            }
            let a = current
            switch edge {
            case .move(let p):
                start = p
                current = p
                try emit(.move(point(p)))
            case .line(let p):
                try trace(p, speed: abs(a.x - p.x)) { interpolate(a, p, $0) }
            case .quad(let b, let p):
                try trace(p, speed: 2 * max(distance(a, b), distance(b, p))) { t in
                    interpolate(interpolate(a, b, t), interpolate(b, p, t), t)
                }
            case .cubic(let b, let c, let p):
                try trace(p, speed: 3 * max(distance(a, b), distance(b, c), distance(c, p))) { t in
                    let mid = interpolate(b, c, t)
                    return interpolate(interpolate(interpolate(a, b, t), mid, t),
                                       interpolate(mid, interpolate(c, p, t), t), t)
                }
            case .close:
                if a != start {
                    try trace(start, speed: abs(a.x - start.x)) { interpolate(a, start, $0) }
                }
                try emit(.close)
            }
        }
        while ordinal < glyphEnds.count {
            guard glyphEnds[ordinal] == source.count else { throw SVGError.invalidGeometry }
            glyphEnds[ordinal] = output.count
            ordinal += 1
        }
        return output
    }
}

extension PathMeasure {
    func wrappedDistance(_ distance: Double) -> Double {
        let remainder = distance.truncatingRemainder(dividingBy: length)
        return remainder < 0 ? remainder + length : remainder
    }
}
