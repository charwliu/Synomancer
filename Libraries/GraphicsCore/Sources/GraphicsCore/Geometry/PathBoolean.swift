import Foundation

/// Filled paths are implicitly closed. Split the sweep at vertices and crossings,
/// then use winding transitions to emit only the exterior edges of each strip.
/// Matching horizontal spans cancel, so adjacent strips never paint a seam.
@_spi(Rendering) public enum PathBoolean {
    public enum Operation { case union, intersection, difference }

    private struct Edge {
        let low, high: Point2D
        let delta: SIMD2<Int>
        func x(_ y: Double) -> Double {
            if y == low.y { return low.x }
            if y == high.y { return high.x }
            return low.x + (high.x - low.x) * ((y - low.y) / (high.y - low.y))
        }
    }

    public static func combine(_ lhs: [PathElement2D], _ rhs: [PathElement2D] = [],
                               operation: Operation = .union, rule: FillRule = .nonZero,
                               otherRule: FillRule = .nonZero, tolerance: Double = 0.0005) throws -> [PathElement2D] {
        guard tolerance > 0, tolerance.isFinite else { throw GraphicsValueError.outOfRange }
        var edges = [Edge]()
        var levels = Set<Double>()
        var work = 32_000_000
        func charge(_ count: Int) throws {
            work -= count
            guard work >= 0 else { throw ResourceError.limitExceeded }
            try Task.checkCancellation()
        }
        // Match the writer's nine fractional digits on both axes. Otherwise
        // a sub-ulp sliver can retain an invisible mask's original opacity.
        func snap(_ x: Double) -> Double { abs(x) < 1e7 ? (x * 1e9).rounded() / 1e9 : x }
        func snapped(_ p: Point2D) -> Point2D { Point2D(x: snap(p.x), y: snap(p.y)) }
        func append(_ source: [PathElement2D], index: Int) throws {
            try PathMeasure.strokeContours(source, tolerance: tolerance) { points, _, _ in
                guard let final = points.last else { return }
                var last = snapped(final)
                try charge(points.count)
                for value in points {
                    let p = snapped(value)
                    defer { last = p }
                    guard p.y != last.y else { continue }
                    let up = last.y < p.y
                    var delta = SIMD2<Int>.zero
                    delta[index] = up ? 1 : -1
                    edges.append(Edge(low: up ? last : p, high: up ? p : last, delta: delta))
                    levels.insert(p.y)
                }
            }
        }
        try append(lhs, index: 0)
        try append(rhs, index: 1)
        guard !edges.isEmpty else { return [] }
        edges.sort { $0.low.y < $1.low.y }
        var active = [Edge]()
        for edge in edges {
            try charge(active.count)
            active.removeAll { $0.high.y <= edge.low.y }
            levels.insert(edge.high.y)
            for other in active {
                let a = edge.low.y, b = min(edge.high.y, other.high.y)
                let u = edge.low.x - other.x(a), v = edge.x(b) - other.x(b)
                if u * v < 0 {
                    let y = snap(a + (b - a) * (u / (u - v)))
                    if y > a && y < b { levels.insert(y) }
                }
            }
            active.append(edge)
        }

        // Match shared vertices to PDF output precision, including intersections
        // computed from two different edges.
        func vertex(_ edge: Edge, _ y: Double) -> Point2D {
            let x = edge.x(y)
            return Point2D(x: snap(x), y: y)
        }
        func included(_ winding: SIMD2<Int>) -> Bool {
            let a = rule == .nonZero ? winding.x != 0 : winding.x & 1 != 0
            let b = otherRule == .nonZero ? winding.y != 0 : winding.y & 1 != 0
            switch operation {
            case .union: return a || b
            case .intersection: return a && b
            case .difference: return a && !b
            }
        }
        var links = [Point2D: [Point2D]]()
        var starts = [Point2D]()
        func link(_ a: Point2D, _ b: Point2D) throws {
            guard a != b else { return }
            guard starts.count < 1_000_000 else { throw ResourceError.limitExceeded }
            links[a, default: []].append(b)
            starts.append(a)
        }
        var borders = [(Double, Int)]()
        func horizontal(_ y: Double) throws {
            var winding = 0, start = 0.0
            for (x, delta) in borders.sorted(by: { $0.0 < $1.0 }) {
                if winding == 0 { start = x }
                winding += delta
                if winding == 0 {
                    let a = Point2D(x: start, y: y), b = Point2D(x: x, y: y)
                    if delta < 0 { try link(a, b) } else { try link(b, a) }
                }
            }
            borders.removeAll(keepingCapacity: true)
        }
        active.removeAll(keepingCapacity: true)
        var cursor = 0
        let sorted = levels.sorted()
        for (y, end) in zip(sorted, sorted.dropFirst()) {
            active.removeAll { $0.high.y <= y }
            while cursor < edges.count && edges[cursor].low.y <= y {
                active.append(edges[cursor])
                cursor += 1
            }
            try charge(active.count)
            let middle = y + (end - y) * 0.5
            active.sort { $0.x(middle) < $1.x(middle) }
            var winding = SIMD2<Int>.zero
            var top = [(Double, Int)]()
            var i = 0
            while i < active.count {
                let edge = active[i], x = edge.x(middle)
                let was = included(winding)
                repeat {
                    winding &+= active[i].delta
                    i += 1
                } while i < active.count && active[i].x(middle) == x
                guard included(winding) != was else { continue }
                let a = vertex(edge, y), b = vertex(edge, end)
                try link(was ? a : b, was ? b : a)
                borders.append((a.x, was ? -1 : 1))
                top.append((b.x, was ? 1 : -1))
            }
            try horizontal(y)
            borders = top
        }
        if let y = sorted.last { try horizontal(y) }

        var result = [PathElement2D]()
        for start in starts where links[start]?.isEmpty == false {
            var contour = [start], p = start
            repeat {
                guard let q = links[p]?.popLast() else { throw GraphicsValueError.outOfRange }
                if q != start {
                    if contour.count > 1 {
                        let a = contour[contour.count - 2]
                        let cross = (p.x - a.x) * (q.y - a.y) - (p.y - a.y) * (q.x - a.x)
                        if cross == 0 { contour.removeLast() }
                    }
                    contour.append(q)
                }
                p = q
            } while p != start
            guard contour.count >= 3 else { continue }
            let area = zip(contour, contour.dropFirst()).reduce(0.0) { sum, pair in
                let (a, b) = pair
                return sum + (a.x - start.x) * (b.y - start.y) - (a.y - start.y) * (b.x - start.x)
            }
            guard area != 0 else { continue }
            result.append(.move(start))
            result += contour.dropFirst().map(PathElement2D.line)
            result.append(.close)
        }
        return result
    }
}
