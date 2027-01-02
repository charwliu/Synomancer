import Foundation

/// Filled paths are implicitly closed. Split the sweep at vertices and crossings,
/// then use winding transitions to emit only the exterior edges of each strip.
/// Matching horizontal spans cancel, so adjacent strips never paint a seam.
@_spi(Rendering) public enum PathBoolean {
    public enum Operation { case union, intersection, difference }

    private struct Edge {
        let low, high: Point2D
        let delta: SIMD2<Int>
        let minX, maxX: Double

        init(low: Point2D, high: Point2D, delta: SIMD2<Int>) {
            self.low = low
            self.high = high
            self.delta = delta
            let span = high.x - low.x
            // Include the endpoint reached by the rounded interpolation as
            // well as the explicit endpoints returned by x(_:).
            let roundedEnd = low.x + span
            minX = span.isFinite ? min(low.x, high.x, roundedEnd) : -.infinity
            maxX = span.isFinite ? max(low.x, high.x, roundedEnd) : .infinity
        }

        func x(_ y: Double) -> Double {
            if y == low.y { return low.x }
            if y == high.y { return high.x }
            return low.x + (high.x - low.x) * ((y - low.y) / (high.y - low.y))
        }
    }

    private struct StripEdge {
        let index: Int
        var x: Double
    }

    private struct VertexRow {
        var first: (x: Double, index: Int)?
        var second: (x: Double, index: Int)?
        var additional = [Double: Int]()

        subscript(x: Double) -> Int? {
            if let first, x == first.x { return first.index }
            if let second, x == second.x { return second.index }
            return additional[x]
        }

        mutating func insert(_ x: Double, index: Int) {
            if first == nil {
                first = (x, index)
            } else if second == nil {
                second = (x, index)
            } else {
                additional[x] = index
            }
        }

        mutating func reset() {
            first = nil
            second = nil
            if !additional.isEmpty { additional.removeAll(keepingCapacity: true) }
        }
    }

    private struct Endpoint {
        let index: Int
        // Equal zeros share a vertex. Each link keeps its own snapped x.
        let x: Double
    }

    private struct Link {
        let start, end: Endpoint
        let previous: Int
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
                guard edge.minX <= other.maxX, other.minX <= edge.maxX else { continue }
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
        // The sweep emits links on two adjacent rows. Retain vertex indices
        // for stitching and recycle each row's horizontal lookup.
        var vertexY = [Double]()
        var heads = [Int]()
        var bottomVertices = VertexRow()
        var topVertices = VertexRow()
        var links = [Link]()
        func endpoint(_ point: Point2D, in row: inout VertexRow) -> Endpoint {
            if let index = row[point.x] { return Endpoint(index: index, x: point.x) }
            let index = vertexY.count
            row.insert(point.x, index: index)
            vertexY.append(point.y)
            heads.append(-1)
            return Endpoint(index: index, x: point.x)
        }
        func position(_ end: Endpoint) -> Point2D {
            Point2D(x: end.x, y: vertexY[end.index])
        }
        func link(_ a: Endpoint, _ b: Endpoint) throws {
            guard a.index != b.index else { return }
            guard links.count < 1_000_000 else { throw ResourceError.limitExceeded }
            let previous = heads[a.index]
            heads[a.index] = links.count
            links.append(Link(start: a, end: b, previous: previous))
        }
        var borders = [(Double, Int)]()
        func horizontal(_ y: Double) throws {
            var winding = 0, start = 0.0
            borders.sort { $0.0 < $1.0 }
            for (x, delta) in borders {
                if winding == 0 { start = x }
                winding += delta
                if winding == 0, x != start {
                    let a = endpoint(Point2D(x: start, y: y), in: &bottomVertices)
                    let b = endpoint(Point2D(x: x, y: y), in: &bottomVertices)
                    if delta < 0 { try link(a, b) } else { try link(b, a) }
                }
            }
            borders.removeAll(keepingCapacity: true)
        }
        var strip = [StripEdge]()
        var top = [(Double, Int)]()
        var cursor = 0
        let sorted = levels.sorted()
        for (y, end) in zip(sorted, sorted.dropFirst()) {
            let middle = y + (end - y) * 0.5
            strip.removeAll { edges[$0.index].high.y <= y }
            var lastX = -Double.infinity
            var needsSort = false
            for i in strip.indices {
                let x = edges[strip[i].index].x(middle)
                if x < lastX || x.isNaN { needsSort = true }
                strip[i].x = x
                lastX = x
            }
            while cursor < edges.count && edges[cursor].low.y <= y {
                let x = edges[cursor].x(middle)
                if x < lastX || x.isNaN { needsSort = true }
                strip.append(StripEdge(index: cursor, x: x))
                lastX = x
                cursor += 1
            }
            try charge(strip.count)
            // Tie order stays stable; only new crossings or edges can reorder a strip.
            if needsSort { strip.sort { $0.x < $1.x } }
            var winding = SIMD2<Int>.zero
            var i = 0
            while i < strip.count {
                let edge = edges[strip[i].index], x = strip[i].x
                let was = included(winding)
                repeat {
                    winding &+= edges[strip[i].index].delta
                    i += 1
                } while i < strip.count && strip[i].x == x
                guard included(winding) != was else { continue }
                let a = vertex(edge, y), b = vertex(edge, end)
                let lower = endpoint(a, in: &bottomVertices)
                let upper = endpoint(b, in: &topVertices)
                try link(was ? lower : upper, was ? upper : lower)
                borders.append((a.x, was ? -1 : 1))
                top.append((b.x, was ? 1 : -1))
            }
            try horizontal(y)
            swap(&borders, &top)
            swap(&bottomVertices, &topVertices)
            topVertices.reset()
        }
        if let y = sorted.last { try horizontal(y) }

        var result = [PathElement2D]()
        for first in links where heads[first.start.index] >= 0 {
            let start = position(first.start)
            var contour = [start]
            var p = first.start
            repeat {
                let next = heads[p.index]
                guard next >= 0 else { throw GraphicsValueError.outOfRange }
                let link = links[next]
                heads[p.index] = link.previous
                if link.end.index != first.start.index {
                    let q = position(link.end)
                    if contour.count > 1 {
                        let a = contour[contour.count - 2], b = position(p)
                        let cross = (b.x - a.x) * (q.y - a.y) - (b.y - a.y) * (q.x - a.x)
                        if cross == 0 { contour.removeLast() }
                    }
                    contour.append(q)
                }
                p = link.end
            } while p.index != first.start.index
            guard contour.count >= 3 else { continue }
            let area = zip(contour, contour.dropFirst()).reduce(0.0) { sum, pair in
                let (a, b) = pair
                return sum + (a.x - start.x) * (b.y - start.y) - (a.y - start.y) * (b.x - start.x)
            }
            guard area != 0 else { continue }
            result.append(.move(start))
            for point in contour.dropFirst() { result.append(.line(point)) }
            result.append(.close)
        }
        return result
    }
}
