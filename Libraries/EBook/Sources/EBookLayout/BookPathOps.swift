@_spi(Rendering) import GraphicsCore

extension BookPath {
    func flattened(threshold: Double) -> [PathElement2D] {
        (try? PathMeasure.flattened(elements, tolerance: threshold)) ?? []
    }

    func union(_ path: BookPath) -> BookPath { combine(path) { $0 || $1 } }
    func intersection(_ path: BookPath) -> BookPath { combine(path) { $0 && $1 } }
    func subtracting(_ path: BookPath) -> BookPath { combine(path) { $0 && !$1 } }
    func normalized(using rule: FillRule) -> BookPath { combine(BookPath(), rule: rule) { a, _ in a } }

    private struct Edge {
        let low, high: Point2D
        let winding: Int
        let second: Bool
        func x(_ y: Double) -> Double {
            if y == high.y { return high.x }
            return low.x + (high.x - low.x) * ((y - low.y) / (high.y - low.y))
        }
    }

    // Split the scan at vertices and proper crossings so the winding intervals
    // have the same order throughout each band. All output faces wind alike.
    private func combine(_ other: BookPath, rule: FillRule = .nonZero,
                         include: (Bool, Bool) -> Bool) -> BookPath {
        // Round shared vertices far below the flattening tolerance. In particular
        // sin(2π) at the end of an ellipse must not introduce a sub-ULP band
        // whose length cannot advance a path's cumulative arc length.
        func snap(_ value: Double) -> Double { (value * 1e8).rounded() / 1e8 }
        func vertex(_ p: Point2D) -> Point2D { .init(x: snap(p.x), y: snap(p.y)) }
        var edges = [Edge]()
        for (index, path) in [self, other].enumerated() {
            var start = Point2D.zero, current = start
            func line(_ p: Point2D) {
                defer { current = p }
                guard current.y != p.y else { return }
                let up = current.y < p.y
                edges.append(Edge(low: up ? current : p, high: up ? p : current,
                                  winding: up ? 1 : -1, second: index == 1))
            }
            for element in path.flattened(threshold: 0.01) {
                switch element {
                case .move(let p): line(start); start = vertex(p); current = start
                case .line(let p): line(vertex(p))
                case .close: line(start)
                default: return BookPath()
                }
            }
            line(start)
        }
        edges.sort { $0.low.y < $1.low.y }
        var events = Set<Double>(), active = [Edge]()
        // Bound the cost of overlapping edges and intersecting SVG contours.
        var work = 4_000_000
        for edge in edges {
            events.insert(edge.low.y)
            events.insert(edge.high.y)
            active.removeAll { $0.high.y <= edge.low.y }
            work -= active.count
            guard work >= 0 else { return BookPath() }
            for previous in active {
                let lo = edge.low.y, hi = min(edge.high.y, previous.high.y)
                let a = edge.low.x - previous.x(lo), b = edge.x(hi) - previous.x(hi)
                if a * b < 0 {
                    let cross = lo + (hi - lo) * (a / (a - b))
                    if lo < cross && cross < hi { events.insert(snap(cross)) }
                }
            }
            active.append(edge)
        }
        active.removeAll()
        var next = 0
        let result = BookPath(), levels = events.sorted()
        for (lo, hi) in zip(levels, levels.dropFirst()) {
            active.removeAll { $0.high.y <= lo }
            while next < edges.count, edges[next].low.y <= lo {
                active.append(edges[next])
                next += 1
            }
            work -= active.count
            guard work >= 0 else { return BookPath() }
            let mid = lo + (hi - lo) / 2
            active.sort { $0.x(mid) < $1.x(mid) }
            var a = 0, b = 0, left: Edge?
            for edge in active {
                if edge.second { b += edge.winding } else { a += edge.winding }
                if include(rule == .evenOdd ? !a.isMultiple(of: 2) : a != 0, b != 0) {
                    if left == nil { left = edge }
                } else if let start = left {
                    left = nil
                    guard start.x(mid) < edge.x(mid) else { continue }
                    guard result.elements.count < 500_000 else { return BookPath() }
                    result.move(to: .init(x: snap(start.x(lo)), y: lo))
                    result.addLine(to: .init(x: snap(edge.x(lo)), y: lo))
                    result.addLine(to: .init(x: snap(edge.x(hi)), y: hi))
                    result.addLine(to: .init(x: snap(start.x(hi)), y: hi))
                    result.closeSubpath()
                }
            }
        }
        return result
    }
}
