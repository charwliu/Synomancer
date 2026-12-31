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
