/// Mutable PDF/SVG-style subpaths. Closing a contour resets the current
/// point to its start. A subsequent drawing command starts a new contour.
@_spi(Rendering) public final class PathBuffer2D {
    public private(set) var elements = [PathElement2D]()
    public private(set) var cursor = Point2D(x: 0, y: 0)
    private var start: Point2D?
    public init() {}
    public var isEmpty: Bool { elements.isEmpty }

    public func append(_ element: PathElement2D) {
        switch element {
        case .move(let p):
            if case .move? = elements.last { elements.removeLast() }
            start = p
            cursor = p
        case .close:
            guard let first = start else { return }
            cursor = first
            start = nil
        case .line(let p), .quad(_, let p), .cubic(_, _, let p):
            if start == nil {
                guard !elements.isEmpty else { return }
                append(.move(cursor))
            }
            cursor = p
        }
        elements.append(element)
    }

    public func append(contentsOf path: [PathElement2D]) {
        for element in path { append(element) }
    }

    public func rectangle(_ rect: Rect2D, radius: Double = 0) {
        let x = rect.origin.x, y = rect.origin.y
        let u = x + rect.size.width, v = y + rect.size.height
        let r = max(0, min(radius, rect.size.width / 2, rect.size.height / 2))
        let k = r * 0.5522847498307936
        func p(_ x: Double, _ y: Double) -> Point2D { Point2D(x: x, y: y) }
        append(.move(p(x + r, y)))
        append(.line(p(u - r, y)))
        if r > 0 { append(.cubic(p(u - r + k, y), p(u, y + r - k), p(u, y + r))) }
        append(.line(p(u, v - r)))
        if r > 0 { append(.cubic(p(u, v - r + k), p(u - r + k, v), p(u - r, v))) }
        append(.line(p(x + r, v)))
        if r > 0 {
            append(.cubic(p(x + r - k, v), p(x, v - r + k), p(x, v - r)))
            append(.line(p(x, y + r)))
            append(.cubic(p(x, y + r - k), p(x + r - k, y), p(x + r, y)))
        }
        append(.close)
    }

    public func ellipse(_ rect: Rect2D) {
        let rx = rect.size.width / 2, ry = rect.size.height / 2
        guard rx > 0, ry > 0 else { return }
        let x = rect.origin.x + rx, y = rect.origin.y + ry
        let k = 0.5522847498307936
        func p(_ dx: Double, _ dy: Double) -> Point2D { Point2D(x: x + dx, y: y + dy) }
        append(.move(p(rx, 0)))
        append(.cubic(p(rx, k * ry), p(k * rx, ry), p(0, ry)))
        append(.cubic(p(-k * rx, ry), p(-rx, k * ry), p(-rx, 0)))
        append(.cubic(p(-rx, -k * ry), p(-k * rx, -ry), p(0, -ry)))
        append(.cubic(p(k * rx, -ry), p(rx, -k * ry), p(rx, 0)))
        append(.close)
    }

    public func bounds() throws -> Rect2D {
        try PathMeasure.bounds(of: elements, transformedBy: Affine2D(a: 1, b: 0, c: 0, d: 1, tx: 0, ty: 0))
    }
}
