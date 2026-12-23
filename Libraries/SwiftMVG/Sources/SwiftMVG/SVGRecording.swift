import CoreText
import Foundation

final class SVGRecording {
    let recorder: MVGRecorder
    let fonts = CoreTextFontProvider()
    private(set) var user: CGSize
    var images = [String: DisplayList]()
    var imagePixels = 0
    let reader: SVGReader
    let styles: SVGStyles
    private var active = Set<ObjectIdentifier>()
    private var visits = 0
    private var work = 0

    init(_ bounds: CGRect, user: CGSize, reader: SVGReader) throws {
        self.user = user
        self.reader = reader
        styles = try SVGStyles(reader.styles)
        recorder = try MVGRecorder(bounds: bounds, resources: fonts)
    }

    func charge(_ amount: Int) throws {
        work += amount
        guard work <= 32 << 20 else { throw MVGError.capacityExceeded }
    }

    func reference(_ raw: String?) throws -> SVGNode {
        guard let raw else { throw MVGError.invalidResource }
        let ref = raw.hasPrefix("url(") && raw.hasSuffix(")") ? String(raw.dropFirst(4).dropLast()) : raw
        guard ref.hasPrefix("#"), let node = reader.ids[String(ref.dropFirst())] else {
            throw MVGError.invalidResource
        }
        return node
    }

    func draw(_ node: SVGNode, parent: SVGAttributes = [:], instance: SVGAttributes? = nil) throws {
        try Task.checkCancellation()
        visits += 1
        guard visits <= 100_000, active.count < 96 else { throw MVGError.capacityExceeded }
        let identity = ObjectIdentifier(node)
        guard active.insert(identity).inserted else { throw MVGError.invalidResource }
        defer { active.remove(identity) }
        if ["defs", "style", "clipPath", "title", "desc", "metadata", "linearGradient", "radialGradient"].contains(node.name) {
            return
        }
        if node.name == "symbol", instance == nil { return }
        let a = node.attributes
        try charge(a.values.reduce(node.text.utf8.count) { $0 + $1.utf8.count })
        let s = try styles.resolve(node, parent: parent)
        if s["display"] == "none" { return }
        let opacity = try svgOpacity(s["opacity"])
        if opacity == 0 { return }
        try recorder.save()
        try recorder.concat(svgTransform(a["transform"]))
        if let raw = s["clip-path"], raw != "none" {
            let clip = try reference(raw)
            guard clip.name == "clipPath",
                  (clip.attributes["clipPathUnits"] ?? "userSpaceOnUse") == "userSpaceOnUse"
            else { throw MVGError.unsupportedFeature }
            let clipStyle = try styles.resolve(clip)
            guard (clipStyle["clip-path"] ?? "none") == "none" else { throw MVGError.unsupportedFeature }
            var visible: (SVGNode, SVGAttributes)?
            for child in clip.children where !["title", "desc", "metadata"].contains(child.name) {
                try charge(child.attributes.values.reduce(32) { $0 + $1.utf8.count })
                let style = try styles.resolve(child, parent: clipStyle)
                if style["display"] == "none" || style["visibility"] == "hidden" || style["visibility"] == "collapse" {
                    continue
                }
                guard visible == nil, (style["clip-path"] ?? "none") == "none" else {
                    throw MVGError.unsupportedFeature
                }
                visible = (child, style)
            }
            // An empty clipping region suppresses only the current subtree.
            guard let (child, style) = visible else {
                try recorder.restore()
                return
            }
            let matrix = try svgTransform(clip.attributes["transform"]).compose(svgTransform(child.attributes["transform"]))
            let geometry = try Geometry64(shape(child)).applying(matrix)
            try recorder.clip(geometry.path, rule: rule(style["clip-rule"]))
        }
        if opacity < 1 { try recorder.beginLayer(.init(opacity: opacity)) }
        switch node.name {
        case "svg", "symbol", "g", "a":
            let previous = user
            if (node.name == "svg" || node.name == "symbol") && active.count > 1 {
                let w = try svgLength(instance?["width"] ?? a["width"], user.width, user.width)
                let h = try svgLength(instance?["height"] ?? a["height"], user.height, user.height)
                guard w > 0, h > 0 else { throw MVGError.invalidGeometry }
                let viewport = CGRect(x: 0, y: 0, width: w, height: h)
                try recorder.concat(.init(translationX: svgLength(a["x"], user.width), y: svgLength(a["y"], user.height)))
                try recorder.clip(viewport.mvgPath, rule: .nonZero)
                let box = try svgViewBox(a["viewBox"]) ?? viewport
                try recorder.concat(svgMapping(box, viewport.size, a["preserveAspectRatio"]))
                user = box.size
            }
            for child in node.children { try draw(child, parent: s) }
            user = previous
        case "use":
            try recorder.concat(.init(translationX: svgLength(a["x"], user.width), y: svgLength(a["y"], user.height)))
            try draw(reference(a["href"] ?? a["xlink:href"]), parent: s, instance: a)
        default:
            guard node.children.allSatisfy({ ["title", "desc"].contains($0.name) }) else {
                throw MVGError.unsupportedFeature
            }
            if s["visibility"] != "hidden" && s["visibility"] != "collapse" {
                if node.name == "image" { try drawImage(a) }
                else if node.name == "text" { try text(node, s) }
                else { try paint(shape(node), s) }
            }
        }
        if opacity < 1 { try recorder.endLayer() }
        try recorder.restore()
    }

    private func rule(_ value: String?) throws -> FillRule {
        switch value ?? "nonzero" {
        case "evenodd": return .evenOdd
        case "nonzero": return .nonZero
        default: throw MVGError.invalidResource
        }
    }

    private func paint(_ path: Path64, _ s: SVGAttributes) throws {
        guard !path.isEmpty else { return }
        try charge(path.count * 32)
        let fill = s["fill"] ?? "black"
        if fill != "none" {
            try recorder.setFillOpacity(svgOpacity(s["fill-opacity"]))
            let rule = try rule(s["fill-rule"])
            if fill.hasPrefix("url(") {
                try gradient(reference(fill), path: path, rule: rule)
            } else {
                try recorder.fill(path, paint: .solid(svgColor(fill, current: s["color"])), rule: rule)
            }
        }
        guard let stroke = s["stroke"], stroke != "none" else { return }
        let width = try svgLength(s["stroke-width"], user.svgDiagonal, 1)
        if width == 0 { return }
        let joins: [String: Stroke.Join] = ["miter": .miter, "round": .round, "bevel": .bevel]
        let caps: [String: Stroke.Cap] = ["butt": .butt, "round": .round, "square": .square]
        guard let join = joins[s["stroke-linejoin"] ?? "miter"], let cap = caps[s["stroke-linecap"] ?? "butt"]
        else { throw MVGError.unsupportedFeature }
        let style = try Stroke64(width: width, join: join, startCap: cap, endCap: cap,
                                 miterLimit: svgLength(s["stroke-miterlimit"], 1, 4), dash: [], phase: 0)
        let opacity = try svgOpacity(s["stroke-opacity"])
        if stroke.hasPrefix("url(") {
            // Keep the border width in shape space. Transforming the stroke
            // directly into a nonuniform gradient space would distort it.
            try style.validate()
            let source = try Geometry64(path).cgPath
            let outline = source.copy(strokingWithWidth: width,
                                      lineCap: cap == .butt ? .butt : (cap == .round ? .round : .square),
                                      lineJoin: join == .miter ? .miter : (join == .round ? .round : .bevel),
                                      miterLimit: style.miterLimit)
            try recorder.setFillOpacity(opacity)
            try gradient(reference(stroke), path: outline.elements64, rule: .nonZero,
                         objectBounds: source.boundingBoxOfPath)
        } else {
            try recorder.setStrokeOpacity(opacity)
            try recorder.stroke(path, paint: .solid(svgColor(stroke, current: s["color"])), style: style)
        }
    }

    private func text(_ node: SVGNode, _ s: SVGAttributes) throws {
        let a = node.attributes
        let value = node.text.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
        let fill = s["fill"] ?? "black"
        guard (s["stroke"] ?? "none") == "none", a["dx"] == nil, a["dy"] == nil,
              a["rotate"] == nil, a["textLength"] == nil else { throw MVGError.unsupportedFeature }
        if value.isEmpty || fill == "none" { return }
        let size = try svgLength(s["font-size"], 16, 16)
        guard size > 0, size <= 16384 else { throw MVGError.invalidGeometry }
        let family = (s["font-family"] ?? "sans-serif").components(separatedBy: ",")[0]
            .trimmingCharacters(in: CharacterSet(charactersIn: " '\""))
        let generic = ["sans-serif": "Helvetica", "serif": "TimesNewRomanPSMT", "monospace": "Courier"]
        var font = CTFontCreateWithName((generic[family] ?? family) as CFString, size, nil)
        var traits: CTFontSymbolicTraits = []
        if s["font-weight"] == "bold" || (Int(s["font-weight"] ?? "") ?? 400) >= 600 { traits.insert(.traitBold) }
        if s["font-style"] == "italic" { traits.insert(.traitItalic) }
        if !traits.isEmpty {
            guard let styled = CTFontCreateCopyWithSymbolicTraits(font, size, nil, traits, traits)
            else { throw MVGError.unsupportedFeature }
            font = styled
        }
        let line = CTLineCreateWithAttributedString(NSAttributedString(string: value,
            attributes: [.init(kCTFontAttributeName as String): font]))
        let width = CTLineGetTypographicBounds(line, nil, nil, nil)
        let shift = s["text-anchor"] == "middle" ? width / 2 : (s["text-anchor"] == "end" ? width : 0)
        let x = try svgLength(a["x"], user.width) - shift, y = try svgLength(a["y"], user.height)
        let transform = Matrix64(a: 1, b: 0, c: 0, d: -1, tx: x, ty: y)
        let result = try fonts.makeLayoutAdapter().extract(line, lineToUser: transform)
        let color = try svgColor(fill, current: s["color"])
        try recorder.setFillOpacity(svgOpacity(s["fill-opacity"]))
        let lines = (s["text-decoration-line"] ?? s["text-decoration"] ?? "").split(whereSeparator: { $0.isWhitespace })
        var foreground = [CSSTextDecoration]()
        for decoration in lines {
            guard let style = CSSTextDecoration.Style(rawValue: s["text-decoration-style"] ?? "solid") else {
                throw MVGError.unsupportedFeature
            }
            let offset: CGFloat
            switch decoration {
            case "none": continue
            case "underline":
                offset = try svgLength(s["text-underline-offset"], size, -CTFontGetUnderlinePosition(font))
            case "overline": offset = -CTFontGetAscent(font)
            case "line-through": offset = -CTFontGetXHeight(font) / 2
            default: throw MVGError.unsupportedFeature
            }
            let thickness = try svgLength(s["text-decoration-thickness"], size, CTFontGetUnderlineThickness(font))
            let ink = try s["text-decoration-color"].map { try svgColor($0, current: s["color"]) } ?? color
            let mark = CSSTextDecoration(start: .init(x, y), end: .init(x + width, y), offset: offset,
                                         thickness: thickness, style: style, color: ink)
            if decoration == "line-through" { foreground.append(mark) }
            else { try recorder.drawCSSTextDecoration(mark) }
        }
        for run in result.shaped.runs { try recorder.drawGlyphs(run, paint: .solid(color)) }
        for mark in foreground { try recorder.drawCSSTextDecoration(mark) }
    }
}
