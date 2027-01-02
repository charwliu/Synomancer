@_spi(PDFRendering) @_spi(Rendering) import GraphicsCore
import Foundation
import PDFObjectStore

public struct PDFReadOnly: Error {}

public struct PDFInkColor: Sendable, Equatable {
    public let r, g, b: Double

    static func read(_ item: ResourceDict, key: String) throws -> Self? {
        guard has(item, key) else { return nil }
        let array = try require(list(item, key))
        let count = resourceCount(array)
        if count == 0 { return nil }
        guard [1, 3, 4].contains(count) else { throw PDFUnsupported("shape color components") }
        return try fromComponents(numbers(array, count))
    }

    static func fromComponents(_ components: [Double]) throws -> Self {
        let count = components.count
        guard [1, 3, 4].contains(count) else { throw PDFUnsupported("shape color components") }
        var values = components.map { Double($0) }
        guard values.allSatisfy({ (0...1).contains($0) }) else { throw PDFUnsupported("shape color range") }
        if count == 1 { values = Array(repeating: values[0], count: 3) }
        if count == 4 {
            values = try PDFColorProfile.deviceCMYK.rgb(values, intent: .relativeColorimetric)
        }
        return Self(red: values[0], green: values[1], blue: values[2])
    }

    static func defaultInk(_ kind: String) -> Self {
        ["Highlight", "Text"].contains(kind) ? Self(red: 1, green: 0.84, blue: 0) : Self(red: 0, green: 0, blue: 0)
    }

    static func supportsColor(_ kind: String) -> Bool {
        PDFMarkupStyle(rawValue: kind) != nil ||
            ["Text", "Ink", "Square", "Circle", "Line", "PolyLine", "Polygon"].contains(kind)
    }

    func encoded() throws -> Data {
        let rgb = try checkedComponents().map { try numberString($0) }.joined(separator: " ")
        return Data("[\(rgb)]".utf8)
    }

    func checkedComponents() throws -> [Double] {
        let values = [r, g, b]
        guard values.allSatisfy({ (0...1).contains($0) }) else { throw PDFUnsupported("annotation RGB range") }
        return values
    }

    public init(red: Double, green: Double, blue: Double) {
        r = red
        g = green
        b = blue
    }
    public static let yellow = Self(red: 1, green: 0.82, blue: 0)
    public static let red = Self(red: 0.9, green: 0.12, blue: 0.09)
}

public enum PDFMarkupStyle: String, Sendable {
    case highlight = "Highlight"
    case underline = "Underline"
    case strikeOut = "StrikeOut"
    case squiggly = "Squiggly"
    /// Pending review only. Use PDFRedactedCopy for permanent content removal.
    case redact = "Redact"

    @_spi(PDFRendering) public func opacity(from source: PDFMarkupStyle, alpha: Double) -> Double {
        guard source != self else { return alpha }
        if self == .highlight { return min(alpha, 0.32) }
        return source == .highlight && abs(alpha - 0.32) < 0.000001 ? 1 : alpha
    }
}

/// Geometry is in the same page coordinates as PDFReadingPage, before
/// any rotations in this transaction. Existing annotation indices are
/// zero-based positions in the source Annots array, including hidden items.
public enum PDFPageEdit: Sendable {
    case markup(PDFMarkupStyle, quads: [PDFTextQuad], color: PDFInkColor)
    case ink(paths: [[Point2D]], width: Double, color: PDFInkColor)
    case square(Rect2D, width: Double, color: PDFInkColor)
    case ellipse(Rect2D, width: Double, color: PDFInkColor)
    case line(from: Point2D, to: Point2D, arrow: Bool, width: Double, color: PDFInkColor)
    case polyline(points: [Point2D], closed: Bool, width: Double, color: PDFInkColor)
    case note(at: Point2D, text: String, color: PDFInkColor)
    /// Rotation is counterclockwise in the visible page. Signatures keep their aspect ratio.
    case vectorStamp(in: Rect2D, stamp: PDFVectorStamp)
    case imageStamp(in: Rect2D, image: PDFStampImage, signature: Bool, rotation: Int)
    case styledText(in: Rect2D, text: String, style: PDFTextBoxStyle)
    case freeText(in: Rect2D, text: String, size: Double, color: PDFInkColor)
    case setText(index: Int, value: String)
    case setChecked(index: Int, value: Bool)
    case setChoice(index: Int, indices: [Int])
    case link(in: Rect2D, to: PDFReadingLink)
    case actionLink(in: Rect2D, action: PDFLinkAction)
    case namedLink(in: Rect2D, name: PDFActionNamedName)
    case retarget(index: Int, to: PDFReadingLink)
    /// A nil target keeps the complete authored destination or action.
    case reshapeLink(index: Int, in: Rect2D, to: PDFReadingLink?)
    case comment(index: Int, text: String)
    case reply(index: Int, text: String, author: String)
    case review(index: Int, state: PDFReviewState, author: String?)
    case move(index: Int, by: Size2D)
    case remove(index: Int)
    case rotate(quarterTurns: Int)
}

struct PopupWindow: Sendable {
    let rect: String
    let open: Bool

    init(bounds: Rect2D, open: Bool) throws {
        guard !bounds.isEmpty, !bounds.isInfinite else { throw PDFUnsupported("popup bounds") }
        rect = try "[\(pointString(bounds.origin)) \(pointString(Point2D(x: bounds.maxX, y: bounds.maxY)))]"
        self.open = open
    }

    func write(_ ref: PDFObjectReference, parent: Data, page: PDFObjectReference, store: PDFObjectStore) throws {
        let body = "<< /Type /Annot /Subtype /Popup /P \(page.token) /Rect \(rect) /Open \(open)"
            + " /Parent \(String(decoding: parent, as: UTF8.self)) >>"
        try store.replace(ref, with: Data(body.utf8))
    }
}

enum PopupChange: Sendable {
    case write(PopupWindow), remove
}

struct AnnotationMetadata: Sendable {
    enum Mode: Sendable { case combined, only, widget }
    var mode = Mode.combined
    var restoresDisplay = false
    var fields = [String: Data]()
    var removing = Set<String>()
    var popup: PopupChange?
    var widgetAppearance: WidgetAppearance?
    var stampState: PDFValue?
    var isEmpty: Bool { fields.isEmpty && removing.isEmpty && popup == nil && widgetAppearance == nil && stampState == nil }
}

public enum PDFInteriorEdit: Sendable {
    case clear
    /// Leave color nil to retain an existing gray, RGB or CMYK fill.
    case fill(color: PDFInkColor?, opacity: Double)

    static func supported(_ kind: String) -> Bool {
        ["Square", "Circle", "Polygon", "Line", "PolyLine"].contains(kind)
    }
}

public struct PDFEdit: Sendable {
    let page: Int
    let action: PDFPageEdit
    // A comment and translation must replace the same Annots slot atomically.
    public var annotationColor: PDFInkColor?
    public var annotationOpacity: Double?
    public var annotationStroke: PDFAnnotationStroke?
    /// Replacement geometry in page coordinates, used with a stroke edit.
    @_spi(PDFRendering) public var shapePoints: [Point2D]?
    public var interior: PDFInteriorEdit?
    @_spi(PDFRendering) public var markupStyle: PDFMarkupStyle?
    @_spi(PDFRendering) public var noteIcon: PDFTextAnnotationIconType?
    var commentTranslation: Size2D?
    var redraw: PDFSnapshotAnnotation?
    @_spi(PDFRendering) public var textReplacement: PDFPageEdit?
    @_spi(PDFRendering) public var stampTurn: (box: Rect2D, degrees: Int)?
    @_spi(PDFRendering) public var stampReplacement: PDFPageEdit?
    @_spi(PDFRendering) public var signatureInk = false
    @_spi(PDFRendering) public var signatureTint: PDFInkColor?
    @_spi(PDFRendering) public var taperedInk = false
    @_spi(PDFRendering) public var changeTaper: Bool?
    @_spi(PDFRendering) public var noteFont: (size: Int, style: Int)?
    var resettingField = false
    var linkPatch = PDFLinkPatch()
    var metadata = AnnotationMetadata()
    var landing: Point2D?
    var zoom: Double = 0
    public init(page: Int, action: PDFPageEdit) {
        self.page = page
        self.action = action
    }
}

func numberString(_ n: Double) throws -> String {
    guard n.isFinite, abs(n) < 1e7 else { throw PDFUnsupported("edit coordinates") }
    return String(format: "%.6f", Double(n))
}

func pointString(_ p: Point2D) throws -> String {
    try numberString(p.x) + " " + numberString(p.y)
}

func stringToken(_ text: String) throws -> String {
    guard text.utf8.count <= 65536 else { throw PDFUnsupported("annotation text length") }
    return "<FEFF" + text.utf16.map { String(format: "%04X", $0) }.joined() + ">"
}

@_spi(PDFRendering) public func arrowWings(from start: Point2D, to end: Point2D, width: Double) -> [Point2D] {
    let dx = end.x - start.x, dy = end.y - start.y
    let length = hypot(dx, dy)
    guard length > 0, length.isFinite else { return [] }
    let scale = min(length * 0.5, width * 5) / length
    return [-0.45, 0.45].map { side in
        Point2D(x: end.x - scale * (dx + side * dy), y: end.y - scale * (dy - side * dx))
    }
}

func ellipsePath(_ bounds: Rect2D) throws -> String {
    // Four cubic arcs with horizontal and vertical tangents.
    let x = bounds.midX, y = bounds.midY
    let a = bounds.width / 2, b = bounds.height / 2
    let u = a * 0.5522847498307936, v = b * 0.5522847498307936
    func p(_ dx: Double, _ dy: Double) throws -> String {
        try pointString(Point2D(x: x + dx, y: y + dy))
    }
    var body = try "\(p(a, 0)) m \(p(a, v)) \(p(u, b)) \(p(0, b)) c "
    body += try "\(p(-u, b)) \(p(-a, v)) \(p(-a, 0)) c "
    body += try "\(p(-a, -v)) \(p(-u, -b)) \(p(0, -b)) c "
    body += try "\(p(u, -b)) \(p(a, -v)) \(p(a, 0)) c h"
    return body
}

extension PDFLineStyle {
    func appearance(from: Point2D, tip: Point2D, width: Double, filled: Bool) throws -> String {
        let finish = filled ? " B" : " S"
        let radius = 3 * width
        let box = Rect2D(x: tip.x - radius, y: tip.y - radius, width: radius * 2, height: radius * 2)
        switch self {
        case .none: return ""
        case .circle: return try ellipsePath(box) + finish
        case .square:
            let side = try numberString(box.width)
            return try "\(pointString(box.origin)) \(side) \(side) re" + finish
        case .diamond:
            let points = [Point2D(x: box.minX, y: tip.y), Point2D(x: tip.x, y: box.maxY),
                          Point2D(x: box.maxX, y: tip.y), Point2D(x: tip.x, y: box.minY)]
            return try pointString(points[0]) + " m " + points.dropFirst().map(pointString).joined(separator: " l ") + " l h" + finish
        case .openArrow, .closedArrow:
            let wings = arrowWings(from: from, to: tip, width: width)
            guard wings.count == 2 else { throw PDFUnsupported("degenerate line") }
            let path = try "\(pointString(wings[0])) m \(pointString(tip)) l \(pointString(wings[1])) l"
            return path + (self == .closedArrow ? " h" + finish : " S")
        }
    }
}

struct AnnotationWriter {
    let store: PDFObjectStore
    let page: PDFObjectReference
    let map: Affine2D

    func make(_ action: PDFPageEdit, snapshot: PDFSnapshotAnnotation? = nil, crop: Rect2D? = nil,
              toolStyle: PDFEdit? = nil,
              reply: (parent: PDFObjectReference, author: String, popup: PDFObjectReference)? = nil,
              replacing: (ref: PDFObjectReference, fields: PDFDictionary, subtype: String)? = nil,
              popup: PDFObjectReference? = nil, noteIcon: PDFTextAnnotationIconType? = nil, preserveMetadata: Bool = false, metadata: [String: Data] = [:]) throws -> Data {
        var quadPoints: Data?
        var inkList: Data?
        var inkStyle: PDFPenStyle?
        if snapshot?.penStyle != nil {
            guard case .ink = action, snapshot?.drawing == nil else { throw PDFUnsupported("pen subtype") }
        }
        var lineFields: (points: String, ends: String)?
        var stroke = snapshot?.stroke
        var interior = snapshot?.interior
        let signatureInk = toolStyle?.signatureInk == true || snapshot?.isHandwrittenSignature == true
        let pen = toolStyle?.annotationStroke ?? snapshot?.pen
        let hatch = pen?.hatch ?? PDFAnnotationHatch()
        if let pen {
            let subtype: String
            let requested: Double
            switch action {
            case .square(_, let w, _): subtype = "Square"; requested = w
            case .ellipse(_, let w, _): subtype = "Circle"; requested = w
            case .line(_, _, _, let w, _): subtype = "Line"; requested = w
            case .polyline(_, let closed, let w, _): subtype = closed ? "Polygon" : "PolyLine"; requested = w
            default: throw PDFUnsupported("shape stroke")
            }
            guard requested == pen.width else { throw PDFUnsupported("stroke width mismatch") }
            stroke = try pen.validated(for: subtype)
            if pen.hidden && toolStyle?.interior == nil && interior == nil && hatch.pattern == .none {
                throw PDFUnsupported("shape without stroke or fill")
            }
            if case .fill(let ink?, let opacity) = toolStyle?.interior {
                guard (0...1).contains(opacity) else { throw PDFUnsupported("fill opacity") }
                let rgb = try ink.checkedComponents().map { try numberString($0) }.joined(separator: " ")
                interior = (rgb, Double(opacity))
            }
        }
        func hatchTint(_ ink: PDFInkColor) throws -> String {
            guard hatch.filled else { return "" }
            return try ink.checkedComponents().map { try numberString($0) }.joined(separator: " ") + " rg"
        }
        let border = try stroke?.dictionary
        var inset: String?
        var bounds = Rect2D.null
        var arrowBounds: Rect2D?
        func convert(_ p: Point2D) throws -> Point2D {
            let q = p.applying(map)
            guard q.x.isFinite, q.y.isFinite else { throw PDFUnsupported("edit coordinates") }
            bounds = bounds.union(Rect2D(origin: q, size: .zero))
            return q
        }
        var alpha = 1.0
        let color: PDFInkColor
        let kind: String
        var extra = ""
        var body = ""
        var resources = ""
        var styled: StyledText?
        var margin: Double = 1
        switch action {
        case .markup(let style, let quads, let tint):
            guard (1...8192).contains(quads.count) else { throw PDFUnsupported("markup size") }
            kind = style.rawValue
            color = tint
            var points = ""
            var remaining = 65536
            for quad in quads {
                let raw = try quad.points.map { try convert(Point2D($0)) }
                let tokens = try raw.map(pointString)
                points += "\(tokens[0]) \(tokens[1]) \(tokens[3]) \(tokens[2]) "
                // Retain the original QuadPoints order on disk, but paint along the perimeter.
                let paired = PDFMarkupQuad.paired(raw[0], raw[1],
                                                       raw[3], raw[2])
                let p = paired ? raw : [raw[2], raw[3], raw[1], raw[0]]
                let v = paired ? tokens : [tokens[2], tokens[3], tokens[1], tokens[0]]
                switch style {
                case .redact:
                    body += "1 w \(v[0]) m \(v[1]) l \(v[2]) l \(v[3]) l h S\n"
                case .highlight:
                    alpha = 0.32
                    body += "\(v[0]) m \(v[1]) l \(v[2]) l \(v[3]) l h\n"
                case .underline: body += "0.8 w \(v[3]) m \(v[2]) l S\n"
                case .squiggly:
                    margin = 2
                    if let wave = snapshot?.underlineStyle {
                        body += try wave.path(p[0], p[1],
                                              p[3], p[2], remaining: &remaining) + "S\n"
                    } else {
                        body += try "0.8 w " + squiggle(from: p[3], to: p[2], remaining: &remaining) + "S\n"
                    }
                case .strikeOut:
                    func middle(_ a: Point2D, _ b: Point2D) throws -> String {
                        try pointString(Point2D(x: (a.x + b.x) / 2, y: (a.y + b.y) / 2))
                    }
                    body += try "0.8 w \(middle(p[0],p[3])) m \(middle(p[1],p[2])) l S\n"
                }
            }
            if style == .highlight { body += "f\n" }
            extra = "/QuadPoints [\(points)]"
            if preserveMetadata { quadPoints = Data("[\(points)]".utf8) }
        case .ink(let paths, let width, let tint):
            guard (0.01...100).contains(width), (1...2048).contains(paths.count) else { throw PDFUnsupported("ink") }
            color = tint
            kind = "Ink"
            margin = width
            let brush = snapshot?.penStyle ?? PDFPenStyle(tip: toolStyle?.taperedInk == true ? .fountain : .round, width: width)
            try brush.validate(counts: paths.map(\.count))
            guard brush.width == width else { throw PDFUnsupported("pen width mismatch") }
            var budget = 65536
            body = try "\(numberString(width)) w \(brush.cap)\n"
            var lines = "["
            for (i, path) in paths.enumerated() {
                guard path.count >= 2, path.count <= budget else { throw PDFUnsupported("ink path") }
                budget -= path.count
                let points = try path.map(convert)
                lines += "[" + (try points.map(pointString).joined(separator: " ")) + "]"
                body += try brush.stroke(points, index: i)
            }
            lines += "]"
            let style = try border ?? "<< /W \(numberString(width)) >>"
            extra = "/BS " + style + " /InkList " + lines
            if snapshot?.drawing == nil {
                inkStyle = brush
                extra += try " /\(PDFPenStyle.key) \(brush.token())"
                if brush.tip == .fountain { extra += " /SynomancerTapered 1" }
            }
            if let opacity = toolStyle?.annotationOpacity {
                guard (0...1).contains(opacity) else { throw PDFUnsupported("ink opacity") }
                alpha = opacity
                extra += try " /CA " + numberString(opacity)
            }
            if signatureInk { extra += " /SynomancerSignature 1 /SynoSignType 1" }
            if preserveMetadata { inkList = Data(lines.utf8) }
        case .square(let rect, let width, let tint), .ellipse(let rect, let width, let tint):
            guard !rect.isEmpty, !rect.isInfinite, (0.01...100).contains(width) || (width == 0 && stroke != nil)
            else { throw PDFUnsupported("shape") }
            color = tint
            margin = width
            bounds = rect.applying(map)
            if let intensity = pen?.cloudIntensity {
                let pad = min(width * 3 + 2, min(bounds.width, bounds.height) / 3)
                bounds = bounds.insetBy(dx: pad, dy: pad)
                let ellipse: Bool
                if case .ellipse = action { ellipse = true } else { ellipse = false }
                let cloud = try PDFCloudBorder(rect: bounds, ellipse: ellipse, width: width, intensity: intensity)
                let extent = cloud.bounds
                margin = max(pad, bounds.minX - extent.minX, bounds.minY - extent.minY,
                             extent.maxX - bounds.maxX, extent.maxY - bounds.maxY)
                body = try cloud.path()
            } else if snapshot?.stroke != nil {
                guard bounds.width > width, bounds.height > width else { throw PDFUnsupported("annotation border inset") }
                bounds = bounds.insetBy(dx: width / 2, dy: width / 2)
                margin = width / 2
            }
            let outline = body
            body = try "\(numberString(width)) w "
            let style = try border ?? "<< /W \(numberString(width)) >>"
            let distances = try "[\(String(repeating: numberString(margin) + " ", count: 4))]"
            inset = distances
            extra = "/BS \(style) /RD \(distances)"
            if let interior {
                extra += try " /IC [\(interior.rgb)] /ca \(numberString(interior.alpha))"
                body += "\(interior.rgb) rg "
            }
            if case .ellipse = action { kind = "Circle" } else { kind = "Square" }
            let shape: String
            if let pen, pen.cloudIntensity != nil {
                extra += try " /BE " + pen.effect
                shape = outline
            } else if kind == "Circle" {
                shape = try ellipsePath(bounds)
            } else if let radius = snapshot?.cornerRadius, radius > 0 {
                extra += try " /SynomancerCornerRadius " + numberString(radius)
                let contour = PathBuffer2D()
                contour.rectangle(bounds, radius: radius)
                shape = try PDFSnapshotDrawing.encode(contour.elements)
            } else {
                shape = try "\(pointString(bounds.origin)) \(numberString(bounds.width)) \(numberString(bounds.height)) re"
            }
            body += try hatch.appearance(shape, in: bounds, fill: interior != nil,
                                         stroke: width > 0 && pen?.hidden != true, tint: hatchTint(tint))
        case .line(let start, let end, let arrow, let width, let tint):
            guard start != end, (0.01...100).contains(width) else { throw PDFUnsupported("line") }
            kind = "Line"
            color = tint
            margin = width
            let first = try convert(start), last = try convert(end)
            let a = try pointString(first), b = try pointString(last)
            let weight = try numberString(width)
            let ends = snapshot?.lineEnds ?? pen.map { ($0.start, $0.end) } ?? (.none, arrow ? .openArrow : .none)
            let fields = (points: "[\(a) \(b)]", ends: "[\(ends.0.token) \(ends.1.token)]")
            lineFields = fields
            let style = border ?? "<< /W \(weight) >>"
            extra = "/L \(fields.points) /BS \(style) /LE \(fields.ends)"
            body = "\(weight) w 1 J 1 j \(a) m \(b) l S"
            if let interior {
                extra += try " /IC [\(interior.rgb)] /ca \(numberString(interior.alpha))"
                body += " \(interior.rgb) rg"
            } else if snapshot?.emptyLineInterior == true {
                extra += " /IC []"
            }
            let strokeRGB = try tint.checkedComponents().map(numberString).joined(separator: " ")
            let lineOpacity = snapshot?.opacity ?? toolStyle?.annotationOpacity ?? alpha
            if let interior, interior.rgb == strokeRGB,
               abs(interior.alpha - lineOpacity) < 1e-6,
               let arrow = PDFStraightArrow(from: first, to: last, width: width, ends: ends),
               let outline = try? arrow.outline(dashes: stroke?.dash ?? pen?.dash ?? []), !outline.isEmpty {
                body = try PDFSnapshotDrawing.encode(outline) + "f"
                arrowBounds = arrow.bounds
                bounds = bounds.union(arrow.bounds)
                break
            }
            for (style, a, b) in [(ends.0, end, start), (ends.1, start, end)] {
                switch style {
                case .none: break
                case .openArrow, .closedArrow:
                    for wing in arrowWings(from: a, to: b, width: width) { _ = try convert(wing) }
                default: margin = max(margin, width * 3.5)
                }
            }
            if ends.0 != .none || ends.1 != .none {
                body += " [] 0 d\n"
                body += try ends.0.appearance(from: last, tip: first, width: width, filled: interior != nil) + "\n"
                body += try ends.1.appearance(from: first, tip: last, width: width, filled: interior != nil)
            }
        case .polyline(let vertices, let closed, let width, let tint):
            let minimum = closed ? 3 : 2
            guard (minimum...8192).contains(vertices.count), (0.01...100).contains(width) else {
                throw PDFUnsupported("vertices")
            }
            kind = closed ? "Polygon" : "PolyLine"
            color = tint
            margin = width
            let locations = try vertices.map(convert)
            let points = try locations.map(pointString)
            guard Set(points).count >= minimum else { throw PDFUnsupported("degenerate shape") }
            let weight = try numberString(width)
            let style = border ?? "<< /W \(weight) >>"
            extra = "/Vertices [\(points.joined(separator: " "))] /BS \(style)"
            body = "\(weight) w 1 J 1 j "
            if let interior {
                extra += try " /IC [\(interior.rgb)] /ca \(numberString(interior.alpha))"
                body += "\(interior.rgb) rg "
            }
            var shape = ""
            if let pen, let intensity = pen.cloudIntensity {
                let cloud = try PDFCloudBorder(vertices: locations, width: width, intensity: intensity)
                extra += try " /BE " + pen.effect + " /SynomancerFreeformCloud true"
                bounds = cloud.bounds
                margin = 0
                shape += try cloud.path()
            } else {
                shape += "\(points[0]) m "
                for point in points.dropFirst() { shape += point + " l " }
                if closed { shape += "h " }
            }
            body += try hatch.appearance(shape, in: bounds, fill: closed && interior != nil, stroke: pen?.hidden != true, tint: hatchTint(tint))
            if !closed, let pen, pen.start != .none || pen.end != .none {
                extra += " /LE [\(pen.start.token) \(pen.end.token)]"
                body += " [] 0 d\n"
                body += try pen.start.appearance(from: locations[1], tip: locations[0], width: width, filled: interior != nil) + "\n"
                body += try pen.end.appearance(from: locations[locations.count - 2], tip: locations[locations.count - 1],
                                               width: width, filled: interior != nil)
                margin = max(margin, width * 4)
            }
        case .vectorStamp(let box, let stamp):
            kind = "Stamp"
            color = stamp.color
            margin = 0
            bounds = box.applying(map)
            let angle = (stamp.rotation + Int((atan2(map.b, map.a) * 2 / .pi).rounded()) * 90 + 360) % 360
            if let snapshot, snapshot.importedStamp != nil {
                // This is original stamp artwork, not a replaceable appearance
                // override. Preserve the ability to rotate or tint after reopen.
                if let token = snapshot.stampToken { extra = "/Name \(token)" }
                if snapshot.isHandwrittenSignature { extra += " /SynoSignType 1" }
                extra += " /SynomancerDesignRotation \(stamp.rotation)"
                break
            }
            body = try stamp.paint(in: bounds, angle: angle, signatureFont: snapshot?.signatureFont)
            if let token = snapshot?.stampToken {
                extra = "/Name \(token) /SynomancerNamedStamp true"
            } else {
                extra = "/Name /\(stamp.name)"
            }
            if stamp.name == "Signature" || snapshot?.isHandwrittenSignature == true { extra += " /SynoSignType 1" }
            if snapshot?.authoredStamp == true {
                extra += " /SynomancerDesignRotation \(stamp.rotation)"
                if snapshot?.stampToken == nil {
                    extra += try " /SynomancerStampSource /Vector /SynomancerStampLabel \(stringToken(stamp.label))"
                    if let detail = stamp.detail { extra += try " /SynomancerStampDetail \(stringToken(detail))" }
                    if let font = snapshot?.signatureFont { extra += try " /SynomancerSignatureFont \(stringToken(font))" }
                }
            }
            if snapshot == nil {
                extra += " /SynomancerDesignRotation \(stamp.rotation)"
                let text = stamp.detail.map { stamp.label + "\n" + $0 } ?? stamp.label
                extra += try " /Contents \(stringToken(text))"
                if stamp.name == "Custom" || stamp.name == "Signature" {
                    extra += " /SynomancerStampAngle \(angle)"
                }
            }
        case .imageStamp(let box, let image, let signature, let rotation):
            kind = "Stamp"
            color = .init(red: 0, green: 0, blue: 0)
            margin = 0
            bounds = box.applying(map)
            let flip = Affine2D(a: 1, b: 0, c: 0, d: -1, tx: 0, ty: box.minY + box.maxY)
            let transform = snapshot == nil ? flip.concatenating(map) : map
            body = try image.paint(in: box, signature: signature, rotation: rotation, transform: transform)
            resources = try "/XObject << /StampImage \(image.write(to: store)) >>"
            extra = signature ? "/Name /Signature /SynoSignType 1" : "/Name /Custom"
            extra += " /SynomancerDesignRotation \(rotation)"
            if snapshot?.authoredStamp == true { extra += " /SynomancerStampSource /Image" }
        case .styledText(let box, let text, let style):
            let frame = try style.autoFit ? style.fitting(text, anchor: box, page: require(crop), topDown: snapshot == nil) : box
            let existing: Rect2D? = if let snapshot, case .imported? = snapshot.appearance {
                Rect2D(snapshot.bounds)
            } else { nil }
            let appearance = try StyledText(text, frame: frame, style: style, map: map, existing: existing,
                                            opacity: snapshot?.opacity ?? 1, defaultAppearance: snapshot?.defaultAppearance,
                                            defaultStyle: snapshot?.defaultStyle ?? .automatic)
            styled = appearance
            bounds = appearance.bounds
            margin = 0
            color = style.ink.color
            kind = "FreeText"
            body = appearance.body
            extra = try appearance.attributes + " /Contents \(stringToken(text))"
        case .freeText(let box, let text, let size, let tint):
            guard !text.isEmpty else { throw PDFUnsupported("empty free text") }
            let textMap = snapshot == nil ? map : Affine2D(a: 1, b: 0, c: 0, d: -1, tx: 0, ty: box.minY + box.maxY)
            let appearance = try TextAppearance(text: text, box: box, pageToUser: textMap, requested: size,
                                                shrink: snapshot != nil, multiline: snapshot != nil)
            kind = "FreeText"
            color = tint
            margin = 0
            bounds = box.applying(map)
            body = appearance.paths
            let style = try [textMap.a, textMap.b, textMap.c, textMap.d, size].map(numberString).joined(separator: " ")
            extra = "/SynomancerText [\(style)] "
            extra += try "/Contents \(stringToken(text)) /DA (/Helv \(numberString(size)) Tf 0 g) /Border [0 0 0]"
        case .note(let p, let text, let tint):
            kind = "Text"
            color = tint
            let center = try convert(p)
            bounds = snapshot.map { Rect2D($0.bounds) } ?? Rect2D(x: center.x - 8, y: center.y - 8, width: 16, height: 16)
            let icon = snapshot?.noteIcon ?? noteIcon ?? .note
            extra = try "/Name \(icon.token) /Contents \(stringToken(text))"
            if let style = snapshot?.noteStyle {
                extra += " /SynomancerNoteSize \(Int(style.size)) /SynomancerNoteStyle \(style.weight.rawValue)"
            } else if let font = toolStyle?.noteFont, (6...48).contains(font.size), (0...3).contains(font.style) {
                extra += " /SynomancerNoteSize \(font.size) /SynomancerNoteStyle \(font.style)"
            }
            body = try icon.appearance(in: bounds)
        default: throw PDFUnsupported("not an annotation")
        }
        guard [color.r, color.g, color.b].allSatisfy({ (0...1).contains($0) }) else {
            throw PDFUnsupported("edit color")
        }
        let rgb = try [color.r, color.g, color.b].map { try numberString(Double($0)) }.joined(separator: " ")
        bounds = bounds.insetBy(dx: -margin, dy: -margin)
        if let stroke, !stroke.dash.isEmpty { body = try stroke.pattern + " 0 d\n" + body }
        if let drawing = snapshot?.drawing {
            if !drawing.ink { extra = drawing.attributes }
            body = drawing.body
        }
        if let wave = snapshot?.underlineStyle {
            guard kind == "Squiggly" else { throw PDFUnsupported("wave subtype") }
            extra += try " /\(PDFUnderlineStyle.key) \(wave.token())"
        }
        if let border = snapshot?.stampBorder { extra += try " /BS " + border.dictionary }
        let shapeAttributes = extra
        var identifier = "(\(UUID().uuidString))"
        if let snapshot {
            guard (0...1).contains(snapshot.opacity), !snapshot.bounds.isEmpty, !snapshot.bounds.isInfinite else {
                throw PDFUnsupported("snapshot style")
            }
            alpha = Double(snapshot.opacity)
            identifier = try stringToken(snapshot.storedName)
            if !preserveMetadata {
                if styled == nil, case .explicit(let css?) = snapshot.defaultStyle {
                    extra += try " /DS " + stringToken(css)
                }
                for (key, value) in snapshot.legacyKeys.sorted(by: { $0.key < $1.key }) {
                    if key == "ReaddleStampText" { extra += try " /ReaddleStampText " + stringToken(value) }
                    else if ["ReaddleSignType", "SignType"].contains(key), value == "1" { extra += " /" + key + " 1" }
                }
            }
            if !snapshot.omitAuthor { extra += try " /T \(stringToken(snapshot.author))" }
            extra += try " /CA \(numberString(snapshot.opacity))"
            if let modified = snapshot.modified {
                extra += " /M (\(snapshotDate(modified)))"
            }
            if kind != "Text", kind != "FreeText", !snapshot.contents.isEmpty {
                extra += try " /Contents \(stringToken(snapshot.contents))"
            }
            if styled == nil {
                let frame = Rect2D(snapshot.bounds)
                bounds = arrowBounds.map { frame.union($0) } ?? frame
            }
        }
        let box = try "[\(pointString(bounds.origin)) \(pointString(Point2D(x:bounds.maxX,y:bounds.maxY)))]"
        if pen != nil, let opacity = toolStyle?.annotationOpacity {
            guard (0...1).contains(opacity) else { throw PDFUnsupported("shape opacity") }
            alpha = opacity
            extra += try " /CA " + numberString(opacity)
        }
        if let pen, pen.hidden { extra += try " /SynomancerStrokeWidth " + numberString(pen.width) }
        extra += hatch.attributes
        let states = try styled?.states ?? snapshot?.drawing?.resources ?? hatch.state(alpha: alpha)
        let appearance: PDFObjectReference
        var normalStates: Data?
        var overrideFields = [String: Data]()
        if let imported = snapshot?.importedStamp {
            let transferred = try imported.write(to: store, preserveStates: true)
            appearance = transferred.ref
            normalStates = transferred.states
            if let state = transferred.state { extra += " /AS " + String(decoding: state, as: UTF8.self) }
        } else if let custom = snapshot?.appearance, custom.overridesDefault {
            switch custom {
            case .image(let image):
                let imageBody = try image.paint(in: bounds, signature: false, rotation: 0, transform: .identity)
                let images = try "/XObject << /StampImage \(image.write(to: store)) >>"
                appearance = try form(box: box, rgb: rgb, body: imageBody, alpha: alpha, resources: images, states: "")
            case .vector(let vector):
                let canvas = try "[0 0 \(numberString(vector.size.width)) \(numberString(vector.size.height))]"
                appearance = try form(box: canvas, rgb: rgb, body: vector.body, alpha: alpha, resources: "", states: "")
            case .imported(let source):
                appearance = try source.write(to: store).ref
            case .automatic: throw PDFUnsupported("automatic appearance override")
            }
            overrideFields["SynomancerAppearance"] = Data("1".utf8)
            // The native stamp image is itself stored in a Form. Keep it independently
            // so removing an override restores the original image and alpha mask.
            if case .imageStamp = action {
                let base = try form(box: box, rgb: rgb, body: body, alpha: alpha, resources: resources, states: states)
                overrideFields["SynomancerBaseAppearance"] = Data("<< /N \(base.token) >>".utf8)
            }
            for (key, value) in overrideFields.sorted(by: { $0.key < $1.key }) {
                extra += " /\(key) " + String(decoding: value, as: UTF8.self)
            }
        } else {
            appearance = try form(box: box, rgb: rgb, body: body, alpha: alpha, fillAlpha: interior?.alpha,
                                  resources: resources, states: states)
        }
        if let reply {
            extra += try " /IRT \(reply.parent.token) /RT /R /T \(stringToken(reply.author)) /Popup \(reply.popup.token)"
        }
        if let popup { extra += " /Popup \(popup.token)" }
        if snapshot?.openNote == true { extra += " /Open true" }
        if snapshot == nil { extra += " /SynomancerFileMark true" }
        let annotation = try replacing?.ref ?? store.allocate()
        if preserveMetadata {
            guard let replacing, let snapshot,
                  replacing.subtype == kind || (quadPoints != nil && PDFMarkupStyle(rawValue: replacing.subtype) != nil),
                  quadPoints != nil || inkList != nil || lineFields != nil || snapshot.authoredStamp
                    || kind == "Square" || kind == "Circle" || kind == "Text" || styled != nil || snapshot.pen != nil else {
                throw PDFUnsupported("annotation redraw type")
            }
            // Keep the cloned discussion references, identifier, author and unknown extension keys.
            var patch = [
                "Rect": Data(box.utf8), "C": Data("[\(rgb)]".utf8),
                "CA": try Data(numberString(snapshot.opacity).utf8),
                "Contents": try Data(stringToken(snapshot.contents).utf8),
                "AP": Data("<< /N \(appearance.token) >>".utf8), "P": Data(page.token.utf8)
            ]
            if snapshot.contents.isEmpty, replacing.fields["Contents"] == nil { patch.removeValue(forKey: "Contents") }
            for (key, value) in metadata { patch[key] = value }
            if kind == "Text" { patch["Name"] = Data(snapshot.noteIcon.token.utf8) }
            if let quadPoints {
                if let wave = snapshot.underlineStyle { patch[PDFUnderlineStyle.key] = try Data(wave.token().utf8) }
                patch["QuadPoints"] = quadPoints
                patch["Subtype"] = Data("/\(kind)".utf8)
            }
            if let inkList {
                patch["InkList"] = inkList
                if signatureInk { patch["SynoSignType"] = Data("1".utf8) }
            }
            if let lineFields {
                patch["L"] = Data(lineFields.points.utf8)
                patch["LE"] = Data(lineFields.ends.utf8)
            }
            var kept = replacing.fields
            for key in ["SynomancerAppearance", "SynomancerBaseAppearance"] {
                kept.removeValue(forKey: key)
                patch[key] = overrideFields[key]
            }
            if let inkStyle {
                kept.removeValue(forKey: "SynomancerTapered")
                if inkStyle.tip == .fountain { patch["SynomancerTapered"] = Data("1".utf8) }
                patch[PDFPenStyle.key] = try Data(inkStyle.token().utf8)
            }
            if quadPoints != nil { kept.removeValue(forKey: PDFUnderlineStyle.key) }
            if snapshot.authoredStamp {
                for key in ["Name", "SynomancerNamedStamp", "SynomancerDesignRotation", "SynomancerStampSource",
                            "SynomancerStampLabel", "SynomancerStampDetail", "SynomancerSignatureFont",
                            "SynoSignType", "SignType", "ReaddleSignType", "SynomancerStampAngle"] {
                    kept.removeValue(forKey: key)
                    patch.removeValue(forKey: key)
                }
                for key in ["ReaddleSignType", "SignType"] where snapshot.legacyKeys[key] == "1" {
                    patch[key] = Data("1".utf8)
                }
                var updated = try PDFObjectStore.encode(kept, replacing: patch)
                updated.removeLast(2)
                updated.append(Data(" \(shapeAttributes) >>".utf8))
                try store.replace(annotation, with: updated)
                return Data(annotation.token.utf8)
            }
            if inkList != nil && !signatureInk {
                for key in ["SynomancerSignature", "SynoSignType", "SignType"] { kept.removeValue(forKey: key) }
            }
            if snapshot.keepStrokeColor { patch.removeValue(forKey: "C") }
            if snapshot.replaceInterior {
                if let interior {
                    patch["IC"] = Data("[\(interior.rgb)]".utf8)
                } else {
                    kept.removeValue(forKey: "IC")
                    kept.removeValue(forKey: "ca")
                }
            }
            if let interior { patch["ca"] = Data(try numberString(interior.alpha).utf8) }
            if snapshot.replaceBorder, let border {
                kept.removeValue(forKey: "Border")
                patch["BS"] = Data(border.utf8)
                if let inset { patch["RD"] = Data(inset.utf8) }
            }
            if let styled {
                for key in ["DA", "DS", "Q", "Rotate", "CL", "IT", "LE", "RD", "BS", "Border",
                            "SynomancerTextStyle", "SynomancerFont", "SynomancerBorderColor"] {
                    kept.removeValue(forKey: key)
                }
                // StyledText owns the complete set of style fields on redraw.
                patch.removeValue(forKey: "DS")
                patch["C"] = Data("[\(styled.background)]".utf8)
            }
            if let pen = snapshot.pen {
                for key in ["Vertices", "LE", "BS", "Border", "RD", "IC", "ca", "BE", "SynomancerFreeformCloud",
                            "SynomancerStrokeWidth", "SynomancerCornerRadius", "SynomancerHatch",
                            "SynomancerHatchRotation", "ReaddleHatchingType"] {
                    kept.removeValue(forKey: key)
                    patch.removeValue(forKey: key)
                }
                var updated = try PDFObjectStore.encode(kept, replacing: patch)
                updated.removeLast(2)
                updated.append(Data(" \(shapeAttributes)".utf8))
                if pen.hidden { updated.append(Data(try " /SynomancerStrokeWidth \(numberString(pen.width))".utf8)) }
                updated.append(Data(" \(pen.hatch.attributes) >>".utf8))
                try store.replace(annotation, with: updated)
                return Data(annotation.token.utf8)
            }
            var updated = try PDFObjectStore.encode(kept, replacing: patch)
            if let styled {
                updated.removeLast(2)
                updated.append(Data(" \(styled.attributes) >>".utf8))
            }
            try store.replace(annotation, with: updated)
            return Data(annotation.token.utf8)
        }
        let normal = normalStates.map { String(decoding: $0, as: UTF8.self) } ?? appearance.token
        let description = """
            << /Type /Annot /Subtype /\(kind) /P \(page.token)
            /Rect \(box) /C [\(styled?.background ?? (snapshot?.drawing?.stroked == false ? "" : rgb))] \(extra) /AP << /N \(normal) >>
            """
        var encoded = Data(description.utf8)
        encoded.append(Data(" /NM ".utf8))
        if snapshot == nil, let original = replacing?.fields["NM"] { encoded.append(original.raw) }
        else { encoded.append(Data(identifier.utf8)) }
        if let replacing {
            let placement = snapshot == nil && (styled != nil || kind == "Stamp" || (kind == "Ink" && signatureInk))
            guard (placement || (replacing.subtype == kind && snapshot != nil)), reply == nil else {
                throw PDFUnsupported("annotation redraw type")
            }
            let keys = ["F", "Popup", "IRT", "RT", "CreationDate", "OC", "Subj"] + (placement ? ["T", "M"] : [])
            for key in keys {
                guard let value = replacing.fields[key] else { continue }
                encoded.append(Data(" /\(key) ".utf8))
                encoded.append(value.raw)
            }
        } else {
            encoded.append(Data(" /F \(snapshot?.annotationFlags ?? 4)".utf8))
        }
        encoded.append(Data(" >>".utf8))
        try store.replace(annotation, with: encoded)
        return Data(annotation.token.utf8)
    }

    private func form(box: String, rgb: String, body: String, alpha: Double, fillAlpha: Double? = nil,
                      resources: String, states: String, placement: String = "") throws
        -> PDFObjectReference {
        let paint = "q /GS gs \(rgb) rg \(rgb) RG\n\(body)\nQ\n"
        let appearance = try store.allocate()
        let stream = """
            << /Type /XObject /Subtype /Form /BBox \(box)\(placement)
            /Resources << \(resources) /ExtGState << /GS << /ca \(fillAlpha ?? alpha) /CA \(alpha) >> \(states) >> >>
            /Length \(paint.utf8.count) >>
            stream
            \(paint)endstream
            """
        try store.replace(appearance, with: Data(stream.utf8))
        return appearance
    }

    func updatedText(_ entry: ResourceDict, text: String) throws -> Data {
        if !has(entry, "SynomancerTextStyle") {
            let ref = try GeneratedAppearance(entry, replacement: text).write(to: store)
            return Data("<< /N \(ref.token) >>".utf8)
        }
        let styled = try StyledText(entry, text: text)
        let rect = styled.bounds
        let box = try "[\(pointString(rect.origin)) \(pointString(Point2D(x: rect.maxX, y: rect.maxY)))]"
        let ref = try form(box: box, rgb: "0 0 0", body: styled.body, alpha: 1, resources: "", states: styled.states)
        return Data("<< /N \(ref.token) >>".utf8)
    }

    // Use the original signature as an alpha mask, including any nested
    // vector artwork or transparent image. Reuse that mask on later edits.
    func tintedSignature(_ entry: ResourceDict, fields: PDFDictionary, color: PDFInkColor, degrees: Int) throws -> Data {
        let selected = try store.normalForm(in: fields)
        guard isSignatureAnnotation(entry), let ap = dict(entry, "AP") else { throw PDFUnsupported("signature appearance") }
        // The native dictionary still points at the original state until the
        // incremental update is written. Resolve geometry from the new Form.
        let normal: ResourceStream?
        if let key = selected.state?.name {
            normal = dict(ap, "N").flatMap { stream($0, key) }
        } else {
            normal = stream(ap, "N")
        }
        guard let normal, let form = resourceDictionary(normal),
              name(form, "Subtype") == "Form" else { throw PDFUnsupported("signature appearance") }
        let ref = selected.ref
        let values = try numbers(list(form, "BBox"), 4)
        let transform = has(form, "Matrix") ? try matrix(numbers(list(form, "Matrix"), 6)) : .identity
        let resources = try store.object(ref).dictionary?["Resources"]?.dictionary
        let state = resources?["ExtGState"]?.dictionary?["SynoTint"]?.dictionary
        let previous = state?["SMask"]?.dictionary?["G"]?.reference
        // A new mask draws the original Form, including its Matrix. An existing
        // mask already works in local coordinates, so retain its wrapper Matrix.
        let outer = previous == nil ? Affine2D.identity : transform
        let rotated = try store.stampMatrix([outer.a, outer.b, outer.c, outer.d, outer.tx, outer.ty], degrees: degrees)
        let placement = rotated == [1, 0, 0, 1, 0, 0] ? "" :
            try " /Matrix " + store.stampArray(rotated)
        let bounds = Rect2D(x: values[0], y: values[1], width: values[2] - values[0],
                            height: values[3] - values[1]).applying(previous == nil ? transform : .identity)
        guard !bounds.isEmpty else { throw PDFUnsupported("signature bounds") }
        let box = try "[\(pointString(bounds.origin)) \(pointString(Point2D(x: bounds.maxX, y: bounds.maxY)))]"
        let mask: PDFObjectReference
        if let previous {
            mask = previous
        } else {
            mask = try store.allocate()
            let paint = "/Art Do\n"
            let group = """
                << /Type /XObject /Subtype /Form /BBox \(box)
                /Group << /S /Transparency /I true /CS /DeviceRGB >>
                /Resources << /XObject << /Art \(ref.token) >> >> /Length \(paint.utf8.count) >>
                stream
                \(paint)endstream
                """
            try store.replace(mask, with: Data(group.utf8))
        }
        let rgb = try color.checkedComponents().map { try numberString($0) }.joined(separator: " ")
        let body = try "/SynoTint gs \(pointString(bounds.origin)) \(numberString(bounds.width)) \(numberString(bounds.height)) re f"
        let result = try self.form(box: box, rgb: rgb, body: body, alpha: 1, resources: "",
            states: "/SynoTint << /SMask << /S /Alpha /G \(mask.token) >> >>", placement: placement)
        return try store.replacingStampForm(fields, with: result)
    }

    func updatedStamp(_ entry: ResourceDict, text: String) throws -> Data {
        guard let design = name(entry, "Name"), design == "Custom" || design == "Signature" else {
            throw PDFUnsupported("stamp design")
        }
        let angle = try integer(entry, "SynomancerStampAngle")
        let c = try numbers(list(entry, "C"), 3)
        let rect = try numbers(list(entry, "Rect"), 4)
        let bounds = Rect2D(x: rect[0], y: rect[1], width: rect[2] - rect[0], height: rect[3] - rect[1])
        let stamp = try PDFVectorStamp(name: design, label: text, rotation: angle,
                                       color: .init(red: c[0], green: c[1], blue: c[2]))
        let body = try stamp.paint(in: bounds, angle: angle)
        let box = try "[" + rect.map { try numberString($0) }.joined(separator: " ") + "]"
        let rgb = try c.map { try numberString($0) }.joined(separator: " ")
        let ref = try form(box: box, rgb: rgb, body: body, alpha: 1, resources: "", states: "")
        return Data("<< /N \(ref.token) >>".utf8)
    }
}

/// Index pages by indirect reference, including generation. Valid only for
/// incremental descendants of a byte-verified source in the same session.
@_spi(PDFRendering) public struct PDFPageOrigins: Sendable {
    private let numbers: [PDFObjectReference: Int]
    public var count: Int { numbers.count }

    public init(_ data: Data) throws {
        let pages = try PDFObjectStore(data).pages
        var result = [PDFObjectReference: Int]()
        for (i, page) in pages.enumerated() {
            guard result.updateValue(i + 1, forKey: page) == nil else { throw PDFUnsupported("shared page") }
        }
        numbers = result
    }

    public func order(in data: Data) throws -> [Int?] {
        try PDFObjectStore(data).pages.map { numbers[$0] }
    }
}

public enum PDFPageOperation: Sendable {
    case moveEarlier, moveLater, duplicate, insertBlank, delete
}

public enum PDFPageBatchOperation: Sendable {
    /// First physical page of the moved block in the resulting document, one-based.
    case move(to: Int)
    case rotateClockwise, rotateCounterclockwise, delete
}

/// Each apply is an all-or-nothing revision. Saving preserves the original
/// objects and appends a revision, so this must never be used for redaction.
public actor PDFEditingDocument {
    public static func repairingFontLengths(_ data: Data) throws -> (data: Data, pageCount: Int)? {
        guard data.range(of: Data("/Length1".utf8)) != nil
                || data.range(of: Data("/CIDFontType0C".utf8)) != nil else { return nil }
        let store = try PDFObjectStore(data)
        guard let repaired = try store.repairingFontLengths() else { return nil }
        return (repaired, store.pages.count)
    }

    nonisolated let calculation: PDFFormCalculation?
    public nonisolated let formInputs: Set<String>?
    private var source: Data
    private var history = [Int]()
    private var redoStack = [Data]()
    public private(set) var revision = UUID()

    public init(data: Data) throws {
        let snapshot = try PDFReadingSnapshot(data: data)
        let inspection = try snapshot.editAccess()
        calculation = inspection.calculation
        if let plan = inspection.calculation {
            do { formInputs = try PDFFormSnapshot(require(snapshot.documentRef), calculation: plan).writable }
            catch is CancellationError { throw CancellationError() }
            catch { throw PDFReadOnly() }
        } else {
            guard inspection.allowsEditing else { throw PDFReadOnly() }
            formInputs = nil
        }
        source = data.startIndex == 0 ? data : Data(data)
    }

    static func editableReference(_ data: Data) throws -> PDFDocumentRef {
        let snapshot = try PDFReadingSnapshot(data: data)
        guard try snapshot.editAccess().allowsEditing, let document = snapshot.documentRef else { throw PDFReadOnly() }
        return document
    }

    static func open(_ data: Data) throws -> PDFDocumentRef {
        try PDFDocumentRef(data: data)
    }

    // The reader's paragraph writer has already verified the changed page text.
    // History stores byte offsets, so only accept an incremental update.
    @_spi(PDFRendering) public func editParagraph(expected: UUID,
        transform: @Sendable (Data) throws -> Data) throws {
        guard revision == expected, formInputs == nil else { throw PDFReadOnly() }
        let result = try transform(source)
        guard result.count > source.count, result.prefix(source.count) == source,
              try PDFObjectStore(result).pages == PDFObjectStore(source).pages,
              try PDFDocumentRef(data: result).numberOfPages == PDFDocumentRef(data: source).numberOfPages
        else { throw PDFUnsupported("invalid paragraph update") }
        try publish(result)
    }

    public var data: Data { source }
    public var canUndo: Bool { !history.isEmpty }
    public var canRedo: Bool { !redoStack.isEmpty }

    public func undo() {
        guard let length = history.popLast() else { return }
        redoStack.append(Data(source.dropFirst(length)))
        source.removeLast(source.count - length)
        revision = UUID()
    }
    public func redo() {
        guard let tail = redoStack.popLast() else { return }
        history.append(source.count)
        source.append(tail)
        revision = UUID()
    }

    @_spi(PDFRendering) public func previewAnnotation(_ edit: PDFEdit, expected: UUID) throws -> Data {
        try Task.checkCancellation()
        guard revision == expected, formInputs == nil, case .comment = edit.action else {
            throw PDFUnsupported("invalid annotation preview")
        }
        return try Self.applying([edit], to: source, calculation: calculation)
    }

    public func apply(_ commands: [PDFEdit], expected: UUID) throws {
        guard expected == revision else { throw PDFUnsupported("stale edit") }
        guard (1...4096).contains(commands.count) else { throw PDFUnsupported("transaction size") }
        try publish(Self.applying(commands, to: source, calculation: calculation))
    }

    /// Synchronous journal replay must not suspend inside a library transaction.
    /// Page numbers are one-based and a batch publishes a single incremental update.
    public static func rotating(_ data: Data, pages: [Int], quarterTurns: Int) throws -> Data {
        let document = try editableReference(data)
        guard !pages.isEmpty, pages.count <= document.numberOfPages,
              Set(pages).count == pages.count, quarterTurns == 1 || quarterTurns == -1 else { throw PDFReadOnly() }
        let edits = pages.map { PDFEdit(page: $0, action: .rotate(quarterTurns: quarterTurns)) }
        return try applying(edits, to: data.startIndex == 0 ? data : Data(data), calculation: nil)
    }

    static func applying(_ commands: [PDFEdit], to source: Data,
                         calculation: PDFFormCalculation?, linkLanding: Point2D? = nil,
                         reportRemovedSlots: ((Int, IndexSet) -> Void)? = nil) throws -> Data {
        let store = try PDFObjectStore(source)
        let doc = try PDFDocumentRef(store: store)
        guard doc.numberOfPages == store.pages.count else { throw PDFUnsupported("page tree mismatch") }
        let transaction = try calculation.map { plan in
            try PDFFormSnapshot(PDFDocumentRef(store: store), calculation: plan).expanded(commands)
        }
        let commands = transaction?.commands ?? commands
        var checks = [Int: (Int, Int)]()
        var editedFields = Set<PDFObjectReference>()
        var widgetFonts = WidgetFonts()
        var removedWidgets = Set<PDFObjectReference>()
        var prunedFields = Set<PDFObjectReference>()
        for (number, edits) in Dictionary(grouping: commands, by: \.page) {
            try Task.checkCancellation()
            guard (1...doc.numberOfPages).contains(number), let page = doc.page(at: number) else {
                throw PDFUnsupported("edit page")
            }
            let ref = store.pages[number - 1]
            let fields = try require(store.object(ref).dictionary)
            let old: [PDFValue]
            if let annots = fields["Annots"] { old = try require(store.resolve(annots).array) } else { old = [] }
            guard old.count <= 4096 else { throw PDFUnsupported("annotation count") }
            let native = list(.stored(page.dictionary), "Annots")
            guard (native.map(resourceCount) ?? 0) == old.count else {
                throw PDFUnsupported("annotation mismatch")
            }
            let geometry = try PageGeometry(page)
            let writer = AnnotationWriter(store: store, page: ref, map: geometry.pageTransform.inverted())
            var changed = Set<Int>()
            var entries = [Data?]()
            var annotationBudget = 32 << 20
            for value in old {
                let raw = value.raw
                annotationBudget -= raw.count
                guard annotationBudget >= 0 else { throw PDFUnsupported("annotation byte limit") }
                entries.append(raw)
            }
            var popupChanges = [Int: PopupChange]()
            var changing = Set<Int>(), deleting = Set<Int>(), replying = Set<Int>()
            for edit in edits {
                switch edit.action {
                case .move(let i, _), .comment(let i, _), .reshapeLink(let i, _, _):
                    if edit.metadata.mode != .widget { changing.insert(i) }
                    if let popup = edit.metadata.popup { popupChanges[i] = popup }
                case .remove(let i): deleting.insert(i)
                case .reply(let i, _, _), .review(let i, _, _): replying.insert(i)
                default: break
                }
            }
            let relations = try AnnotationRelations(store: store, entries: old, changing: changing,
                                                    deleting: deleting, replying: replying, detachReplies: true, popups: popupChanges)
            for (i, ref) in relations.refs { entries[i] = ref.value.raw }
            for i in relations.discarded { entries[i] = nil }
            var rotation = Int(page.rotationAngle)
            var patch = [String: Data]()
            for edit in edits {
                try Task.checkCancellation()
                switch edit.action {
                case .rotate(let turns):
                    rotation = ((rotation % 360 + (turns % 4) * 90) % 360 + 360) % 360
                    patch["Rotate"] = Data(String(rotation).utf8)
                case .setText(let i, _), .setChecked(let i, _), .setChoice(let i, _):
                    guard old.indices.contains(i), changed.insert(i).inserted else {
                        throw PDFUnsupported("widget index")
                    }
                    var entry: ResourceDict?
                    guard let native, resourceDictionary(native, i, &entry), let entry else {
                        throw PDFUnsupported("widget dictionary")
                    }
                    let widget = try store.dictionary(old[i])
                    if let owner = widget["Parent"]?.reference ?? old[i].reference,
                       !editedFields.insert(owner).inserted {
                        throw PDFUnsupported("multiple edits to one field")
                    }
                    let defaults = dict(.stored(doc.catalog), "AcroForm")
                    let updated: Data
                    switch edit.action {
                    case .setText(_, let value):
                        let title = try WidgetInfo(entry).field.name
                        let output = calculation?.steps.contains { $0.field == title } == true
                        updated = try store.updateField(old[i], item: entry, defaults: defaults, text: value, checked: nil,
                            validatedNumeric: calculation?.numericInputs.contains(title) == true, derived: output)
                    case .setChoice(_, let indices):
                        updated = try store.updateField(old[i], item: entry, defaults: defaults, text: nil, checked: nil,
                                                        indices: indices)
                    case .setChecked(_, let value):
                        updated = try store.updateField(old[i], item: entry, defaults: defaults, text: nil, checked: value,
                                                        resetting: edit.resettingField)
                    default: throw PDFUnsupported("field action")
                    }
                    if let id = old[i].reference { try store.replace(id, with: updated) } else { entries[i] = updated }
                case .review(let i, let state, let author):
                    guard let parent = relations.refs[i], let item = relations.fields[i],
                          item["StateModel"] == nil, item["Parent"] == nil,
                          (author?.utf8.count ?? 0) <= 512 else { throw PDFUnsupported("review target") }
                    let response = try store.allocate()
                    let stamp = snapshotDate(Date())
                    var status = "<< /Type /Annot /Subtype /Text /P \(ref.token) /Rect [0 0 1 1] /F 26"
                    status += " /IRT \(parent.token) /RT /R /StateModel (Review) /State (\(state.rawValue))"
                    status += " /NM (\(UUID().uuidString)) /CreationDate (\(stamp)) /M (\(stamp))"
                    if let author, !author.isEmpty { status += try " /T \(stringToken(author))" }
                    try store.replace(response, with: Data((status + " >>").utf8))
                    entries.append(Data(response.token.utf8))
                case .reply(let i, let text, let author):
                    guard let parent = relations.refs[i], let item = relations.fields[i],
                          item["StateModel"] == nil, item["Parent"] == nil,
                          author.utf8.count <= 1024, text.utf8.count <= 32768,
                          !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                          geometry.pageSize.width >= 20, geometry.pageSize.height >= 20 else {
                        throw PDFUnsupported("reply target")
                    }
                    var target: ResourceDict?
                    guard let native, resourceDictionary(native, i, &target), let target else {
                        throw PDFUnsupported("reply annotation")
                    }
                    let r = try numbers(list(target, "Rect"), 4)
                    let box = Rect2D(x: r[0], y: r[1], width: r[2] - r[0], height: r[3] - r[1])
                        .standardized.applying(geometry.pageTransform)
                    let x = min(geometry.pageSize.width - 10, max(10, box.maxX + 12))
                    let y = min(geometry.pageSize.height - 10, max(10, box.midY))
                    let popup = try store.allocate()
                    let note = try writer.make(.note(at: Point2D(x: x, y: y), text: text, color: .yellow),
                                               reply: (parent, author, popup))
                    let w = min(220, geometry.pageSize.width), h = min(112, geometry.pageSize.height)
                    let frame = Rect2D(x: min(geometry.pageSize.width - w, x + 10), y: min(geometry.pageSize.height - h, y),
                                       width: w, height: h).applying(writer.map)
                    let rect = try "\(pointString(frame.origin)) \(pointString(Point2D(x: frame.maxX, y: frame.maxY)))"
                    let panel = "<< /Type /Annot /Subtype /Popup /P \(ref.token) /Rect [\(rect)] /Open false"
                        + " /Parent \(String(decoding: note, as: UTF8.self)) >>"
                    try store.replace(popup, with: Data(panel.utf8))
                    entries.append(note)
                    entries.append(popup.value.raw)
                case .link(let box, let link):
                    let target = try link.destination(in: store, landing: edit.landing ?? linkLanding, zoom: edit.zoom)
                    entries.append(try edit.linkPatch.create(in: store, on: ref, box: box, geometry: PageGeometry(page), target: target))
                case .actionLink(let box, let action):
                    entries.append(try edit.linkPatch.create(in: store, on: ref, box: box,
                                                             geometry: PageGeometry(page), target: ("A", action.encodedAction())))
                case .namedLink(let box, let name):
                    entries.append(try edit.linkPatch.create(in: store, on: ref, box: box,
                                                             geometry: PageGeometry(page), target: ("A", name.encodedAction())))
                case .reshapeLink(let i, _, _), .retarget(let i, _), .comment(let i, _), .remove(let i), .move(let i, _):
                    guard old.indices.contains(i), changed.insert(i).inserted else {
                        throw PDFUnsupported("annotation index")
                    }
                    var annotation = try relations.fields[i] ?? store.dictionary(old[i])
                    for key in edit.metadata.removing { annotation.removeValue(forKey: key) }
                    let flags = try annotation["F"].map { try require(store.resolve($0).integer) } ?? 0
                    if edit.metadata.mode == .widget {
                        // Preserve the original reference shared with the AcroForm field tree.
                        var item: ResourceDict?
                        guard annotation["Subtype"]?.name == "Widget", flags & (64 | 128 | 512) == 0,
                              let widget = old[i].reference, let native, resourceDictionary(native, i, &item),
                              let item, annotation["P"] == nil || annotation["P"]?.reference == ref,
                              edit.metadata.fields["T"] == nil, !edit.metadata.removing.contains("T")
                        else { throw PDFUnsupported("widget metadata") }
                        let info = try WidgetInfo(item)
                        guard !info.metadataReadOnly, !info.field.password,
                              flags & 32 == 0 || edit.metadata.fields["F"] != nil else { throw PDFUnsupported("protected widget") }
                        var patch = edit.metadata.fields
                        try edit.metadata.widgetAppearance?.apply(to: &annotation, patch: &patch, item: item,
                            defaults: dict(.stored(doc.catalog), "AcroForm"), store: store, fonts: &widgetFonts)
                        try store.replace(widget, with: PDFObjectStore.encode(annotation, replacing: patch))
                        continue
                    }
                    if case .remove = edit.action, annotation["Subtype"]?.name == "Widget" {
                        var item: ResourceDict?
                        guard let native, resourceDictionary(native, i, &item), let item,
                              let widget = old[i].reference, removedWidgets.insert(widget).inserted,
                              annotation["P"] == nil || annotation["P"]?.reference == ref,
                              annotation["Parent"] == nil || annotation["Parent"]?.reference != nil,
                              annotation["StructParent"] == nil else { throw PDFUnsupported("widget reference") }
                        let info = try WidgetInfo(item)
                        let field = info.field
                        guard !field.readOnly, !field.password,
                              field.type == "Tx" || field.choice != nil || field.isCheckbox || field.isRadioButton
                        else { throw PDFUnsupported("protected widget") }
                        prunedFields.insert(annotation["Parent"]?.reference ?? widget)
                        entries[i] = nil
                        continue
                    }
                    guard let subtype = annotation["Subtype"]?.name,
                        (subtype == "Link" || PDFReadingAnnotation.editableKinds.contains(subtype)),
                        flags & (64 | 128 | 512) == 0, annotation["StateModel"] == nil,
                        annotation["StructParent"] == nil, annotation["Parent"] == nil
                    else { throw PDFUnsupported("protected annotation") }
                    if let selector = edit.metadata.stampState {
                        guard subtype == "Stamp", annotation["AS"] != nil, annotation["A"] == nil,
                              annotation["AA"] == nil else { throw PDFUnsupported("protected stamp state") }
                        annotation["AS"] = selector
                        guard try store.normalForm(in: annotation).state != nil else {
                            throw PDFUnsupported("invalid stamp state")
                        }
                    }
                    if case .write(let window) = edit.metadata.popup, annotation["Popup"] == nil {
                        let panel = try store.allocate()
                        try window.write(panel, parent: require(relations.refs[i]).value.raw, page: ref, store: store)
                        entries.append(panel.value.raw)
                        annotation["Popup"] = panel.value
                    }
                    func missingAppearance(text: String? = nil) throws -> Data? {
                        guard annotation["AP"] == nil || (text != nil && annotation["SynomancerGenerated"]?.integer == 1)
                        else { return nil }
                        var item: ResourceDict?
                        guard let native, resourceDictionary(native, i, &item), let item,
                              name(item, "Subtype") == subtype else { throw PDFUnsupported("annotation mismatch") }
                        let form = try GeneratedAppearance(item, replacement: text).write(to: store)
                        return Data("<< /N \(form.token) >>".utf8)
                    }
                    func recordGeneratedPen(_ changes: inout [String: Data]) throws {
                        guard subtype == "Ink", annotation[PDFPenStyle.key] == nil else { return }
                        let tip: PDFPenStyle.Tip = annotation["SynomancerTapered"]?.integer == 1 ? .fountain : .round
                        changes[PDFPenStyle.key] = try Data(PDFPenStyle(tip: tip).token().utf8)
                    }
                    let visible = flags & 3 == 0 && (flags & 32 == 0 || edit.metadata.restoresDisplay)
                    if subtype == "Link" {
                        let flagsOnly = edit.metadata.mode == .only && edit.metadata.fields["F"] != nil
                        guard visible || (flagsOnly && flags & 3 == 0), annotation["AA"] == nil,
                              annotation["IRT"] == nil, annotation["StructParent"] == nil else {
                            throw PDFUnsupported("protected link")
                        }
                        switch edit.action {
                        case .reshapeLink(_, let box, let link):
                            let updated = try store.reshapeLink(annotation, box: box, geometry: PageGeometry(page),
                                                                target: link, landing: edit.landing ?? linkLanding,
                                                                zoom: edit.zoom, changes: edit.linkPatch)
                            try store.replace(require(relations.refs[i]), with: updated)
                        case .retarget(_, let link):
                            let updated = try link.updating(annotation, store: store)
                            if let id = old[i].reference { try store.replace(id, with: updated) } else { entries[i] = updated }
                        case .remove: entries[i] = nil
                        default: throw PDFUnsupported("link edit")
                        }
                    } else if case .reshapeLink = edit.action {
                        throw PDFUnsupported("not a link")
                    } else if case .retarget = edit.action {
                        throw PDFUnsupported("not a link")
                    } else if edit.metadata.mode == .only {
                        // A pure metadata edit must not generate an appearance or add /Contents.
                        let updated = try PDFObjectStore.encode(annotation, replacing: edit.metadata.fields)
                        if let id = relations.refs[i] { try store.replace(id, with: updated) } else { entries[i] = updated }
                    } else if case .move(_, let delta) = edit.action {
                        guard visible else { throw PDFUnsupported("hidden annotation") }
                        let appearance = try missingAppearance()
                        var fields = edit.metadata.fields
                        if appearance != nil { try recordGeneratedPen(&fields) }
                        let updated = try store.movedAnnotation(annotation, by: delta, pageToUser: writer.map,
                                                                size: PageGeometry(page).pageSize, appearance: appearance,
                                                                metadata: fields)
                        if let id = relations.refs[i] { try store.replace(id, with: updated) } else { entries[i] = updated }
                    } else if case .comment(_, let text) = edit.action {
                        if annotation["SynomancerAppearance"] != nil,
                           edit.textReplacement != nil || edit.stampReplacement != nil || edit.stampTurn != nil || edit.signatureTint != nil {
                            throw PDFUnsupported("clear custom appearance before replacing artwork")
                        }
                        if let replacement = edit.textReplacement {
                            guard visible, subtype == "FreeText",
                                  case .styledText(_, let value, _) = replacement, value == text,
                                  annotation["SynomancerTextStyle"] != nil || annotation["DA"] != nil || annotation["DS"] != nil,
                                  !["A", "AA", "AS", "RC", "Path", "Measure"].contains(where: { annotation[$0] != nil })
                            else { throw PDFUnsupported("protected text box") }
                            let ref = try relations.refs[i] ?? store.allocate()
                            entries[i] = try writer.make(replacement, crop: Rect2D(origin: .zero, size: geometry.pageSize),
                                toolStyle: edit, replacing: (ref, annotation, subtype))
                            continue
                        }
                        if edit.signatureTint != nil || edit.stampTurn != nil {
                            guard visible, subtype == "Stamp",
                                  !["A", "AA", "Path", "Measure"].contains(where: { annotation[$0] != nil })
                            else { throw PDFUnsupported("protected stamp") }
                            if annotation["AS"] != nil, try store.normalForm(in: annotation).state == nil {
                                throw PDFUnsupported("inconsistent stamp state")
                            }
                            var patch = edit.metadata.fields
                            if annotation["SynomancerStampAngle"] != nil,
                               patch["Contents"] != nil || edit.metadata.removing.contains("Contents") {
                                throw PDFUnsupported("imported stamp text")
                            }
                            if let turn = edit.stampTurn {
                                guard !turn.box.isEmpty, Rect2D(origin: .zero, size: geometry.pageSize).contains(turn.box)
                                else { throw PDFUnsupported("stamp bounds") }
                                patch.merge(try store.stampPlacement(annotation, box: turn.box.applying(writer.map),
                                                                     degrees: turn.degrees)) { _, new in new }
                            }
                            if let tint = edit.signatureTint {
                                var entry: ResourceDict?
                                guard let native, resourceDictionary(native, i, &entry), let entry else {
                                    throw PDFUnsupported("protected signature")
                                }
                                patch["AP"] = try writer.tintedSignature(entry, fields: annotation, color: tint,
                                                                         degrees: edit.stampTurn?.degrees ?? 0)
                                patch["C"] = try tint.encoded()
                                patch["SynoSignType"] = Data("1".utf8)
                            } else if let turn = edit.stampTurn, turn.degrees != 0 {
                                patch["AP"] = try store.turnedStamp(annotation, degrees: turn.degrees)
                            }
                            let updated = try PDFObjectStore.encode(annotation, replacing: patch)
                            if let id = relations.refs[i] { try store.replace(id, with: updated) } else { entries[i] = updated }
                            continue
                        }
                        if let replacement = edit.stampReplacement {
                            var entry: ResourceDict?
                            guard visible, let ref = relations.refs[i], let native,
                                  resourceDictionary(native, i, &entry), let entry,
                                  subtype == "Stamp" || (subtype == "Ink" && isSignatureAnnotation(entry)),
                                  !["A", "AA", "AS", "RC", "Rotate", "Path", "Measure"].contains(where: { annotation[$0] != nil })
                            else { throw PDFUnsupported("protected stamp") }
                            switch replacement {
                            case .vectorStamp, .imageStamp: break
                            case .ink where edit.signatureInk: break
                            default: throw PDFUnsupported("stamp replacement")
                            }
                            entries[i] = try writer.make(replacement, crop: Rect2D(origin: .zero, size: geometry.pageSize),
                                toolStyle: edit, replacing: (ref, annotation, subtype))
                            continue
                        }
                        if let mark = edit.redraw {
                            let styled = subtype == "FreeText" && annotation["SynomancerTextStyle"] != nil
                            guard visible, let ref = relations.refs[i], styled || annotation["Rotate"] == nil,
                                  !["A", "AA", "AS", "RC", "Path", "Measure"].contains(where: { annotation[$0] != nil })
                            else { throw PDFUnsupported("protected or complex annotation appearance") }
                            let redraw = AnnotationWriter(store: store, page: writer.page, map: .identity)
                            entries[i] = try redraw.make(mark.action, snapshot: mark,
                                replacing: (ref, annotation, subtype), preserveMetadata: true, metadata: edit.metadata.fields)
                            continue
                        }
                        var changes = edit.metadata.fields
                        if !edit.metadata.removing.contains("Contents") {
                            changes["Contents"] = try Data(stringToken(text).utf8)
                        }
                        if annotation["SynomancerAppearance"] == nil, subtype == "Stamp", annotation["SynomancerStampAngle"] != nil {
                            var nativeStamp: ResourceDict?
                            guard let native, resourceDictionary(native, i, &nativeStamp), let nativeStamp else {
                                throw PDFUnsupported("stamp metadata")
                            }
                            changes["AP"] = try writer.updatedStamp(nativeStamp, text: text)
                        }
                        if let font = edit.noteFont {
                            guard subtype == "Text", (6...48).contains(font.size), (0...3).contains(font.style)
                            else { throw PDFUnsupported("note font") }
                            changes["SynomancerNoteSize"] = Data(String(font.size).utf8)
                            changes["SynomancerNoteStyle"] = Data(String(font.style).utf8)
                        }
                        if let tapered = edit.changeTaper {
                            guard subtype == "Ink" else { throw PDFUnsupported("ink style") }
                            changes["SynomancerTapered"] = Data((tapered ? "1" : "0").utf8)
                        }
                        if edit.markupStyle != nil || edit.noteIcon != nil || edit.annotationColor != nil || edit.changeTaper != nil
                            || edit.annotationOpacity != nil || edit.interior != nil || edit.annotationStroke != nil {
                            var item: ResourceDict?
                            guard annotation["SynomancerAppearance"] == nil, visible, PDFInkColor.supportsColor(subtype),
                                  edit.markupStyle == nil || PDFMarkupStyle(rawValue: subtype) != nil,
                                  edit.noteIcon == nil || subtype == "Text",
                                  !["AS", "Rotate", "RC", "A", "AA"].contains(where: { annotation[$0] != nil }),
                                  let native, resourceDictionary(native, i, &item), let item else {
                                throw PDFUnsupported("annotation appearance update")
                            }
                            let points = try edit.shapePoints.map { points -> [Point2D] in
                                let crop = Rect2D(origin: .zero, size: geometry.pageSize).insetBy(dx: -0.001, dy: -0.001)
                                guard points.count <= 8192, points.allSatisfy(crop.contains) else {
                                    throw PDFUnsupported("shape outside page")
                                }
                                return points.map { $0.applying(writer.map) }
                            }
                            let generated = try GeneratedAppearance(item, noteIcon: edit.noteIcon,
                                markup: edit.markupStyle, ink: edit.annotationColor,
                                opacity: edit.annotationOpacity, interior: edit.interior, pen: edit.annotationStroke, shapePoints: points,
                                tapered: edit.changeTaper)
                            if subtype == "Ink" {
                                var brush = try PDFPenStyle.read(item, width: Double(edit.annotationStroke?.width ?? 1))
                                if let tapered = edit.changeTaper { brush.tip = tapered ? .fountain : .round }
                                changes[PDFPenStyle.key] = try Data(brush.token().utf8)
                            }
                            let appearance = try generated.write(to: store)
                            if let pen = edit.annotationStroke {
                                guard edit.commentTranslation == nil else { throw PDFUnsupported("stroke and move") }
                                let border = try pen.validated(for: subtype)
                                changes["BS"] = try Data(border.dictionary.utf8)
                                let target = try pen.targetKind(subtype)
                                if target != subtype { changes["Subtype"] = Data(("/" + target).utf8) }
                                if pen.hidden {
                                    changes["SynomancerStrokeWidth"] = try Data(numberString(pen.width).utf8)
                                } else if PDFAnnotationStroke.isClosed(subtype), let color = list(item, "C"),
                                          resourceCount(color) == 0 {
                                    changes["C"] = Data("[0]".utf8)
                                }
                                if pen.hatch != PDFAnnotationHatch.read(item) {
                                    for (key, value) in pen.hatch.fields { changes[key] = Data(value.utf8) }
                                }
                                if pen.cloudIntensity != nil || annotation["BE"] != nil {
                                    changes["BE"] = try Data(pen.effect.utf8)
                                    if subtype == "Polygon" {
                                        changes["SynomancerFreeformCloud"] = Data((pen.cloudIntensity == nil ? "false" : "true").utf8)
                                    }
                                }
                                if let points, ["Line", "Polygon", "PolyLine"].contains(subtype) {
                                    let values = try points.map(pointString).joined(separator: " ")
                                    changes[subtype == "Line" ? "L" : "Vertices"] = Data("[\(values)]".utf8)
                                }
                                if annotation["Border"] != nil {
                                    let dash = try pen.dash.isEmpty ? "" : " " + border.pattern
                                    changes["Border"] = try Data("[0 0 \(numberString(border.width))\(dash)]".utf8)
                                }
                                if subtype == "Line" || subtype == "PolyLine" {
                                    changes["LE"] = Data("[\(pen.start.token) \(pen.end.token)]".utf8)
                                }
                                let rect = generated.rect
                                let points = try pointString(rect.origin) + " " + pointString(Point2D(x: rect.maxX, y: rect.maxY))
                                changes["Rect"] = Data("[\(points)]".utf8)
                                if let insets = generated.borderInsets {
                                    let values = try insets.map(numberString).joined(separator: " ")
                                    changes["RD"] = Data("[\(values)]".utf8)
                                }
                            }
                            if let style = edit.markupStyle {
                                changes["Subtype"] = Data("/\(style.rawValue)".utf8)
                            }
                            if edit.markupStyle != nil || edit.annotationOpacity != nil {
                                changes["CA"] = try Data(numberString(generated.alpha).utf8)
                            }
                            // A fill without /ca inherits the old /CA. Preserve it
                            // independently when only the stroke opacity changes.
                            if edit.interior != nil || (edit.annotationOpacity != nil && PDFInteriorEdit.supported(subtype)
                                && annotation["IC"] != nil && annotation["ca"] == nil) {
                                changes["ca"] = try Data(numberString(generated.fillAlpha).utf8)
                            }
                            switch edit.interior {
                            case .clear: changes["IC"] = Data("[]".utf8)
                            case .fill(let color?, _): changes["IC"] = try color.encoded()
                            default: break
                            }
                            if let icon = edit.noteIcon { changes["Name"] = Data(icon.token.utf8) }
                            if let color = edit.annotationColor {
                                changes["C"] = try color.encoded()
                            }
                            changes["AP"] = Data("<< /N \(appearance.token) >>".utf8)
                        } else if annotation["SynomancerAppearance"] != nil {
                            // A plain comment does not replace explicitly assigned artwork.
                        } else if subtype == "FreeText", annotation["SynomancerText"] == nil || annotation["SynomancerTextStyle"] != nil {
                            var item: ResourceDict?
                            guard annotation["RC"] == nil, let native, resourceDictionary(native, i, &item), let item
                            else { throw PDFUnsupported("styled text metadata") }
                            changes["AP"] = try writer.updatedText(item, text: text)
                        } else if subtype == "FreeText" {
                            guard annotation["RC"] == nil, annotation["Rotate"] == nil else {
                                throw PDFUnsupported("rich or rotated free text")
                            }
                            if let appearance = try missingAppearance(text: text) {
                                changes["AP"] = appearance
                                changes["SynomancerGenerated"] = Data("1".utf8)
                            } else {
                                changes["AP"] = try store.textForm(annotation, text: text, multiline: true)
                            }
                        } else if let appearance = try missingAppearance() {
                            try recordGeneratedPen(&changes)
                            changes["AP"] = appearance
                        }
                        let updated: Data
                        if let delta = edit.commentTranslation {
                            guard visible else { throw PDFUnsupported("hidden annotation") }
                            updated = try store.movedAnnotation(annotation, by: delta, pageToUser: writer.map,
                                size: geometry.pageSize, appearance: nil, metadata: changes)
                        } else {
                            updated = try PDFObjectStore.encode(annotation, replacing: changes)
                        }
                        if let id = relations.refs[i] {
                            try store.replace(id, with: updated)
                        } else {
                            entries[i] = updated
                        }
                    } else {
                        entries[i] = nil
                    }
                default:
                    entries.append(try writer.make(edit.action, crop: Rect2D(origin: .zero, size: geometry.pageSize),
                                                   toolStyle: edit, noteIcon: edit.noteIcon))
                }
            }
            let kept = entries.compactMap { $0 }
            guard kept.count <= 4096 else { throw PDFUnsupported("annotation count") }
            if let reportRemovedSlots, kept.count < entries.count {
                // Includes dependent popups and review states discarded by AnnotationRelations.
                reportRemovedSlots(number, IndexSet(old.indices.filter { entries[$0] == nil }))
            }
            if !changed.isEmpty || old.count != kept.count {
                var list = Data("[".utf8)
                for value in kept {
                    list.append(value)
                    list.append(32)
                }
                list.append(93)
                patch["Annots"] = list
            }
            try store.replace(ref, with: PDFObjectStore.encode(fields, replacing: patch))
            checks[number] = (kept.count, rotation)
        }
        guard prunedFields.isDisjoint(with: editedFields) else { throw PDFUnsupported("conflicting widget edits") }
        try store.removeWidgets(removedWidgets)
        // Pruning may replace /AcroForm. Bind new resources against that
        // revision so a font change cannot resurrect a deleted field.
        let output = try removedWidgets.isEmpty || widgetFonts.isEmpty ? store : PDFObjectStore(store.export())
        try widgetFonts.install(in: output)
        let candidate = try output.export()
        let parsed = try PDFObjectStore(candidate)
        let reopened = try PDFDocumentRef(store: parsed)
        guard reopened.numberOfPages == doc.numberOfPages, parsed.pages == store.pages else {
            throw PDFUnsupported("reopen page tree")
        }
        for (number, check) in checks {
            let page = try require(reopened.page(at: number))
            let array = list(.stored(page.dictionary), "Annots")
            guard (array.map(resourceCount) ?? 0) == check.0, (Int(page.rotationAngle) - check.1) % 360 == 0 else {
                throw PDFUnsupported("reopen page edit")
            }
        }
        if let transaction {
            let snapshot = try PDFReadingSnapshot(data: candidate)
            guard try snapshot.editAccess().calculation == calculation,
                  try PDFFormSnapshot(require(snapshot.documentRef), calculation: calculation).values == transaction.values else {
                throw PDFUnsupported("reopen calculated fields")
            }
        }
        try Task.checkCancellation()
        return candidate
    }

    public func organize(_ operation: PDFPageOperation, page: Int, expected: UUID) throws {
        guard calculation == nil, revision == expected else { throw PDFUnsupported("stale edit") }
        try publish(Self.organized(source, operation: operation, page: page, useMediaBox: false))
    }

    /// Preserve physical order within a selection and publish exactly one undo step.
    public func organize(_ operation: PDFPageBatchOperation, pages: Set<Int>, expected: UUID) throws {
        guard calculation == nil, revision == expected else { throw PDFUnsupported("stale edit") }
        let count = try PDFDocumentRef(data: source).numberOfPages
        guard !pages.isEmpty, pages.allSatisfy({ $0 >= 1 && $0 <= count }) else {
            throw PDFUnsupported("page selection")
        }
        try Task.checkCancellation()
        let candidate: Data
        switch operation {
        case .move(let start):
            guard (1...(count - pages.count + 1)).contains(start) else {
                throw PDFUnsupported("move destination")
            }
            var order = (1...count).filter { !pages.contains($0) }
            order.insert(contentsOf: pages.sorted(), at: start - 1)
            if order.elementsEqual(1...count) { return }
            candidate = try Self.reordering(source, pages: order)
        case .delete:
            guard pages.count < count else { throw PDFUnsupported("cannot delete all pages") }
            candidate = try Self.retaining(source, pages: (1...count).filter { !pages.contains($0) })
        case .rotateClockwise:
            candidate = try Self.rotating(source, pages: pages.sorted(), quarterTurns: 1)
        case .rotateCounterclockwise:
            candidate = try Self.rotating(source, pages: pages.sorted(), quarterTurns: -1)
        }
        try publish(candidate)
    }

    /// The caller verifies the immutable prefix against its edition identity.
    /// Inserted and duplicated pages have no source in that edition.
    public static func sourcePageOrder(in data: Data, editionLength: Int) throws -> [Int?] {
        guard editionLength > 0, editionLength <= data.count else { throw PDFUnsupported("edition length") }
        let origins = try PDFPageOrigins(data.prefix(editionLength))
        return try origins.order(in: data)
    }

    /// The book journal supplies a complete list of one-based physical page numbers.
    public static func reordering(_ data: Data, pages: [Int]) throws -> Data {
        let doc = try editableReference(data)
        let store = try PDFObjectStore(data)
        guard pages.count == doc.numberOfPages, store.pages.count == pages.count,
              pages.allSatisfy({ (1...pages.count).contains($0) }) else { throw PDFUnsupported("page order") }
        let order = pages.map { store.pages[$0 - 1] }
        if order == store.pages { return data }
        try store.reorder(order)
        return try verifiedOrder(store, doc, order, operation: nil, page: 1)
    }

    /// Keep selected physical pages in source order. This is an incremental
    /// revision and does not erase the removed content from file history.
    public static func retaining(_ data: Data, pages: [Int]) throws -> Data {
        try retainingWithLinks(data, pages: pages).data
    }

    static func retainingWithLinks(_ data: Data, pages: [Int], exporting: Bool = false) throws
        -> (data: Data, deletedLinks: [Int: IndexSet]) {
        let doc = try editableReference(data)
        let store = try PDFObjectStore(data)
        guard !pages.isEmpty, doc.numberOfPages == store.pages.count, Set(pages).count == pages.count,
              pages.allSatisfy({ (1...doc.numberOfPages).contains($0) }) else { throw PDFUnsupported("page selection") }
        let kept = Set(pages.map { store.pages[$0 - 1] })
        if kept.count == store.pages.count { return (data, [:]) }
        let (order, deleted) = try store.retainPages(kept, exporting: exporting)
        let removed = Set(store.pages).subtracting(kept)
        let bytes = try verifiedOrder(store, doc, order, operation: nil, page: 1, removed: removed)
        var links = [Int: IndexSet]()
        for (index, ref) in store.pages.enumerated() where deleted[ref] != nil { links[index] = deleted[ref] }
        return (bytes, links)
    }

    /// Match the library's blank-page tool, including media-box origin and rotation.
    public static func insertingBlank(_ data: Data, after page: Int) throws -> Data {
        _ = try editableReference(data)
        return try organized(data, operation: .insertBlank, page: page, useMediaBox: true)
    }

    private static func organized(_ source: Data, operation: PDFPageOperation, page: Int, useMediaBox: Bool) throws -> Data {
        let store = try PDFObjectStore(source)
        let doc = try PDFDocumentRef(store: store)
        guard doc.numberOfPages == store.pages.count, (1...doc.numberOfPages).contains(page),
            let original = doc.page(at: page) else { throw PDFUnsupported("organize page") }
        let index = page - 1
        let order: [PDFObjectReference]
        switch operation {
        case .moveEarlier, .moveLater:
            let target = index + (operation == .moveEarlier ? -1 : 1)
            guard store.pages.indices.contains(target) else { throw PDFUnsupported("move destination") }
            var moved = store.pages
            moved.swapAt(index, target)
            try store.reorder(moved)
            order = moved
        case .insertBlank:
            let geometry = try PageGeometry(original, box: useMediaBox ? .mediaBox : .cropBox)
            let rect = useMediaBox ? geometry.bounds2D : Rect2D(origin: .zero, size: geometry.pageSize)
            let box = try [rect.minX, rect.minY, rect.maxX, rect.maxY].map(numberString).joined(separator: " ")
            order = try store.resizeTree(at: index, blank: Data("[\(box)]".utf8), delete: false,
                                         rotation: useMediaBox ? geometry.rotation : 0)
        case .duplicate, .delete:
            order = try store.resizeTree(at: index, blank: nil, delete: operation == .delete)
        }
        return try verifiedOrder(store, doc, order, operation: operation, page: page, useMediaBox: useMediaBox)
    }

    private static func verifiedOrder(_ store: PDFObjectStore, _ doc: PDFDocumentRef, _ order: [PDFObjectReference],
                                      operation: PDFPageOperation?, page: Int, useMediaBox: Bool = false,
                                      removed: Set<PDFObjectReference> = []) throws -> Data {
        let index = page - 1
        try store.repairShadowedDestinations(in: order)
        if removed.isEmpty { try store.reorderLabels(order, duplicateOf: operation == .duplicate ? index : nil) }
        let candidate = try store.export()
        let parsed = try PDFObjectStore(candidate)
        let reopened = try PDFDocumentRef(store: parsed)
        if !removed.isEmpty { try parsed.validateRemoval(of: removed, from: store) }
        if operation == .delete { try parsed.validateRemoval(of: store.pages[index], from: store) }
        guard reopened.numberOfPages == order.count, parsed.pages == order else {
            throw PDFUnsupported("reopen page order")
        }
        let prior = Dictionary(uniqueKeysWithValues: store.pages.enumerated().map { ($0.element, $0.offset + 1) })
        for (offset, id) in order.enumerated() where prior[id] != offset + 1 || offset == index {
            try Task.checkCancellation()
            let old = try require(doc.page(at: prior[id] ?? page))
            let new = try require(reopened.page(at: offset + 1))
            let before = try PageGeometry(old, box: useMediaBox && prior[id] == nil ? .mediaBox : .cropBox)
            let after = try PageGeometry(new)
            guard before.size == after.size,
                  (prior[id] == nil && !useMediaBox) || (before.userBounds == after.userBounds && before.rotation == after.rotation) else {
                throw PDFUnsupported("reopen geometry")
            }
        }
        return candidate
    }

    func publish(_ candidate: Data) throws {
        try Task.checkCancellation()
        while let oldest = history.first, history.count >= 64 || source.count - oldest > 64 << 20 {
            history.removeFirst()
        }
        history.append(source.count)
        source = candidate
        revision = UUID()
        redoStack.removeAll()
    }

    public func save(to url: URL, expected: UUID) throws {
        guard expected == revision, url.isFileURL else { throw PDFUnsupported("save destination or revision") }
        try Task.checkCancellation()
        try source.write(to: url, options: .atomic)
    }
}
