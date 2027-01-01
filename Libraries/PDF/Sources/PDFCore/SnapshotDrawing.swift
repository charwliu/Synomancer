@_spi(Rendering) import GraphicsCore
import Foundation

/// Encode the same paths used for interactive hit testing, without rasterizing the appearance.
public struct PDFSnapshotDrawing: Sendable {
    let action: PDFPageEdit
    let attributes: String
    let body: String
    let resources: String
    let stroked: Bool
    let ink: Bool

    public init(action: PDFPageEdit, path: [PathElement2D], border: [PathElement2D]? = nil,
                heads: [[PathElement2D]] = [], stroke: Bool, fill: PDFInkColor? = nil, fillOpacity: Double = 1,
                dashes: [Double] = [], cloud: Double? = nil, pattern: [PathElement2D]? = nil,
                dots: Bool = false, patternOpacity: Double = 0.3, hatch: PDFAnnotationHatch = PDFAnnotationHatch()) throws {
        guard !path.isEmpty, heads.count <= 2, dashes.count <= 16,
              dashes.allSatisfy({ $0.isFinite && $0 > 0 }), (0...1).contains(fillOpacity),
              (0...1).contains(patternOpacity) else { throw PDFUnsupported("drawing style") }
        let width: Double
        var fields = ""
        var open = false
        var isLine = false
        var pen = false
        switch action {
        case .square(_, let w, _), .ellipse(_, let w, _):
            width = w
        case .line(let start, let end, let arrow, let w, _):
            guard arrow == !heads.isEmpty, start != end,
                  dashes.isEmpty || hypot(start.x - end.x, start.y - end.y) / (dashes.min() ?? 1) <= 20_000
            else { throw PDFUnsupported("arrow geometry") }
            isLine = true
            open = true
            width = w
            fields = try "/L [\(pointString(start)) \(pointString(end))] /LE [/\(heads.count == 2 ? "ClosedArrow" : "None") /\(heads.isEmpty ? "None" : "ClosedArrow")]"
        case .polyline(let points, let closed, let w, _):
            guard (2...8192).contains(points.count) else { throw PDFUnsupported("drawing vertices") }
            open = !closed
            width = w
            fields = try "/Vertices [" + points.map(pointString).joined(separator: " ") + "]"
        case .ink(_, let w, _):
            width = w
            pen = true
        default: throw PDFUnsupported("snapshot geometry")
        }
        guard (0.01...100).contains(width), heads.isEmpty || isLine,
              !open || (fill == nil && pattern == nil) else {
            throw PDFUnsupported("drawing width or fill")
        }
        let dash = try dashes.map(numberString).joined(separator: " ")
        let line = try numberString(width)
        if !pen {
            fields += " /BS << /W \(stroke ? line : "0")"
            if !dashes.isEmpty { fields += " /S /D /D [\(dash)]" }
            fields += " >>"
        }
        if let cloud {
            guard (0...2).contains(cloud) else { throw PDFUnsupported("cloud intensity") }
            fields += try " /BE << /S /C /I \(numberString(cloud)) >>"
        }
        var output = ""
        var states = ""
        let outline = try Self.encode(path)
        if let fill {
            let rgb = try [fill.r, fill.g, fill.b].map { component in
                guard (0...1).contains(component) else { throw PDFUnsupported("fill color") }
                return try numberString(Double(component))
            }.joined(separator: " ")
            fields += " /IC [\(rgb)]"
            states += try " /Interior << /ca \(numberString(fillOpacity)) >>"
            output += "q \(rgb) rg /Interior gs \(outline)f Q\n"
        }
        if let pattern {
            fields += hatch.attributes
            let opacity = try numberString(patternOpacity)
            states += " /Hatch << /CA \(opacity) /ca \(opacity) >>"
            output += try "q \(outline)W n /Hatch gs [] 0 d 0 J \(numberString(hatch.width)) w \(Self.encode(pattern))\(dots ? "f" : "S") Q\n"
        }
        if stroke {
            if pen {
                output += outline + "f\n"
            } else if !heads.isEmpty {
                // Apply alpha once, including the joints between the shaft and its heads.
                let arrow = try Self.arrowOutline(border ?? path, heads: heads, width: width, dashes: dashes)
                guard !arrow.isEmpty else { throw PDFUnsupported("empty arrow") }
                output += try Self.encode(arrow) + "f\n"
            } else {
                let shaft = try border.map(Self.encode) ?? outline
                output += "\(line) w 1 J 1 j [\(dash)] 0 d \(shaft)S\n"
            }
        }
        guard !output.isEmpty, output.utf8.count <= 8 << 20 else { throw PDFUnsupported("empty or oversized drawing") }
        self.action = action
        attributes = fields
        resources = states
        body = output
        stroked = stroke
        ink = pen
    }

    @_spi(PDFRendering) public static func arrowOutline(_ shaft: [PathElement2D], heads: [[PathElement2D]],
                                                     width: Double, dashes: [Double]) throws -> [PathElement2D] {
        let style = try StrokeStyle(width: width, join: .round, startCap: .round, endCap: .round,
                                    miterLimit: 1, dash: dashes)
        var outline = try PathBoolean.combine(style.strokeOutline(style.dashedPath(shaft)))
        for head in heads {
            let tip = try PathBoolean.combine(head, style.strokeOutline(head))
            outline = try PathBoolean.combine(outline, tip)
        }
        return outline
    }

    static func encode(_ elements: [PathElement2D]) throws -> String {
        guard elements.count <= 100_000 else { throw PDFUnsupported("drawing path budget") }
        return try outputPath(elements, number: numberString, separator: " ")
    }
}

/// The filled appearance of a straight line with one or two closed heads.
@_spi(PDFRendering) public struct PDFStraightArrow {
    public let bounds: Rect2D
    private let shaft: [PathElement2D]
    private let heads: [[PathElement2D]]
    private let width: Double

    public init?(from start: Point2D, to end: Point2D, width: Double,
                 startHead: Bool, endHead: Bool) {
        let length = hypot(end.x - start.x, end.y - start.y)
        guard startHead || endHead, width.isFinite, width > 0, length.isFinite, length > 0 else { return nil }
        self.width = width
        let x = (end.x - start.x) / length, y = (end.y - start.y) / length
        let depth = min(length / 3, width * 6)
        let halfSpan = max(width * 0.55, depth * 0.375)
        // Overlap the shaft slightly before taking the union. The resulting
        // single fill has no antialiasing seam or double opacity at either joint.
        let inset = depth - min(width / 2, depth / 4)
        let shaftStart = startHead ? Point2D(x: start.x + x * inset, y: start.y + y * inset) : start
        let shaftEnd = endHead ? Point2D(x: end.x - x * inset, y: end.y - y * inset) : end
        shaft = [.move(shaftStart), .line(shaftEnd)]
        var extent = Rect2D(origin: start, size: .zero).union(Rect2D(origin: end, size: .zero))
            .insetBy(dx: -width / 2, dy: -width / 2)
        func triangle(tip: Point2D, direction: Double) -> [PathElement2D] {
            let baseX = tip.x - direction * x * depth, baseY = tip.y - direction * y * depth
            let left = Point2D(x: baseX - y * halfSpan, y: baseY + x * halfSpan)
            let right = Point2D(x: baseX + y * halfSpan, y: baseY - x * halfSpan)
            extent = extent.union(Rect2D(origin: left, size: .zero)).union(Rect2D(origin: right, size: .zero))
            return [.move(tip), .line(left), .line(right), .close]
        }
        var heads: [[PathElement2D]] = []
        if startHead { heads.append(triangle(tip: start, direction: -1)) }
        if endHead { heads.append(triangle(tip: end, direction: 1)) }
        self.heads = heads
        bounds = extent
    }

    init?(from start: Point2D, to end: Point2D, width: Double, ends: (PDFLineStyle, PDFLineStyle)) {
        guard (ends.0 == .none || ends.0 == .closedArrow), (ends.1 == .none || ends.1 == .closedArrow) else { return nil }
        self.init(from: start, to: end, width: width, startHead: ends.0 == .closedArrow, endHead: ends.1 == .closedArrow)
    }

    public func outline(dashes: [Double] = []) throws -> [PathElement2D] {
        let style = try StrokeStyle(width: width, join: .miter, startCap: .butt, endCap: .butt,
                                    miterLimit: 1, dash: dashes)
        var outline = try style.strokeOutline(style.dashedPath(shaft))
        for head in heads { outline = try PathBoolean.combine(outline, head) }
        return outline
    }
}
