import CoreGraphics
import Foundation
import GraphicsCore

/// The border is an appearance, never part of the editable vertices.
@_spi(PDFRendering) public struct PDFCloudBorder {
    public struct Curve {
        public let first, second, end: Point2D
    }
    public let start: Point2D
    public let curves: [Curve]
    public let bounds: Rect2D

    public init(vertices: [Point2D], width: Double, intensity: Double) throws {
        guard (3...8192).contains(vertices.count), (0...2).contains(intensity), (0...1000).contains(width),
              vertices.allSatisfy({ abs($0.x) < 1e9 && abs($0.y) < 1e9 }) else {
            throw PDFUnsupported("cloud border")
        }
        let spacing = max(5, width * (2 + intensity))
        start = vertices[0]
        var area: Double = 0
        for i in vertices.indices {
            let a = vertices[i], b = vertices[(i + 1) % vertices.count]
            area += a.x * b.y - a.y * b.x
        }
        let sign: Double = area < 0 ? -1 : 1
        var segments = [Curve]()
        var minX = start.x, maxX = start.x, minY = start.y, maxY = start.y
        // Match the classic reader's cubic scallops and bound work for imported polygons.
        for i in vertices.indices {
            let a = vertices[i], b = vertices[(i + 1) % vertices.count]
            let dx = b.x - a.x, dy = b.y - a.y
            let n = max(1, min(40, 32768 / vertices.count, Int(ceil(hypot(dx, dy) / spacing))))
            let x = dx / Double(n), y = dy / Double(n)
            for j in 0..<n {
                let t = Double(j)
                let end = Point2D(x: a.x + x * (t + 1), y: a.y + y * (t + 1))
                let c1 = Point2D(x: a.x + x * (t - 0.08) + y * sign * 0.67,
                                 y: a.y + y * (t - 0.08) - x * sign * 0.67)
                let c2 = Point2D(x: end.x + x * 0.08 + y * sign * 0.67,
                                 y: end.y + y * 0.08 - x * sign * 0.67)
                segments.append(Curve(first: c1, second: c2, end: end))
                minX = min(minX, c1.x, c2.x, end.x)
                maxX = max(maxX, c1.x, c2.x, end.x)
                minY = min(minY, c1.y, c2.y, end.y)
                maxY = max(maxY, c1.y, c2.y, end.y)
            }
        }
        curves = segments
        let pad = width / 2 + 1
        bounds = Rect2D(origin: Point2D(x: minX - pad, y: minY - pad),
                        size: Size2D(width: maxX - minX + 2 * pad, height: maxY - minY + 2 * pad))
    }

    public init(rect box: Rect2D, ellipse: Bool, width: Double, intensity: Double) throws {
        let w = box.size.width, h = box.size.height
        guard w > 0, h > 0, w < 1e9, h < 1e9, (0...1000).contains(width), (0...2).contains(intensity) else {
            throw PDFUnsupported("cloud bounds")
        }
        guard ellipse else {
            try self.init(vertices: Self.corners(of: box), width: width, intensity: intensity)
            return
        }
        let spacing = max(5, width * (2 + intensity))
        let perimeter = Double.pi * hypot(w, h) / sqrt(2)
        let count = max(8, min(512, Int(ceil(perimeter / spacing))))
        let points = (0..<count).map { index -> Point2D in
            let angle = 2 * Double.pi * Double(index) / Double(count)
            return Point2D(x: box.origin.x + w / 2 + cos(angle) * w / 2,
                           y: box.origin.y + h / 2 + sin(angle) * h / 2)
        }
        try self.init(vertices: points, width: width, intensity: intensity)
    }

    public static func corners(of rect: Rect2D) -> [Point2D] {
        let right = rect.origin.x + rect.size.width, top = rect.origin.y + rect.size.height
        return [rect.origin, Point2D(x: right, y: rect.origin.y), Point2D(x: right, y: top),
         Point2D(x: rect.origin.x, y: top)]
    }

    func path() throws -> String {
        func pointString(_ p: Point2D) throws -> String {
            try numberString(p.x) + " " + numberString(p.y)
        }
        var result = try pointString(start) + " m "
        for (index, curve) in curves.enumerated() {
            if index.isMultiple(of: 256) { try Task.checkCancellation() }
            result += try "\(pointString(curve.first)) \(pointString(curve.second)) \(pointString(curve.end)) c "
        }
        return result + "h "
    }
}

extension PDFAnnotationStroke {
    static func cloud(_ item: Dict, kind: String) throws -> CGFloat? {
        try cloud(.borrowed(item), kind: kind)
    }

    static func cloud(_ item: ResourceDict, kind: String) throws -> CGFloat? {
        guard has(item, "BE") else { return nil }
        let effect = try require(dict(item, "BE"))
        let style = name(effect, "S") ?? "S"
        if style == "S" { return nil }
        guard style == "C", isClosed(kind) else {
            throw PDFUnsupported("border effect")
        }
        var amount: CGFloat = 0
        guard !has(effect, "I") || resourceNumber(effect, "I", &amount),
              (0...2).contains(amount) else { throw PDFUnsupported("cloud intensity") }
        return amount
    }

    var effect: String {
        get throws {
            guard let intensity = cloudIntensity else { return "<< /S /S >>" }
            return try "<< /S /C /I \(numberString(intensity)) >>"
        }
    }
}
