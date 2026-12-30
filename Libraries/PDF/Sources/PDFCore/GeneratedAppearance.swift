import CoreGraphics
import GraphicsCoreCG
import Foundation
import PDFObjectStore

func squiggle(from a: CGPoint, to b: CGPoint, remaining: inout Int) throws -> String {
    let x = b.x - a.x, y = b.y - a.y
    let length = hypot(x, y)
    guard length > 0, length < 1e6 else { throw PDFUnsupported("squiggle") }
    let steps = max(2, Int(length / 2) * 2)
    guard steps <= remaining else { throw PDFUnsupported("squiggle budget") }
    remaining -= steps
    var path = try pointString(a) + " m "
    for j in 1...steps {
        if j.isMultiple(of: 256) { try Task.checkCancellation() }
        let t = Double(j) / Double(steps)
        let offset = j.isMultiple(of: 2) ? 0 : min(0.5, 1.5 / length)
        path += try pointString(CGPoint(x: a.x + t*x - offset*y, y: a.y + t*y + offset*x)) + " l "
    }
    return path
}

/// Drawing operators are built from checked numbers only. The form lives in
/// PDF user space, so screen replay, print and incremental saves share the path.
struct GeneratedAppearance {
    let rect: CGRect
    let alpha: Double
    let fillAlpha: Double
    let operations: Data
    private let hatchState: String
    private(set) var borderInsets: [CGFloat]?

    func write(to store: PDFObjectStore) throws -> PDFObjectReference {
        let form = try store.allocate()
        let box = try "\(pointString(rect.origin)) \(pointString(CGPoint(x: rect.maxX, y: rect.maxY)))"
        let opacity = try numberString(alpha)
        let fillOpacity = try numberString(fillAlpha)
        let prefix = "/GS gs\n"
        let header = """
        << /Type /XObject /Subtype /Form /BBox [\(box)]
        /Resources << /ExtGState << /GS << /ca \(fillOpacity) /CA \(opacity) >> \(hatchState) >> >>
        /Length \(prefix.utf8.count + operations.count) >>
        stream

        """
        var data = Data((header + prefix).utf8)
        data.append(operations)
        data.append(Data("endstream".utf8))
        try store.replace(form, with: data)
        return form
    }

    // Old editors sometimes wrote a PDF name (and escaped it twice) instead of a DA string.
    private static func legacyAppearance(_ item: ResourceDict) -> String? {
        guard let raw = name(item, "DA"), raw.utf8.count <= 4096 else { return nil }
        var value = raw
        for _ in 0..<2 where !value.contains(" Tf") {
            let bytes = Array(value.utf8)
            var result = [UInt8]()
            var i = 0
            while i < bytes.count {
                if bytes[i] == 35, i + 2 < bytes.count,
                   let byte = UInt8(String(decoding: bytes[(i + 1)...(i + 2)], as: UTF8.self), radix: 16) {
                    result.append(byte)
                    i += 3
                } else {
                    result.append(bytes[i])
                    i += 1
                }
            }
            value = String(decoding: result, as: UTF8.self)
        }
        guard value.contains(" Tf") else { return nil }
        return value.hasPrefix("/") ? value : "/" + value
    }

    // DS describes a single default style. It is not an RC document.
    static func freeTextStyle(_ item: ResourceDict) throws -> (size: Double, color: [Double], font: String, alignment: Int) {
        guard !has(item, "RC") else { throw PDFUnsupported("rich text content") }
        var (size, color, font) = try textStyle(item, freeText: true)
        var alignment = try has(item, "Q") ? integer(item, "Q") : 0
        guard (0...2).contains(alignment) else { throw PDFUnsupported("text alignment") }
        if has(item, "DS") {
            let css = try require(string(item, "DS", limit: 8192))
            let trim = CharacterSet.whitespacesAndNewlines
            for declaration in css.split(separator: ";") {
                let pair = declaration.split(separator: ":", maxSplits: 1)
                guard pair.count == 2 else { continue }
                let value = pair[1].trimmingCharacters(in: trim)
                switch pair[0].trimmingCharacters(in: trim).lowercased() {
                case "font-family":
                    let quotes = trim.union(CharacterSet(charactersIn: "'\""))
                    if let first = value.split(separator: ",").first {
                        let family = first.trimmingCharacters(in: quotes)
                        if !family.isEmpty && family.utf8.count <= 128 { font = family }
                    }
                case "font-size":
                    guard value.lowercased().hasSuffix("pt"), let n = Double(value.dropLast(2)),
                          (4...144).contains(n) else { throw PDFUnsupported("text size") }
                    size = n
                case "color":
                    guard value.count == 7, value.first == "#", let rgb = UInt32(value.dropFirst(), radix: 16)
                    else { throw PDFUnsupported("text color") }
                    color = [16, 8, 0].map { Double((rgb >> $0) & 255) / 255 }
                case "text-align":
                    guard let index = ["left", "center", "right"].firstIndex(of: value.lowercased())
                    else { throw PDFUnsupported("text alignment") }
                    alignment = index
                case "font-weight", "font-style", "text-decoration":
                    guard ["normal", "400", "none"].contains(value.lowercased()) else {
                        throw PDFUnsupported("text traits")
                    }
                default: throw PDFUnsupported("text style property")
                }
            }
        }
        return (size == 0 ? 12 : size, color, font, alignment)
    }

    /// Parse a limited default appearance. Never replay a DA string as content.
    static func textStyle(_ item: ResourceDict, freeText: Bool = false) throws -> (size: Double, color: [Double], font: String) {
        guard has(item, "DA") else { return (12, [0], "Helvetica") }
        let spec = try require(string(item, "DA", limit: 4096) ?? (freeText ? legacyAppearance(item) : nil))
        return try defaultStyle(spec)
    }

    static let standardAliases = ["Helv": "Helvetica", "TiRo": "Times-Roman", "Cour": "Courier"]

    static func defaultStyle(_ spec: String, resolveAlias: Bool = true) throws -> (size: Double, color: [Double], font: String) {
        guard spec.utf8.count <= 4096 else { throw PDFUnsupported("default appearance") }
        var font = resolveAlias ? "Helvetica" : ""
        var size = 12.0
        var color = [0.0]
        try Data(spec.utf8).withUnsafeBytes { bytes in
            var lexer = Lexer(data: bytes)
            var args = [Operand]()
            while let token = try lexer.next() {
                guard case .op(let op) = token else {
                    guard args.count < 4 else { throw PDFUnsupported("text style operands") }
                    args.append(token)
                    continue
                }
                switch (op, args.count) {
                case ("Tf", 2):
                    let key = try args[0].key()
                    font = resolveAlias ? standardAliases[key] ?? key : key
                    size = try args[1].scalar()
                case ("g", 1), ("rg", 3), ("k", 4):
                    color = try args.map { try $0.scalar() }
                default: throw PDFUnsupported("text style operator")
                }
                args.removeAll()
            }
            guard args.isEmpty, color.allSatisfy({ (0...1).contains($0) }) else {
                throw PDFUnsupported("text style")
            }
        }
        return (size, color, font)
    }

    init(_ item: Dict, replacement: String? = nil, checked: Bool? = nil, defaults: Dict? = nil,
         choice: PDFChoiceField? = nil, noteIcon: PDFTextAnnotationIconType? = nil,
         markup: PDFMarkupStyle? = nil, ink: PDFInkColor? = nil,
         opacity override: Double? = nil, interior: PDFInteriorEdit? = nil,
         pen: PDFAnnotationStroke? = nil, shapePoints: [CGPoint]? = nil, tapered: Bool? = nil,
         widgetAppearance: WidgetAppearance? = nil) throws {
        try self.init(.borrowed(item), replacement: replacement, checked: checked, defaults: defaults.map(ResourceDict.borrowed),
                      choice: choice, noteIcon: noteIcon, markup: markup, ink: ink, opacity: override, interior: interior,
                      pen: pen, shapePoints: shapePoints, tapered: tapered, widgetAppearance: widgetAppearance)
    }

    init(_ item: ResourceDict, replacement: String? = nil, checked: Bool? = nil, defaults: ResourceDict? = nil,
         choice: PDFChoiceField? = nil, noteIcon: PDFTextAnnotationIconType? = nil,
         markup: PDFMarkupStyle? = nil, ink: PDFInkColor? = nil,
         opacity override: Double? = nil, interior: PDFInteriorEdit? = nil,
         pen: PDFAnnotationStroke? = nil, shapePoints: [CGPoint]? = nil, tapered: Bool? = nil,
         widgetAppearance: WidgetAppearance? = nil) throws {
        let original = try require(name(item, "Subtype"))
        let kind = try pen?.targetKind(original) ?? markup?.rawValue ?? original
        let originalCloud = try PDFAnnotationStroke.cloud(item, kind: kind)
        let cloud = pen == nil ? originalCloud : pen?.cloudIntensity
        if shapePoints != nil {
            guard pen != nil, PDFInteriorEdit.supported(kind) else { throw PDFUnsupported("shape points") }
        }
        let repaint = widgetAppearance != nil || tapered != nil || pen != nil || ink != nil || markup != nil || override != nil || interior != nil
        guard interior == nil || PDFInteriorEdit.supported(kind),
              (!has(item, "AP") || repaint || (kind == "Text" && noteIcon != nil) || choice != nil
               || (["FreeText", "Widget"].contains(kind) && replacement != nil)),
              !has(item, "Path"), !has(item, "Measure"),
              !has(item, "LL"), !has(item, "Cap"), !has(item, "BM") else {
            throw PDFUnsupported("custom annotation appearance")
        }
        let r = try numbers(list(item, "Rect"), 4)
        let box = CGRect(x: r[0], y: r[1], width: r[2] - r[0], height: r[3] - r[1]).standardized
        guard !box.isEmpty else { throw PDFUnsupported("annotation rectangle") }
        var paintBox = box
        func scalar(_ d: ResourceDict, _ key: String, _ fallback: Double) throws -> Double {
            guard has(d, key) else { return fallback }
            var n: CGFloat = 0
            guard resourceNumber(d, key, &n), n.isFinite else { throw PDFUnsupported(key) }
            return n
        }
        var opacity = try scalar(item, "CA", original == "Highlight" ? 0.32 : 1)
        if let markup {
            let source = try require(PDFMarkupStyle(rawValue: original), "markup source")
            guard (0...1).contains(opacity) else { throw PDFUnsupported("markup opacity") }
            opacity = markup.opacity(from: source, alpha: opacity)
        }
        let requested = override ?? opacity
        guard (0...1).contains(opacity), (0...1).contains(requested) else { throw PDFUnsupported("annotation opacity") }
        alpha = (requested * 1e6).rounded() / 1e6
        if case .fill(_, let value) = interior {
            fillAlpha = value
        } else if PDFInteriorEdit.supported(kind) {
            fillAlpha = try scalar(item, "ca", opacity)
        } else {
            fillAlpha = alpha
        }
        guard (0...1).contains(fillAlpha) else { throw PDFUnsupported("annotation fill opacity") }
        func color(_ key: String, default fallback: [Double], from source: ResourceDict? = nil) throws -> [Double] {
            let item = source ?? item
            guard has(item, key) else { return fallback }
            let values = try require(list(item, key))
            let count = resourceCount(values)
            guard [0, 1, 3, 4].contains(count) else { throw PDFUnsupported("annotation color") }
            let components = try numbers(values, count)
            guard components.allSatisfy({ (0...1).contains($0) }) else { throw PDFUnsupported("annotation color") }
            return components
        }
        func paint(_ components: [Double], stroke: Bool = false) throws -> String {
            guard !components.isEmpty else { return "" }
            let op = components.count == 1 ? "g" : (components.count == 3 ? "rg" : "k")
            return try components.map { try numberString($0) }.joined(separator: " ") + " " + (stroke ? op.uppercased() : op) + "\n"
        }
        var tint = try ink?.checkedComponents() ?? color("C", default: ["Highlight", "Text"].contains(kind) ? [1, 0.84, 0] : [0])
        if tint.isEmpty && pen?.hidden == false && PDFAnnotationStroke.isClosed(kind) { tint = [0] }
        let fill: [Double]
        switch interior {
        case .clear: fill = []
        case .fill(let ink, _):
            fill = try ink?.checkedComponents() ?? color("IC", default: [])
            guard !fill.isEmpty else { throw PDFUnsupported("missing interior color") }
        case nil: fill = try color("IC", default: [])
        }
        var width = 1.0
        var dash: ResourceList?
        var dashed = false
        if let pen {
            _ = try pen.validated(for: kind)
            width = pen.width
        } else if has(item, "BS") {
            let style = try require(dict(item, "BS"))
            let type = try has(style, "S") ? require(name(style, "S")) : "S"
            guard type == "S" || type == "D" else { throw PDFUnsupported("border style") }
            width = try scalar(style, "W", 1)
            dashed = type == "D"
            if dashed, has(style, "D") { dash = try require(list(style, "D")) }
        } else if has(item, "Border") {
            let border = try require(list(item, "Border"))
            width = try number(border, 2)
            if resourceCount(border) == 4 {
                guard resourceArray(border, 3, &dash) else { throw PDFUnsupported("border dash") }
                dashed = true
            }
        }
        guard (0...1000).contains(width) else { throw PDFUnsupported("border width") }
        let stroke = !tint.isEmpty && width > 0 && pen?.hidden != true
        let cloudWidth = pen?.width ?? PDFAnnotationStroke.toolWidth(item, width: width)
        var body = try paint(tint, stroke: true) + paint(fill) + "\(numberString(width)) w 1 J 1 j\n"
        if let pen, !pen.dash.isEmpty {
            body += try AnnotationStroke(width: width, dash: pen.dash).pattern + " 0 d\n"
        } else if dashed {
            let count = dash.map(resourceCount) ?? 1
            guard (1...32).contains(count) else { throw PDFUnsupported("dash size") }
            let lengths = try dash.map { try numbers($0, count) } ?? [3]
            guard lengths.allSatisfy({ (0.01...10000).contains($0) }) else { throw PDFUnsupported("dash") }
            body += try "[" + lengths.map { try numberString($0) }.joined(separator: " ") + "] 0 d\n"
        }
        // A larger pen or new caps can extend beyond the old /Rect. Grow
        // the form and annotation together without scaling the path.
        func include(_ point: CGPoint, radius: CGFloat) {
            guard pen != nil else { return }
            // Keep the antialiased form clip away from the stroke fringe.
            let pad = radius + 1
            paintBox = paintBox.union(CGRect(x: point.x - pad, y: point.y - pad,
                                             width: 2 * pad, height: 2 * pad))
        }
        func includeEnd(_ style: PDFLineStyle, from: CGPoint, tip: CGPoint) {
            switch style {
            case .none: break
            case .openArrow, .closedArrow:
                for wing in arrowWings(from: from, to: tip, width: width) { include(wing, radius: width / 2) }
            default: include(tip, radius: 3.5 * width)
            }
        }
        var remaining = 65536
        func points(_ array: ResourceList?, minimum: Int) throws -> [CGPoint] {
            let a = try require(array)
            let n = resourceCount(a)
            guard n.isMultiple(of: 2), n / 2 >= minimum, n / 2 <= remaining else { throw PDFUnsupported("point list") }
            remaining -= n / 2
            return try stride(from: 0, to: n, by: 2).map { i in
                if i.isMultiple(of: 512) { try Task.checkCancellation() }
                let point = try CGPoint(x: number(a, i), y: number(a, i + 1))
                if pen != nil {
                    guard box.insetBy(dx: -0.001, dy: -0.001).contains(point) else {
                        throw PDFUnsupported("stroke outside annotation")
                    }
                    include(point, radius: width / 2)
                }
                return point
            }
        }
        func path(_ vertices: [CGPoint], closed: Bool) throws -> String {
            var result = ""
            for (i, point) in vertices.enumerated() {
                result += try pointString(point) + (i == 0 ? " m " : " l ")
            }
            if closed { result += "h " }
            return result
        }
        let hatch = pen?.hatch ?? PDFAnnotationHatch.read(item)
        hatchState = try hatch.state(alpha: alpha)
        func closedShape(_ outline: String, _ bounds: CGRect) throws -> String {
            if pen?.hidden == true && fill.isEmpty && hatch.pattern == .none {
                throw PDFUnsupported("shape without stroke or fill")
            }
            return try hatch.appearance(outline, in: bounds, fill: !fill.isEmpty, stroke: stroke, tint: paint(tint))
        }
        switch kind {
        case "Widget":
            let info = try WidgetInfo(item)
            let field = info.field
            let mk = try has(item, "MK") ? require(dict(item, "MK")) : nil
            let rotation = try widgetAppearance?.rotation ?? mk.map { try has($0, "R") ? integer($0, "R") : 0 } ?? 0
            guard rotation.isMultiple(of: 90), mk.map({ !has($0, "I") }) ?? true else { throw PDFUnsupported("widget style") }
            let angle = (rotation % 360 + 360) % 360
            let frame = box
            let box = CGRect(origin: .zero, size: angle.isMultiple(of: 180) ? frame.size
                             : CGSize(width: frame.height, height: frame.width))
            let matrix: String
            switch angle {
            case 90: matrix = try "0 1 -1 0 \(numberString(frame.maxX)) \(numberString(frame.minY))"
            case 180: matrix = try "-1 0 0 -1 \(numberString(frame.maxX)) \(numberString(frame.maxY))"
            case 270: matrix = try "0 -1 1 0 \(numberString(frame.minX)) \(numberString(frame.maxY))"
            default: matrix = try "1 0 0 1 \(pointString(frame.origin))"
            }
            body += matrix + " cm\n"
            let background = try widgetAppearance?.background ?? mk.map { try color("BG", default: [], from: $0) } ?? []
            if !background.isEmpty {
                body += try paint(background) + "0 0 \(numberString(box.width)) \(numberString(box.height)) re f\n"
            }
            let border: [Double]
            if let widgetAppearance, !widgetAppearance.removed { border = widgetAppearance.border }
            else if let mk, widgetAppearance == nil { border = try color("BC", default: [], from: mk) }
            else { border = field.isCheckbox || field.isRadioButton ? [0] : [] }
            if width > 0, !border.isEmpty {
                guard min(box.width, box.height) > width else { throw PDFUnsupported("widget border") }
                let b = box.insetBy(dx: width / 2, dy: width / 2)
                body += try paint(border, stroke: true)
                if field.isRadioButton {
                    body += try ellipsePath(b) + " S\n"
                } else {
                    body += try "\(pointString(b.origin)) \(numberString(b.width)) \(numberString(b.height)) re S\n"
                }
            }
            if field.isRadioButton {
                if checked ?? field.isSelected {
                    let dot = box.insetBy(dx: box.width * 0.26, dy: box.height * 0.26)
                    body += try "0 g " + ellipsePath(dot) + " f\n"
                }
            } else if field.isCheckbox {
                if checked ?? (field.value != nil && field.value != "Off") {
                    let side = min(box.width, box.height)
                    let points = [CGPoint(x: box.midX - side * 0.3, y: box.midY),
                                  CGPoint(x: box.midX - side * 0.08, y: box.midY - side * 0.25),
                                  CGPoint(x: box.midX + side * 0.3, y: box.midY + side * 0.28)]
                    body += try "[] 0 d 0 G \(numberString(side * 0.1)) w " + path(points, closed: false) + "S"
                }
            } else if field.type == "Btn", info.flags & 65536 != 0 {
                let title = replacement ?? (widgetAppearance == nil ? mk.flatMap { string($0, "CA") } : widgetAppearance?.caption)
                if let title, !title.isEmpty {
                    let style = try widgetAppearance?.text ?? WidgetTextStyle.read(info, defaults: defaults)
                    let appearance = try TextAppearance(text: title, box: box,
                        pageToUser: CGAffineTransform(a: 1, b: 0, c: 0, d: -1, tx: 0, ty: box.height),
                        requested: style.size == 0 ? min(14, max(4, box.height - 4)) : style.size, shrink: true, alignment: 1, families: style.families)
                    body += try paint(style.color) + appearance.paths
                }
            } else if let options = choice ?? field.choice {
                let style = try widgetAppearance?.text ?? WidgetTextStyle.read(info, defaults: defaults)
                let size = style.size == 0 ? 12 : style.size
                let alignment = style.alignment
                guard (0...2).contains(alignment), box.width > 4, box.height > 4, box.height < 1e6 else {
                    throw PDFUnsupported("choice box")
                }
                let rowHeight = options.isCombo ? box.height : min(box.height, max(10, size * 1.3 + 4))
                let count = options.isCombo ? 1 : min(options.options.count - options.top, Int(box.height / rowHeight))
                guard count <= 256 else { throw PDFUnsupported("visible choice rows") }
                let selected = Set(options.indices)
                for row in 0..<count {
                    let index = options.top + row
                    let label = options.isCombo ? (options.labels.first ?? "") : options.options[index].label
                    let area = CGRect(x: box.minX, y: box.maxY - CGFloat(row + 1) * rowHeight,
                                      width: box.width, height: rowHeight)
                    let highlight = !options.isCombo && selected.contains(index)
                    if highlight {
                        body += try "0.12 0.35 0.72 rg \(pointString(area.origin)) \(numberString(area.width)) \(numberString(rowHeight)) re f\n"
                    }
                    let transform = CGAffineTransform(a: 1, b: 0, c: 0, d: -1, tx: area.minX, ty: area.maxY)
                    let line = try TextAppearance(text: label, box: CGRect(origin: .zero, size: area.size),
                        pageToUser: transform, requested: size, shrink: true, alignment: alignment, families: style.families)
                    body += try paint(highlight ? [1] : style.color) + line.paths
                    guard body.utf8.count <= 8 << 20 else { throw PDFUnsupported("choice appearance size") }
                }
            } else if field.type == "Tx" {
                guard !field.password else { break }
                guard info.flags & (1_048_576 | 33_554_432) == 0,
                      !info.hierarchy.contains(where: { has($0, "RV") }) else { throw PDFUnsupported("complex widget") }
                let text = replacement ?? field.value ?? ""
                let comb = widgetAppearance?.comb ?? (info.flags & 16_777_216 != 0)
                let cells = comb ? try integer(require(info.source("MaxLen", defaults: nil)), "MaxLen") : 0
                guard !comb || (info.flags & 4096 == 0 && (1...65536).contains(cells)
                    && text.utf16.count <= cells && !text.contains(where: \.isNewline))
                else { throw PDFUnsupported("comb field") }
                guard !text.isEmpty else { break }
                let style = try widgetAppearance?.text ?? WidgetTextStyle.read(info, defaults: defaults)
                let alignment = style.alignment
                guard (0...2).contains(alignment) else { throw PDFUnsupported("field alignment") }
                if comb {
                    let width = box.width / CGFloat(cells)
                    let free = cells - text.count
                    let first = alignment == 2 ? free : alignment == 1 ? free / 2 : 0
                    let size = style.size == 0 ? min(144, max(4, min(width, box.height) - 4)) : style.size
                    body += try paint(style.color)
                    for (offset, character) in text.enumerated() {
                        let x = box.minX + CGFloat(first + offset) * width
                        let cell = try TextAppearance(text: String(character),
                            box: CGRect(x: 0, y: 0, width: width, height: box.height),
                            pageToUser: CGAffineTransform(a: 1, b: 0, c: 0, d: -1, tx: x, ty: box.maxY),
                            requested: size, shrink: true, alignment: 1, families: style.families)
                        body += cell.paths
                        guard body.utf8.count <= 8 << 20 else { throw PDFUnsupported("comb appearance size") }
                    }
                    break
                }
                let transform = CGAffineTransform(a: 1, b: 0, c: 0, d: -1, tx: box.minX, ty: box.maxY)
                let appearance = try TextAppearance(text: text, box: CGRect(origin: .zero, size: box.size),
                    pageToUser: transform, requested: style.size == 0 ? min(144, max(4, box.height - 4)) : style.size,
                    shrink: true, alignment: alignment, multiline: info.flags & 4096 != 0, families: style.families)
                body += try paint(style.color) + appearance.paths
            } else { throw PDFUnsupported("widget type") }
        case "FreeText":
            let angle = try has(item, "Rotate") ? integer(item, "Rotate") : 0
            guard [0, 90, 180, 270].contains(angle) else { throw PDFUnsupported("free text rotation") }
            let style = try Self.freeTextStyle(item)
            let alignment = style.alignment
            let text = try replacement ?? require(string(item, "Contents", limit: 32768))
            let d = try has(item, "RD") ? numbers(list(item, "RD"), 4) : [0, 0, 0, 0]
            guard d.allSatisfy({ $0 >= 0 }), box.width > d[0] + d[2] + 2 * width,
                  box.height > d[1] + d[3] + 2 * width else { throw PDFUnsupported("free text margins") }
            let frame = CGRect(x: box.minX + d[0], y: box.minY + d[1],
                               width: box.width - d[0] - d[2], height: box.height - d[1] - d[3])
            body += try paint(style.color, stroke: true)
            if has(item, "CL") {
                let leader = try points(list(item, "CL"), minimum: 2)
                let end = try has(item, "LE") ? require(name(item, "LE")) : "None"
                guard leader.count <= 3, ["None", "OpenArrow", "ClosedArrow"].contains(end),
                      leader.allSatisfy({ box.insetBy(dx: -0.01, dy: -0.01).contains($0) })
                else { throw PDFUnsupported("callout leader") }
                if width > 0 {
                    body += try path(leader, closed: false) + "S\n"
                    if end != "None" {
                        let wings = arrowWings(from: leader[1], to: leader[0], width: width)
                        guard wings.count == 2 else { throw PDFUnsupported("callout arrow") }
                        body += try "q [] 0 d " + paint(style.color)
                        body += try path([wings[0], leader[0], wings[1]], closed: end == "ClosedArrow")
                        body += end == "ClosedArrow" ? "B Q\n" : "S Q\n"
                    }
                }
            }
            if has(item, "C"), !tint.isEmpty {
                body += try paint(tint) + "\(pointString(frame.origin)) \(numberString(frame.width)) \(numberString(frame.height)) re f\n"
            }
            if width > 0 {
                let inset = frame.insetBy(dx: width / 2, dy: width / 2)
                body += try "\(pointString(inset.origin)) \(numberString(inset.width)) \(numberString(inset.height)) re S\n"
            }
            let inner = frame.insetBy(dx: width, dy: width)
            let sideways = !angle.isMultiple(of: 180)
            let w = sideways ? inner.height : inner.width, h = sideways ? inner.width : inner.height
            let transform = CGAffineTransform(translationX: inner.midX, y: inner.midY)
                .rotated(by: CGFloat(angle) * .pi / 180).scaledBy(x: 1, y: -1)
                .translatedBy(x: -w / 2, y: -h / 2)
            let appearance = try TextAppearance(text: text, box: CGRect(x: 0, y: 0, width: w, height: h),
                pageToUser: transform, requested: style.size == 0 ? 12 : style.size, shrink: true,
                alignment: alignment, multiline: true, families: [style.font, "Helvetica", "PingFang SC", "SF Arabic"])
            body += try "q \(pointString(inner.origin)) \(numberString(inner.width)) \(numberString(inner.height)) re W n\n"
            body += try paint(style.color) + appearance.paths + "\nQ\n"
        case "Square", "Circle", "Link":
            let previous = try pen == nil ? width : (PDFBorder.read(item)?.lineWidth ?? 1)
            let d = try has(item, "RD") ? numbers(list(item, "RD"), 4) : Array(repeating: previous / 2, count: 4)
            guard d.allSatisfy({ $0 >= 0 }), box.width > d[0] + d[2], box.height > d[1] + d[3] else {
                throw PDFUnsupported("shape inset")
            }
            var inset = CGRect(x: box.minX + d[0], y: box.minY + d[1],
                               width: box.width - d[0] - d[2], height: box.height - d[1] - d[3])
            if let shapePoints {
                guard shapePoints.count == 2 else { throw PDFUnsupported("shape corners") }
                inset = CGRect(origin: shapePoints[0], size: .zero).union(CGRect(origin: shapePoints[1], size: .zero))
                guard !inset.isEmpty else { throw PDFUnsupported("shape size") }
            }
            let border = try cloud.map { try PDFCloudBorder(rect: GraphicsCG.rect(inset), ellipse: kind == "Circle", width: cloudWidth, intensity: $0) }
            if pen != nil {
                let extent = try border.map { try GraphicsCG.rect($0.bounds) } ?? inset.insetBy(dx: -width / 2, dy: -width / 2)
                paintBox = shapePoints == nil && originalCloud == nil && cloud == nil ? box.union(extent) : extent
                borderInsets = [inset.minX - paintBox.minX, inset.minY - paintBox.minY,
                                paintBox.maxX - inset.maxX, paintBox.maxY - inset.maxY]
            }
            let outline: String
            if let border { outline = try border.path() }
            else if kind == "Circle" { outline = try ellipsePath(inset) }
            else { outline = try "\(pointString(inset.origin)) \(numberString(inset.width)) \(numberString(inset.height)) re" }
            body += try closedShape(outline, border.map { try GraphicsCG.rect($0.bounds) } ?? inset)
        case "Line", "PolyLine", "Polygon":
            let closed = kind == "Polygon"
            var vertices = try points(list(item, kind == "Line" ? "L" : "Vertices"), minimum: closed ? 3 : 2)
            if let shapePoints {
                guard shapePoints.count == vertices.count else { throw PDFUnsupported("vertex count") }
                vertices = shapePoints
                paintBox = .null
                for point in vertices { include(point, radius: width / 2) }
            }
            guard kind != "Line" || vertices.count == 2 else { throw PDFUnsupported("line endpoints") }
            if let cloud {
                let border = try PDFCloudBorder(vertices: vertices.map(GraphicsCG.point), width: cloudWidth, intensity: cloud)
                let extent = try GraphicsCG.rect(border.bounds)
                if pen != nil { paintBox = extent }
                body += try closedShape(border.path(), extent)
            } else if closed {
                let bounds = vertices.reduce(CGRect.null) { $0.union(CGRect(origin: $1, size: .zero)) }
                body += try closedShape(path(vertices, closed: true), bounds)
            } else {
                body += try path(vertices, closed: false) + (stroke ? "S" : "n")
            }
            if pen != nil || has(item, "LE"), stroke, !closed {
                let ends = try pen.map { ($0.start, $0.end) } ?? PDFLineStyle.read(item)
                let last = vertices.count - 1
                includeEnd(ends.0, from: vertices[1], tip: vertices[0])
                includeEnd(ends.1, from: vertices[last - 1], tip: vertices[last])
                body += "\n[] 0 d\n"
                body += try ends.0.appearance(from: vertices[1], tip: vertices[0], width: width, filled: !fill.isEmpty) + "\n"
                body += try ends.1.appearance(from: vertices[last - 1], tip: vertices[last], width: width, filled: !fill.isEmpty) + "\n"
            }
        case "Ink":
            var brush = try PDFPenStyle.read(item, width: width)
            if let tapered { brush.tip = tapered ? .fountain : .round }
            body += brush.cap + "\n"
            let ink = try require(list(item, "InkList"))
            let count = resourceCount(ink)
            guard (1...4096).contains(count) else { throw PDFUnsupported("ink strokes") }
            for i in 0..<count {
                var line: ResourceList?
                guard resourceArray(ink, i, &line) else { throw PDFUnsupported("ink stroke") }
                var vertices = try points(line, minimum: 1)
                if vertices.count == 1 { vertices.append(vertices[0]) }
                if stroke { body += try brush.stroke(vertices.map(GraphicsCG.point), index: i) }
            }
        case "Text":
            let icon = noteIcon ?? PDFTextAnnotationIconType(name: name(item, "Name") ?? "Note") ?? .note
            body += try paint(tint) + icon.appearance(in: box)
        case "Highlight", "Underline", "StrikeOut", "Squiggly", "Redact":
            let wave = kind == "Squiggly" ? try PDFUnderlineStyle.read(item) : nil
            let quads: [CGPoint]
            if kind == "Redact" && !has(item, "QuadPoints") {
                quads = [CGPoint(x: box.minX, y: box.maxY), CGPoint(x: box.maxX, y: box.maxY),
                         CGPoint(x: box.minX, y: box.minY), CGPoint(x: box.maxX, y: box.minY)]
            } else {
                quads = try points(list(item, "QuadPoints"), minimum: 4)
            }
            if kind == "Redact" { body += "1 w\n" }
            guard quads.count.isMultiple(of: 4), !tint.isEmpty else { throw PDFUnsupported("markup") }
            body += try paint(tint)
            for i in stride(from: 0, to: quads.count, by: 4) {
                let a = quads[i], b = quads[i + 1], c = quads[i + 2], d = quads[i + 3]
                // Readers use both perimeter order and paired, parallel edges.
                let paired = try PDFMarkupQuad.paired(GraphicsCG.point(a), GraphicsCG.point(b),
                                                       GraphicsCG.point(c), GraphicsCG.point(d))
                let lower = paired ? (c, d) : (a, b)
                let upper = paired ? (a, b) : (d, c)
                if kind == "Highlight" || kind == "Redact" {
                    body += try path([upper.0, upper.1, lower.1, lower.0], closed: true)
                } else if kind == "StrikeOut" {
                    func mid(_ p: CGPoint, _ q: CGPoint) -> CGPoint { CGPoint(x: (p.x + q.x) / 2, y: (p.y + q.y) / 2) }
                    body += try path([mid(upper.0, lower.0), mid(upper.1, lower.1)], closed: false)
                } else if kind == "Underline" {
                    body += try path([lower.0, lower.1], closed: false)
                } else if let wave {
                    body += try wave.path(GraphicsCG.point(a), GraphicsCG.point(b),
                                          GraphicsCG.point(c), GraphicsCG.point(d), remaining: &remaining)
                } else {
                    body += try squiggle(from: lower.0, to: lower.1, remaining: &remaining)
                }
            }
            body += kind == "Highlight" ? "f" : "S"
        default: throw PDFUnsupported("missing appearance for \(kind)")
        }
        rect = paintBox
        operations = Data((body + "\n").utf8)
    }
}
