import Foundation
@_spi(Rendering) import GraphicsCore

/// The same path representation is used for clipping, knockout groups,
/// text masks and vector output. Never retain unclipped source commands
/// inside a result produced by a boolean operation.
final class PDFContour {
    private(set) var elements: [PathElement2D]
    private(set) var boundingBox = CGRect.null
    var boundingBoxOfPath: CGRect { boundingBox }
    var isEmpty: Bool { elements.isEmpty }

    init() { elements = [] }
    init(_ elements: [PathElement2D]) throws {
        self.elements = elements
        if !elements.isEmpty {
            boundingBox = try PDFGeometry.rect(PathMeasure.bounds(of: elements,
                transformedBy: Affine2D(a: 1, b: 0, c: 0, d: 1, tx: 0, ty: 0)))
        }
    }

    convenience init(rect: CGRect) {
        self.init()
        addRect(rect)
    }

    func addRect(_ box: CGRect) {
        guard !box.isEmpty else { return }
        boundingBox = boundingBox.union(box)
        elements += [.move(.init(x: box.minX, y: box.minY)), .line(.init(x: box.maxX, y: box.minY)),
                     .line(.init(x: box.maxX, y: box.maxY)), .line(.init(x: box.minX, y: box.maxY)), .close]
    }

    func addPath(_ path: PDFContour) {
        elements += path.elements
        boundingBox = boundingBox.union(path.boundingBox)
    }

    func isRect(_ result: inout CGRect) -> Bool {
        guard elements.count == 5 || elements.count == 6, case .move(let a) = elements[0],
              case .line(let b) = elements[1], case .line(let c) = elements[2], case .line(let d) = elements[3],
              elements.last == .close, elements.count == 5 || elements[4] == .line(a),
              !boundingBox.isEmpty,
              (a.x == b.x && b.y == c.y && c.x == d.x && d.y == a.y) ||
              (a.y == b.y && b.x == c.x && c.y == d.y && d.x == a.x) else { return false }
        result = boundingBox
        return true
    }

    func transformed(_ matrix: CGAffineTransform) throws -> PDFContour {
        try PDFContour(Geometry64.apply(PDFGeometry.transform(matrix), to: elements))
    }

    func normalized(using rule: FillRule) throws -> PDFContour {
        try PDFContour(PathBoolean.combine(elements, rule: rule))
    }

    func intersection(_ other: PDFContour, using rule: FillRule = .nonZero) throws -> PDFContour {
        guard boundingBox.intersects(other.boundingBox) else { return PDFContour() }
        return try PDFContour(PathBoolean.combine(elements, other.elements, operation: .intersection, rule: rule))
    }

    func subtracting(_ other: PDFContour) throws -> PDFContour {
        guard boundingBox.intersects(other.boundingBox) else { return self }
        return try PDFContour(PathBoolean.combine(elements, other.elements, operation: .difference))
    }

    func union(_ other: PDFContour) throws -> PDFContour {
        try PDFContour(PathBoolean.combine(elements, other.elements))
    }

    static func disk(x: Double, y: Double, radius: Double) throws -> PDFContour {
        guard radius > 0 else { return PDFContour() }
        let k = 0.5522847498307936 * radius
        func p(_ a: Double, _ b: Double) -> Point2D { Point2D(x: x + a, y: y + b) }
        return try PDFContour([.move(p(radius, 0)), .cubic(p(radius, k), p(k, radius), p(0, radius)),
            .cubic(p(-k, radius), p(-radius, k), p(-radius, 0)), .cubic(p(-radius, -k), p(-k, -radius), p(0, -radius)),
            .cubic(p(k, -radius), p(radius, -k), p(radius, 0)), .close])
    }

    /// Group holes with their containing shell for radial gradient projections.
    func components(_ rule: FillRule) throws -> [PDFContour] {
        let shape = try normalized(using: rule)
        var shells = [PDFContour](), holes = [(PDFContour, Point2D)]()
        var start = 0, area = 0.0
        var first = Point2D(x: 0, y: 0), last = first
        for (index, element) in shape.elements.enumerated() {
            switch element {
            case .move(let p): start = index; first = p; last = p; area = 0
            case .line(let p):
                area += (last.x - first.x) * (p.y - first.y) - (last.y - first.y) * (p.x - first.x)
                last = p
            case .close:
                let part = try PDFContour(Array(shape.elements[start...index]))
                if area > 0 { shells.append(part) } else if area < 0 { holes.append((part, first)) }
            default: throw PDFUnsupported("nonlinear boolean result")
            }
        }
        guard shells.count + holes.count <= 4096 else { throw PDFUnsupported("shading components") }
        shells.sort { $0.boundingBox.width < $1.boundingBox.width }
        for (hole, point) in holes {
            guard let shell = try shells.first(where: {
                try $0.boundingBox.contains(hole.boundingBox) &&
                    PathMeasure($0.elements, tolerance: 0.001).contains(point, rule: .nonZero)
            }) else { throw PDFUnsupported("uncontained shading contour") }
            shell.addPath(hole)
        }
        return shells
    }
}

extension PathBuffer2D {
    private func point(_ p: CGPoint) -> Point2D { Point2D(x: p.x, y: p.y) }
    var currentPoint: CGPoint { CGPoint(x: cursor.x, y: cursor.y) }
    var boundingBoxOfPath: CGRect {
        get throws { try isEmpty ? .null : PDFGeometry.rect(bounds()) }
    }
    func move(to p: CGPoint) { append(.move(point(p))) }
    func addLine(to p: CGPoint) { append(.line(point(p))) }
    func addQuadCurve(to p: CGPoint, control: CGPoint) { append(.quad(point(control), point(p))) }
    func addCurve(to p: CGPoint, control1: CGPoint, control2: CGPoint) {
        append(.cubic(point(control1), point(control2), point(p)))
    }
    func closeSubpath() { append(.close) }
    func addRect(_ rect: CGRect) {
        rectangle(Rect2D(origin: point(rect.origin), size: Size2D(width: rect.width, height: rect.height)))
    }
}

extension PDFPaintTarget {
    func appendContour(_ path: PDFContour) throws {
        if let page = self as? PDFOutputPage { page.appendElements(path.elements) }
        else { addPath(try PDFGeometry.path(path.elements)) }
    }
}
