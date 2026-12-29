import CoreGraphics
import Foundation

/// The border is an appearance, never part of the editable vertices.
@_spi(PDFRendering) public struct PDFCloudBorder {
    public struct Curve {
        public let first, second, end: CGPoint
    }
    public let start: CGPoint
    public let curves: [Curve]
    public let bounds: CGRect

    public init(_ vertices: [CGPoint], width: CGFloat, intensity: CGFloat) throws {
        guard (3...8192).contains(vertices.count), (0...2).contains(intensity), (0...1000).contains(width),
              vertices.allSatisfy({ abs($0.x) < 1e9 && abs($0.y) < 1e9 }) else {
            throw PDFUnsupported("cloud border")
        }
        let spacing = max(5, width * (2 + intensity))
        start = vertices[0]
        var area: CGFloat = 0
        for i in vertices.indices {
            let a = vertices[i], b = vertices[(i + 1) % vertices.count]
            area += a.x * b.y - a.y * b.x
        }
        let sign: CGFloat = area < 0 ? -1 : 1
        var segments = [Curve]()
        var box = CGRect(origin: start, size: .zero)
        // Match the classic reader's cubic scallops and bound work for imported polygons.
        for i in vertices.indices {
            let a = vertices[i], b = vertices[(i + 1) % vertices.count]
            let dx = b.x - a.x, dy = b.y - a.y
            let n = max(1, min(40, 32768 / vertices.count, Int(ceil(hypot(dx, dy) / spacing))))
            let x = dx / CGFloat(n), y = dy / CGFloat(n)
            for j in 0..<n {
                let t = CGFloat(j)
                let end = CGPoint(x: a.x + x * (t + 1), y: a.y + y * (t + 1))
                let c1 = CGPoint(x: a.x + x * (t - 0.08) + y * sign * 0.67,
                                 y: a.y + y * (t - 0.08) - x * sign * 0.67)
                let c2 = CGPoint(x: end.x + x * 0.08 + y * sign * 0.67,
                                 y: end.y + y * 0.08 - x * sign * 0.67)
                segments.append(Curve(first: c1, second: c2, end: end))
                for point in [c1, c2, end] { box = box.union(CGRect(origin: point, size: .zero)) }
            }
        }
        curves = segments
        bounds = box.insetBy(dx: -width / 2 - 1, dy: -width / 2 - 1)
    }

    public init(box: CGRect, ellipse: Bool, width: CGFloat, intensity: CGFloat) throws {
        guard ellipse else {
            try self.init(Self.corners(box), width: width, intensity: intensity)
            return
        }
        guard !box.isEmpty, box.width < 1e9, box.height < 1e9, width.isFinite, intensity.isFinite else {
            throw PDFUnsupported("cloud ellipse")
        }
        let spacing = max(5, width * (2 + intensity))
        let perimeter = CGFloat.pi * hypot(box.width, box.height) / sqrt(2)
        let count = max(8, min(512, Int(ceil(perimeter / spacing))))
        let points = (0..<count).map { index -> CGPoint in
            let angle = 2 * CGFloat.pi * CGFloat(index) / CGFloat(count)
            return CGPoint(x: box.midX + cos(angle) * box.width / 2,
                           y: box.midY + sin(angle) * box.height / 2)
        }
        try self.init(points, width: width, intensity: intensity)
    }

    public static func corners(_ rect: CGRect) -> [CGPoint] {
        [rect.origin, CGPoint(x: rect.maxX, y: rect.minY), CGPoint(x: rect.maxX, y: rect.maxY),
         CGPoint(x: rect.minX, y: rect.maxY)]
    }

    func path() throws -> String {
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
        guard has(item, "BE") else { return nil }
        let effect = try require(dict(item, "BE"))
        let style = name(effect, "S") ?? "S"
        if style == "S" { return nil }
        guard style == "C", isClosed(kind) else {
            throw PDFUnsupported("border effect")
        }
        var amount: CGFloat = 0
        guard !has(effect, "I") || CGPDFDictionaryGetNumber(effect, "I", &amount),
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
