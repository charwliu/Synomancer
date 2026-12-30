import CoreGraphics
import Foundation
import GraphicsCore
import GraphicsCoreHB
import GraphicsCoreCG
import PDFObjectStore

/// Coordinates are in visible page space for edits and PDF user space for library snapshots.
public struct PDFTextBoxStyle: Sendable, Equatable {
    public enum Ending: String, Sendable { case none = "None", open = "OpenArrow", closed = "ClosedArrow" }
    public struct Ink: Sendable, Equatable {
        public let color: PDFInkColor
        public let alpha: CGFloat
        public init(_ color: PDFInkColor, alpha: CGFloat = 1) {
            self.color = color
            self.alpha = alpha
        }
        var components: [CGFloat] { [color.r, color.g, color.b, alpha] }
        var rgb: String { get throws { try components.dropLast().map(numberString).joined(separator: " ") } }
    }
    public let font: String
    public let size: CGFloat
    public let rotation: Int
    public let ink, paper, border: Ink
    public let points: [Point2D]
    public let ending: Ending
    public let width: CGFloat
    public let dash: [CGFloat]
    public let autoFit: Bool
    public let alignment: Int

    /// Adapter for existing platform editors. The stored points are always double precision.
    @_disfavoredOverload
    public init(font: String = "", size: CGFloat = 13, rotation: Int = 0,
                ink: Ink = Ink(.init(red: 0, green: 0, blue: 0)), paper: Ink? = nil,
                points: [CGPoint], ending: Ending = .open, border: Ink? = nil, width: CGFloat = 1.5,
                dash: [CGFloat] = [], autoFit: Bool = false, alignment: Int = 0) throws {
        try self.init(font: font, size: size, rotation: rotation, ink: ink, paper: paper,
                      points: points.map(GraphicsCG.point), ending: ending, border: border, width: width,
                      dash: dash, autoFit: autoFit, alignment: alignment)
    }

    public init(font: String = "", size: CGFloat = 13, rotation: Int = 0,
                ink: Ink = Ink(.init(red: 0, green: 0, blue: 0)), paper: Ink? = nil,
                points: [Point2D] = [], ending: Ending = .open, border: Ink? = nil, width: CGFloat = 1.5,
                dash: [CGFloat] = [], autoFit: Bool = false, alignment: Int = 0) throws {
        guard (0...2).contains(alignment), (4...144).contains(size), font.utf8.count <= 128, [0, 90, 180, 270].contains(rotation),
              [ink, paper, border].compactMap({ $0 }).flatMap(\.components).allSatisfy({ (0...1).contains($0) }),
              points.isEmpty || (!autoFit && (2...3).contains(points.count)),
              points.allSatisfy({ abs($0.x) < 1e7 && abs($0.y) < 1e7 }),
              (0...24).contains(width), dash.count <= 16, dash.allSatisfy({ (0.01...1000).contains($0) })
        else { throw PDFUnsupported("text box style") }
        self.font = font
        self.size = size
        self.rotation = rotation
        self.ink = ink
        self.paper = paper ?? Ink(.init(red: 0, green: 0, blue: 0), alpha: 0)
        self.border = border ?? ink
        self.points = points
        self.ending = ending
        self.width = points.isEmpty ? 0 : width
        self.dash = dash
        self.autoFit = autoFit
        self.alignment = alignment
    }

    var families: [String] { (font.isEmpty ? [] : [font]) + ["Helvetica", "PingFang SC", "SF Arabic"] }

    func fitting(_ text: String, anchor: CGRect, page: CGRect, topDown: Bool) throws -> CGRect {
        guard text.utf8.count <= 8192, !page.isEmpty else { throw PDFUnsupported("inline text") }
        let sideways = !rotation.isMultiple(of: 180)
        let available = sideways ? page.height : page.width
        let compact = anchor.width <= 24
        let limit = min(available, compact ? 360 : anchor.width)
        let sample = text.isEmpty ? " " : text
        let fonts = try HBSystemFonts.shared.fonts(for: sample, families: families)
        let range = try TextIndexMap(sample).range(0..<sample.utf8.count, in: .utf8)
        let request = try FontRequest(descriptor: FontDescriptor(families: families), size: size, style: .normal,
            language: nil, script: nil, features: FontFeatures([:]), orientation: .horizontal)
        let lines = try fonts.layout(range, request: request, extent: max(1, limit - 12))
        let w = compact ? min(limit, max(24, ceil(lines.map(\.advance).max() ?? 0) + 12)) : limit
        let h = min(sideways ? page.width : page.height,
                    max(24, ceil(lines.map { $0.origin.y + $0.descent }.max() ?? size) + 12))
        let width = sideways ? h : w, height = sideways ? w : h
        let y = topDown ? anchor.minY : anchor.maxY - height
        return CGRect(x: min(max(anchor.minX, page.minX), page.maxX - width),
                      y: min(max(y, page.minY), page.maxY - height), width: width, height: height)
    }
}

struct StyledText {
    let bounds: CGRect
    let attributes, body, states: String
    let background: String

    enum DefaultStyle: Sendable {
        case automatic
        case explicit(String?)

        func resolve(_ style: PDFTextBoxStyle) throws -> String? {
            if case .explicit(let css) = self { return css }
            let unsafe = CharacterSet(charactersIn: "';\\").union(.controlCharacters)
            guard !style.font.isEmpty, style.font.rangeOfCharacter(from: unsafe) == nil else { return nil }
            return try "font-family: '\(style.font)'; font-size: \(numberString(style.size))pt"
        }
    }

    static func calloutGeometry(_ box: Rect2D, points: [Point2D], width: Double,
                                ending: PDFTextBoxStyle.Ending) -> (Rect2D, [Point2D]) {
        guard points.count >= 2 else { return (box, []) }
        let tip = points[0], dx = points[1].x - tip.x, dy = points[1].y - tip.y
        let length = hypot(dx, dy)
        var head = [Point2D]()
        if ending != .none, length > 0.01 {
            let scale = min(length, max(5, width * 3.5)) / length
            head = [-0.45, 0.45].map { side in
                Point2D(x: tip.x + scale * (dx - dy * side), y: tip.y + scale * (dy + dx * side))
            }
        }
        var x = box.origin.x, y = box.origin.y
        var right = x + box.size.width, top = y + box.size.height
        for p in points + head {
            x = min(x, p.x)
            y = min(y, p.y)
            right = max(right, p.x)
            top = max(top, p.y)
        }
        let pad = width / 2 + 1
        return (Rect2D(origin: .init(x: x - pad, y: y - pad),
                       size: .init(width: right - x + 2 * pad, height: top - y + 2 * pad)), head)
    }

    init(_ text: String, frame: CGRect, style: PDFTextBoxStyle, map: CGAffineTransform,
         existing: CGRect? = nil, opacity: CGFloat = 1, defaultAppearance: String? = nil,
         defaultStyle: DefaultStyle = .automatic) throws {
        let box = frame.applying(map)
        let points = try style.points.map { try GraphicsCG.point($0).applying(map) }
        let angle = (style.rotation + Int((atan2(map.b, map.a) * 2 / .pi).rounded()) * 90 + 360) % 360
        let ink = style.ink, paper = style.paper, border = style.border
        let width = style.width
        guard !box.isEmpty, !box.isInfinite, text.utf8.count <= 8192 else { throw PDFUnsupported("text frame") }
        func array(_ values: [CGFloat]) throws -> String {
            try "[" + values.map(numberString).joined(separator: " ") + "]"
        }
        func paintAlpha(_ value: CGFloat) throws -> String {
            let token = try numberString(value * opacity)
            return "<< /ca \(token) /CA \(token) >>"
        }
        let rect = try "\(pointString(box.origin)) \(numberString(box.width)) \(numberString(box.height)) re"
        let rgb = try ink.rgb
        let fontSize = try numberString(style.size)
        background = paper.alpha > 0 ? try paper.rgb : ""
        states = try "/Ink \(paintAlpha(ink.alpha)) /Paper \(paintAlpha(paper.alpha)) /Edge \(paintAlpha(border.alpha))"
        var fields = try "/SynomancerTextStyle \(array([style.size] + ink.components + paper.components + border.components + [width]))"
        fields += try " /SynomancerFont \(stringToken(style.font)) /Rotate \(angle) /DA "
        if let defaultAppearance {
            fields += "<" + defaultAppearance.utf8.map { String(format: "%02X", $0) }.joined() + ">"
        } else {
            fields += "(/Helv \(fontSize) Tf \(rgb) rg)"
        }
        fields += " /Q \(style.alignment)"
        if let css = try defaultStyle.resolve(style) {
            fields += try " /DS \(stringToken(css))"
        }
        var output = paper.alpha > 0 ? "q /Paper gs \(background) rg \(rect) f Q\n" : ""
        if points.isEmpty {
            bounds = box
            fields += " /BS << /W 0 >>"
        } else {
            let tip = points[0]
            let (outer, wings) = try Self.calloutGeometry(GraphicsCG.rect(box), points: points.map(GraphicsCG.point),
                                                          width: width, ending: style.ending)
            let head = try wings.map(GraphicsCG.point)
            bounds = try existing ?? GraphicsCG.rect(outer)
            let rd = [box.minX - bounds.minX, box.minY - bounds.minY, bounds.maxX - box.maxX, bounds.maxY - box.maxY]
            let dash = try array(style.dash)
            let dashed = style.dash.isEmpty ? "" : " /S /D /D \(dash)"
            fields += try " /IT /FreeTextCallout /CL \(array(points.flatMap { [$0.x, $0.y] })) /RD \(array(rd))"
            fields += try " /LE /\(style.ending.rawValue) /BS << /W \(numberString(width))\(dashed) >>"
            fields += try " /SynomancerBorderColor \(array(border.components))"
            let edge = try border.rgb
            output += try "q /Edge gs \(edge) RG \(edge) rg \(numberString(max(0.5, width))) w 1 j \(dash) 0 d "
            output += try pointString(tip) + " m "
            for point in points.dropFirst() { output += try pointString(point) + " l " }
            output += "S "
            if width > 0 { output += "\(rect) S " }
            if !head.isEmpty {
                output += try "[] 0 d \(pointString(head[0])) m \(pointString(tip)) l \(pointString(head[1])) l "
                output += style.ending == .closed ? "h B " : "S "
            }
            output += "Q\n"
        }
        let sideways = !angle.isMultiple(of: 180)
        let w = sideways ? box.height : box.width, h = sideways ? box.width : box.height
        let transform = CGAffineTransform(translationX: box.midX, y: box.midY)
            .rotated(by: CGFloat(angle) * .pi / 180).scaledBy(x: 1, y: -1)
            .translatedBy(x: -w / 2, y: -h / 2)
        let inset = points.isEmpty ? min(3, max(0, (w - 6) / 2)) : width / 2
        let area = CGRect(x: inset, y: width / 2, width: w - 2 * inset, height: h - width)
        let layout = try TextAppearance(text: text, box: area, pageToUser: transform, requested: style.size,
                                        shrink: true, alignment: style.alignment, multiline: true, measure: true,
                                        flexibleVerticalPadding: true, families: style.families)
        let center = layout.inkBounds
        let dx = !center.isEmpty && sideways ? box.midX - center.midX : 0
        let dy = !center.isEmpty && !sideways ? box.midY - center.midY : 0
        output += try "q \(rect) W n /Ink gs \(rgb) rg 1 0 0 1 \(numberString(dx)) \(numberString(dy)) cm\n"
        body = output + layout.paths + "Q\n"
        attributes = fields
    }

    init(_ entry: Dict, text: String) throws {
        let (frame, style, outer) = try Self.read(entry)
        try self.init(text, frame: frame, style: style, map: .identity, existing: outer)
    }

    static func read(_ entry: Dict, pageMap: CGAffineTransform = .identity) throws -> (CGRect, PDFTextBoxStyle, CGRect) {
        let values: [Double]
        let font: String
        let alignment: Int
        if has(entry, "SynomancerTextStyle") {
            alignment = try has(entry, "Q") ? integer(entry, "Q") : 0
            values = try numbers(list(entry, "SynomancerTextStyle"), 14)
            font = string(entry, "SynomancerFont", limit: 512) ?? ""
        } else {
            // Older authoring versions wrote standard DA/CL and a separate border tint.
            guard has(entry, "DA") || has(entry, "DS") else { throw PDFUnsupported("text style") }
            // Some producers explicitly serialize the default zero insets.
            if !has(entry, "CL"), has(entry, "RD") {
                let insets = try numbers(list(entry, "RD"), 4)
                guard insets.allSatisfy({ $0 == 0 }) else { throw PDFUnsupported("text margins") }
            }
            let info = try GeneratedAppearance.freeTextStyle(.borrowed(entry))
            alignment = info.alignment
            font = info.font
            let legacy = has(entry, "SynomancerText")
            let color = try PDFInkColor.read(entry, key: "C")
            var ink = info.color
            if ink.count == 1 { ink = Array(repeating: ink[0], count: 3) }
            if legacy, let color { ink = [color.r, color.g, color.b] }
            guard ink.count == 3 else { throw PDFUnsupported("text color") }
            var paper = [0.0, 0, 0, 0]
            if !legacy, let color { paper = [color.r, color.g, color.b, 1] }
            let stroke = try has(entry, "SynomancerBorderColor")
                ? numbers(list(entry, "SynomancerBorderColor"), 4) : ink + [1]
            var width: CGFloat = has(entry, "CL") ? 1 : 0
            if let bs = dict(entry, "BS"), has(bs, "W") {
                guard CGPDFDictionaryGetNumber(bs, "W", &width) else { throw PDFUnsupported("text border") }
            }
            guard has(entry, "CL") || width == 0 else { throw PDFUnsupported("bordered text box") }
            var fields = [info.size]
            fields.append(contentsOf: ink)
            fields.append(1)
            fields.append(contentsOf: paper)
            fields.append(contentsOf: stroke)
            fields.append(Double(width))
            values = fields
        }
        func ink(_ n: Int) -> PDFTextBoxStyle.Ink {
            .init(.init(red: values[n], green: values[n + 1], blue: values[n + 2]), alpha: values[n + 3])
        }
        let rect = try numbers(list(entry, "Rect"), 4)
        let outer = CGRect(x: rect[0], y: rect[1], width: rect[2] - rect[0], height: rect[3] - rect[1])
        guard !outer.isEmpty else { throw PDFUnsupported("text bounds") }
        var frame = outer
        var points = [CGPoint](), dash = [CGFloat]()
        var ending = PDFTextBoxStyle.Ending.none
        if has(entry, "CL") {
            let cl = try require(list(entry, "CL"))
            let count = CGPDFArrayGetCount(cl)
            guard [4, 6].contains(count), let end = PDFTextBoxStyle.Ending(rawValue: name(entry, "LE") ?? "") else {
                throw PDFUnsupported("callout style")
            }
            ending = end
            for i in stride(from: 0, to: count, by: 2) {
                points.append(try CGPoint(x: number(cl, i), y: number(cl, i + 1)))
            }
            let rd = try numbers(list(entry, "RD"), 4)
            guard rd.allSatisfy({ $0 >= 0 }), rd[0] + rd[2] < outer.width, rd[1] + rd[3] < outer.height else {
                throw PDFUnsupported("callout margins")
            }
            frame = CGRect(x: outer.minX + rd[0], y: outer.minY + rd[1],
                           width: outer.width - rd[0] - rd[2], height: outer.height - rd[1] - rd[3])
            if let bs = dict(entry, "BS"), let d = list(bs, "D") {
                guard CGPDFArrayGetCount(d) <= 16 else { throw PDFUnsupported("callout dash") }
                dash = try numbers(d, CGPDFArrayGetCount(d)).map { CGFloat($0) }
            }
        }
        let inverse = pageMap.inverted()
        let turn = Int((atan2(inverse.b, inverse.a) * 2 / .pi).rounded()) * 90
        let angle = try has(entry, "Rotate") ? integer(entry, "Rotate") : 0
        guard [0, 90, 180, 270].contains(angle) else { throw PDFUnsupported("rotation") }
        let style = try PDFTextBoxStyle(font: font,
            size: values[0], rotation: (angle - turn + 360) % 360, ink: ink(1), paper: ink(5),
            points: points.map { $0.applying(pageMap) }, ending: ending, border: ink(9), width: values[13], dash: dash, alignment: alignment)
        return (frame.applying(pageMap), style, outer)
    }
}
