import Foundation
@_spi(Rendering) import GraphicsCore

final class BookPath {
    private(set) var elements: [PathElement2D]
    init(_ path: [PathElement2D] = []) { elements = path }
    var currentPoint: Point2D {
        var start = Point2D.zero, point = Point2D.zero
        for element in elements {
            switch element {
            case let .move(p): start = p; point = p
            case let .line(p), let .quad(_, p), let .cubic(_, _, p): point = p
            case .close: point = start
            }
        }
        return point
    }
    var isEmpty: Bool { elements.isEmpty }
    var boundingBoxOfPath: Rect2D {
        guard !isEmpty else { return .null }
        return (try? PathMeasure.bounds(of: elements, transformedBy: .identity)) ?? .null
    }
    func move(to p: Point2D) { elements.append(.move(p)) }
    func addLine(to p: Point2D) { elements.append(.line(p)) }
    func addQuadCurve(to p: Point2D, control a: Point2D) { elements.append(.quad(a, p)) }
    func addCurve(to p: Point2D, control1 a: Point2D, control2 b: Point2D) { elements.append(.cubic(a, b, p)) }
    func closeSubpath() { elements.append(.close) }
    func addLines(between points: [Point2D]) {
        if let first = points.first {
            move(to: first)
            elements += points.dropFirst().map(PathElement2D.line)
        }
    }
    func addPath(_ other: BookPath, transform: Affine2D = .identity) {
        elements += transform.isIdentity ? other.elements : other.elements.placed(by: transform)
    }
    func copy() -> BookPath? { BookPath(elements) }
    func copy(using t: inout Affine2D) -> BookPath? { BookPath(elements.placed(by: t)) }
    func contains(_ p: Point2D, using rule: FillRule = .nonZero) -> Bool {
        (try? PathMeasure(elements, tolerance: 0.01).contains(p, rule: rule)) ?? false
    }
    func addRect(_ r: Rect2D) {
        addLines(between: [r.origin, .init(x: r.maxX, y: r.minY),
                           .init(x: r.maxX, y: r.maxY), .init(x: r.minX, y: r.maxY)])
        closeSubpath()
    }
    convenience init(rect: Rect2D, transform: Affine2D?) {
        self.init()
        addRect(rect)
        if let transform { elements = elements.placed(by: transform) }
    }
    convenience init(ellipseIn box: Rect2D, transform: Affine2D?) {
        self.init()
        let matrix = (transform ?? .identity).translatedBy(x: box.midX, y: box.midY)
            .scaledBy(x: box.width / 2, y: box.height / 2)
        addRelativeArc(center: .zero, radius: 1, startAngle: 0, delta: 2 * .pi, transform: matrix)
        closeSubpath()
    }
    convenience init(roundedRect box: Rect2D, cornerWidth rx: Double, cornerHeight ry: Double, transform: Affine2D?) {
        self.init()
        for (index, center) in [(box.maxX-rx,box.maxY-ry),(box.minX+rx,box.maxY-ry),
                                (box.minX+rx,box.minY+ry),(box.maxX-rx,box.minY+ry)].enumerated() {
            let matrix = (transform ?? .identity).translatedBy(x: center.0, y: center.1).scaledBy(x: rx,y: ry)
            addRelativeArc(center: .zero, radius: 1, startAngle: Double(index) * .pi / 2, delta: .pi / 2, transform: matrix)
        }
        closeSubpath()
    }
    func addRelativeArc(center: Point2D, radius: Double, startAngle: Double, delta: Double, transform: Affine2D) {
        guard delta.isFinite, abs(delta) <= 2 * .pi + 1e-8 else { return }
        let count = max(1, Int(ceil(abs(delta) / (.pi / 2))))
        let step = delta / Double(count)
        let k = 4 / 3 * tan(step / 4)
        func point(_ a: Double, _ offset: Double) -> Point2D {
            Point2D(x: center.x + radius * (cos(a) - offset * sin(a)),
                    y: center.y + radius * (sin(a) + offset * cos(a))).applying(transform)
        }
        let start = point(startAngle, 0)
        if isEmpty { move(to: start) } else { addLine(to: start) }
        for i in 0..<count {
            let a = startAngle + Double(i) * step
            addCurve(to: point(a + step, 0), control1: point(a, k), control2: point(a + step, -k))
        }
    }
    func copy(strokingWithWidth width: Double, lineCap: LineCap, lineJoin: LineJoin, miterLimit: Double) -> BookPath {
        guard let pen = try? StrokeStyle(width: width, join: lineJoin, startCap: lineCap, endCap: lineCap,
                                         miterLimit: max(1, miterLimit)) else { return BookPath() }
        return BookPath((try? pen.strokeOutline(elements)) ?? [])
    }
    func copy(dashingWithPhase phase: Double, lengths: [Double]) -> BookPath {
        guard let pen = try? StrokeStyle(width: 1, dash: lengths, phase: phase) else { return BookPath() }
        return BookPath((try? pen.dashedPath(elements)) ?? [])
    }
}
