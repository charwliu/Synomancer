import CoreText
import Foundation

/// Geometry uses the publication's top-left coordinate system until the page is drawn.
struct ReaderEPUBFixedPage {
    private static let svgInheritedStyles: Set<String> = ["fill", "stroke", "stroke-width", "fill-rule", "color",
        "fill-opacity", "text-anchor", "direction", "dominant-baseline"]
    private static let svgCoordinates = ["x", "y", "dx", "dy"]

    enum Content {
        case text(Range<Int>, CGRect)
        case positionedText(PositionedText)
        case image(ReaderEPUBReference, CGRect)
        case positionedImage(PositionedImage)
        case imageAlternative(ImageAlternative)
        case fill(CGColor, CGRect)
        case vector(CGPath, fill: CGColor?, stroke: CGColor?, width: CGFloat, evenOdd: Bool)

        func contains(_ point: CGPoint) -> Bool {
            switch self {
            case .text, .positionedText, .fill: return false
            case .image(_, let rect): return rect.contains(point)
            case .positionedImage(let image):
                let local = point.applying(image.transform.inverted())
                return image.rect.contains(local) && image.clip?.contains(local) != false
            case .imageAlternative(let alternative):
                return CGRect(origin: .zero, size: alternative.size).contains(point.applying(alternative.transform.inverted()))
            case .vector(let path, let fill, let stroke, let width, let evenOdd):
                if fill != nil, path.contains(point, using: evenOdd ? .evenOdd : .winding) { return true }
                if stroke != nil, width > 0 {
                    return path.copy(strokingWithWidth: width, lineCap: .butt, lineJoin: .miter, miterLimit: 4).contains(point)
                }
                return false
            }
        }
    }

    struct PositionedText {
        let line: CTLine
        var baseline: CGPoint
        let transform: CGAffineTransform
    }

    struct PositionedImage {
        let reference: ReaderEPUBReference
        let rect: CGRect
        let transform: CGAffineTransform
        let clip: CGRect?
    }

    struct ImageAlternative {
        let frame: CTFrame
        let size: CGSize
        let transform: CGAffineTransform
        let label: String
        let sourceOffset: Int
        let sourcePath: [Int]
        let alreadyInSource: Bool
    }

    struct Layer {
        let content: Content
        let clip: CGRect
        let link: ReaderEPUBChapter.Link?

        var graphicBounds: CGRect {
            let bounds: CGRect
            switch content {
            case .text, .positionedText: return .null
            case .fill(_, let rect), .image(_, let rect): bounds = rect
            case .positionedImage(let image):
                bounds = (image.clip.map { image.rect.intersection($0) } ?? image.rect).applying(image.transform)
            case .imageAlternative(let alternative):
                bounds = CGRect(origin: .zero, size: alternative.size).applying(alternative.transform)
            case let .vector(path, fill, stroke, width, _):
                let filled = fill == nil ? CGRect.null : path.boundingBoxOfPath
                let stroked = if stroke != nil && width > 0 {
                    path.copy(strokingWithWidth: width, lineCap: .butt, lineJoin: .miter, miterLimit: 4).boundingBoxOfPath
                } else { CGRect.null }
                bounds = filled.union(stroked)
            }
            return bounds.intersection(clip)
        }
    }

    let size: CGSize
    let layers: [Layer]
    let graphicAnchors: [[Int]: CGRect]

    init(chapter: ReaderEPUBChapter, css: ReaderEPUBCSS, text: NSAttributedString, viewport: CGSize,
         layoutRange: @escaping (Range<Int>) -> Range<Int>,
         alternativeText: @escaping (String, Int) -> NSAttributedString,
         imageSize: @escaping (ReaderEPUBReference) -> CGSize?) throws {
        guard let size = Self.dimensions(chapter, viewport: viewport) else { throw ReaderEPUBError.invalidPackage }
        self.size = size
        let sheet = CGRect(origin: .zero, size: size)
        let root = chapter.elements.first
        let children = Dictionary(grouping: chapter.elements.dropFirst()) { Array($0.path.dropLast()) }
        let composer = Composer(css: css, text: text, source: chapter.text.string as NSString, children: children, size: size)
        var anchors: [[Int]: CGRect] = [:]
        let resources = Resources(layoutRange: layoutRange, imageSize: imageSize, alternativeText: alternativeText,
                                  recordGraphicAnchor: { path, bounds in anchors[path] = bounds })
        if let root, root.name == "svg" {
            layers = try composer.svg(root, in: sheet, clip: sheet, link: nil, resources: resources)
        } else if let root {
            layers = try composer.box(root, flow: sheet, containing: sheet, clip: sheet, link: nil, resources: resources).layers
        } else { layers = [] }
        graphicAnchors = anchors
    }

    static func isGraphicFragment(_ element: ReaderEPUBChapter.Element) -> Bool {
        if element.name == "img" { return true }
        guard element.namespace == ReaderEPUBMarkup.svgNamespace || element.name == "svg" else { return false }
        switch element.name {
        case "image", "rect", "circle", "ellipse", "line", "polyline", "polygon", "path": return true
        case "svg", "g", "a": return element.range.isEmpty
        default: return false
        }
    }

    func accessibilityText(sourceLength: Int, sourceText: (Range<Int>) -> String) -> String {
        let alternatives = layers.compactMap { layer -> ImageAlternative? in
            if case .imageAlternative(let alternative) = layer.content, !alternative.alreadyInSource { return alternative }
            return nil
        }.sorted { first, second in
            if first.sourceOffset != second.sourceOffset { return first.sourceOffset < second.sourceOffset }
            return first.sourcePath.lexicographicallyPrecedes(second.sourcePath)
        }
        guard !alternatives.isEmpty else { return sourceText(0..<sourceLength) }
        var offset = 0
        var parts: [String] = []
        for alternative in alternatives {
            if offset < alternative.sourceOffset {
                parts.append(sourceText(offset..<alternative.sourceOffset))
            }
            parts.append(alternative.label)
            offset = alternative.sourceOffset
        }
        if offset < sourceLength { parts.append(sourceText(offset..<sourceLength)) }
        return parts.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }.joined(separator: "\n")
    }

    static func dimensions(_ chapter: ReaderEPUBChapter, viewport: CGSize) -> CGSize? {
        if let root = chapter.elements.first, root.name == "svg" {
            let box = viewBox(root)
            func authoredLength(_ attribute: String) -> CGFloat? {
                guard let value = root.attributes[attribute], !value.hasSuffix("%"),
                      let size = length(value), size > 0 else { return nil }
                return size
            }
            let width = authoredLength("width")
            let height = authoredLength("height")
            if let width, let height { return CGSize(width: width, height: height) }
            if let box {
                let scale = width.map { $0 / box.width } ?? height.map { $0 / box.height } ?? 1
                let size = CGSize(width: box.width * scale, height: box.height * scale)
                guard size.width <= 32_768, size.height <= 32_768 else { return nil }
                return size
            }
        }
        guard let viewportMeta = chapter.viewport else { return nil }
        var width: CGFloat?
        var height: CGFloat?
        for token in viewportMeta.split(whereSeparator: { $0 == "," || $0 == ";" }) {
            let pair = token.split(separator: "=", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
            guard pair.count == 2 else { continue }
            switch pair[0] {
            case "width" where width == nil:
                width = pair[1] == "device-width" ? viewport.width : Double(pair[1]).map { CGFloat($0) }
            case "height" where height == nil:
                height = pair[1] == "device-height" ? viewport.height : Double(pair[1]).map { CGFloat($0) }
            default: break
            }
        }
        guard let width, let height, width > 0, width <= 32_768, height > 0, height <= 32_768 else { return nil }
        return CGSize(width: width, height: height)
    }

    static func supports(_ chapter: ReaderEPUBChapter, css: ReaderEPUBCSS) -> Bool {
        guard dimensions(chapter, viewport: CGSize(width: 1024, height: 768)) != nil else { return false }
        let svgElements: Set<String> = ["svg", "g", "a", "image", "rect", "circle", "ellipse", "line", "polygon", "polyline",
                                       "path", "title", "desc", "metadata", "text", "tspan"]
        var svgStyles: [[Int]: [String: String]] = [:]
        var svgTextPaths = Set<[Int]>()
        return chapter.elements.allSatisfy { element in
            let style = css.declarations(for: element)
            if element.namespace == ReaderEPUBMarkup.svgNamespace || element.name == "svg" {
                guard svgElements.contains(element.name) else { return false }
                if element.name == "path", let data = element.attributes["d"], path(data) == nil { return false }
                if let transform = element.attributes["transform"], affine(transform) == nil { return false }
                let parent = Array(element.path.dropLast())
                let properties = svgProperties(element, css: style, inherited: svgStyles[parent] ?? [:])
                svgStyles[element.path] = properties.filter { svgInheritedStyles.contains($0.key) }
                if element.name == "text" || svgTextPaths.contains(parent) {
                    guard supportsSVGText(element, properties: properties) else { return false }
                    svgTextPaths.insert(element.path)
                } else if element.name == "tspan" {
                    return false
                }
                if ["clip-path", "filter", "opacity"].contains(where: {
                    let value = element.attributes[$0]
                    return value != nil && value != "none" && !($0 == "opacity" && value == "1")
                }) { return false }
            }
            if ["table", "math", "canvas"].contains(element.name) { return false }
            if ["writing-mode", "-epub-writing-mode", "-webkit-writing-mode"].contains(where: {
                style[$0].map { !["horizontal-tb", "lr-tb"].contains($0) } == true
            }) { return false }
            if let display = style["display"], !["none", "block", "inline", "inline-block"].contains(display) { return false }
            if let position = style["position"], !["static", "absolute", "relative"].contains(position) { return false }
            return ["transform", "float", "clip-path", "filter", "opacity"].allSatisfy { key in
                style[key] == nil || style[key] == "none" || (key == "opacity" && style[key] == "1")
            }
        }
    }

    private static func svgProperties(_ element: ReaderEPUBChapter.Element, css: [String: String],
                                      inherited: [String: String]) -> [String: String] {
        inherited.merging(element.attributes) { _, new in new }.merging(css) { _, new in new }
    }

    private static func supportsSVGText(_ element: ReaderEPUBChapter.Element, properties: [String: String]) -> Bool {
        guard ["text", "tspan", "a"].contains(element.name),
              element.name == "text" || (element.attributes["transform"] == nil && properties["display"] != "none"
                                       && properties["visibility"] != "hidden"),
              ["textLength", "textlength", "lengthAdjust", "lengthadjust", "rotate", "inline-size", "shape-inside",
               "shape-subtract", "white-space"].allSatisfy({ properties[$0] == nil }),
              svgCoordinates.allSatisfy({ properties[$0].map { length($0, relative: 1) != nil } ?? true }),
              properties["stroke"].map({ $0 == "none" }) ?? true,
              properties["fill-opacity"].map({ Double($0) == 1 }) ?? true,
              properties["dominant-baseline"].map({ ["auto", "alphabetic"].contains($0) }) ?? true,
              properties["alignment-baseline"].map({ ["auto", "baseline", "alphabetic"].contains($0) }) ?? true,
              properties["baseline-shift"].map({ ["baseline", "0", "0px"].contains($0) }) ?? true,
              properties["text-anchor"].map({ ["start", "middle", "end"].contains($0) }) ?? true else { return false }
        let fill = properties["fill"] ?? "black"
        return fill == "none" || color(fill == "currentColor" ? properties["color"] ?? "black" : fill) != nil
    }

    static func color(_ value: String?) -> CGColor? {
        guard let raw = value?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() else { return nil }
        let named = ["black": "000000", "white": "ffffff", "red": "ff0000", "green": "008000", "blue": "0000ff",
                     "yellow": "ffff00", "gray": "808080", "grey": "808080", "orange": "ffa500", "purple": "800080"]
        if raw == "transparent" { return CGColor(gray: 0, alpha: 0) }
        if raw.hasPrefix("rgb"), let open = raw.firstIndex(of: "("), raw.hasSuffix(")") {
            let parts = raw[raw.index(after: open)..<raw.index(before: raw.endIndex)].split(separator: ",")
            guard (3...4).contains(parts.count) else { return nil }
            let values = parts.enumerated().compactMap { index, part -> CGFloat? in
                let token = part.trimmingCharacters(in: .whitespaces)
                let percent = token.hasSuffix("%")
                let value = percent ? String(token.dropLast()) : token
                return length(value).map { min(1, max(0, $0 / (percent ? 100 : index == 3 ? 1 : 255))) }
            }
            guard values.count == parts.count else { return nil }
            return CGColor(srgbRed: values[0], green: values[1], blue: values[2], alpha: values.count == 4 ? values[3] : 1)
        }
        guard var digits = raw.hasPrefix("#") ? String(raw.dropFirst()) : named[raw] else { return nil }
        if digits.count == 3 || digits.count == 4 { digits = digits.map { "\($0)\($0)" }.joined() }
        guard digits.count == 6 || digits.count == 8, let bits = UInt32(digits, radix: 16) else { return nil }
        let rgba = digits.count == 6 ? (bits << 8) | 255 : bits
        func channel(_ shift: Int) -> CGFloat { CGFloat((rgba >> shift) & 255) / 255 }
        return CGColor(srgbRed: channel(24), green: channel(16), blue: channel(8), alpha: channel(0))
    }

    static func length(_ source: String?, relative: CGFloat = 0, em: CGFloat = 16) -> CGFloat? {
        guard let source else { return nil }
        let value = source.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let units: [(String, CGFloat)] = [("rem", 16), ("em", em), ("px", 1), ("pt", 4.0 / 3), ("%", relative / 100)]
        let unit = units.first { value.hasSuffix($0.0) }
        guard let number = Double(value.dropLast(unit?.0.count ?? 0)) else { return nil }
        let result = CGFloat(number) * (unit?.1 ?? 1)
        return result.isFinite && abs(result) <= 32_768 ? result : nil
    }

    private static func numbers(_ source: String) -> [CGFloat] {
        source.split(whereSeparator: { $0.isWhitespace || $0 == "," }).compactMap { length(String($0)) }
    }

    private static func viewBox(_ element: ReaderEPUBChapter.Element) -> CGRect? {
        let values = numbers(element.attributes["viewBox"] ?? element.attributes["viewbox"] ?? "")
        guard values.count == 4, values[2] > 0, values[3] > 0 else { return nil }
        return CGRect(x: values[0], y: values[1], width: values[2], height: values[3])
    }

    private static func fitSVG(_ source: CGSize, into rect: CGRect, attributes: [String: String]) -> CGRect {
        let value = attributes["preserveAspectRatio"] ?? attributes["preserveaspectratio"] ?? ""
        let tokens = value.split(whereSeparator: \.isWhitespace).drop(while: { $0 == "defer" })
        let alignment = tokens.first ?? "xMidYMid"
        if alignment == "none" { return rect }
        let ratios = (rect.width / source.width, rect.height / source.height)
        let scale = tokens.dropFirst().first == "slice" ? max(ratios.0, ratios.1) : min(ratios.0, ratios.1)
        let size = CGSize(width: source.width * scale, height: source.height * scale)
        let x: CGFloat = alignment.hasPrefix("xMin") ? 0 : alignment.hasPrefix("xMax") ? 1 : 0.5
        let y: CGFloat = alignment.hasSuffix("YMin") ? 0 : alignment.hasSuffix("YMax") ? 1 : 0.5
        return CGRect(x: rect.minX + (rect.width - size.width) * x, y: rect.minY + (rect.height - size.height) * y,
                      width: size.width, height: size.height)
    }

    private struct Resources {
        let layoutRange: (Range<Int>) -> Range<Int>
        let imageSize: (ReaderEPUBReference) -> CGSize?
        let alternativeText: (String, Int) -> NSAttributedString
        let recordGraphicAnchor: ([Int], CGRect) -> Void

        func recordGraphicAnchor(for element: ReaderEPUBChapter.Element, layers: [Layer]) {
            guard element.id != nil else { return }
            let bounds = layers.lazy.map(\.graphicBounds).filter { !$0.isEmpty }.reduce(CGRect.null) { $0.union($1) }
            guard !bounds.isEmpty else { return }
            recordGraphicAnchor(element.path, bounds)
        }
    }

    private struct Composer {
        let css: ReaderEPUBCSS
        let text: NSAttributedString
        let source: NSString
        let children: [[Int]: [ReaderEPUBChapter.Element]]
        let size: CGSize
        let setter: CTFramesetter

        init(css: ReaderEPUBCSS, text: NSAttributedString, source: NSString, children: [[Int]: [ReaderEPUBChapter.Element]],
             size: CGSize) {
            self.css = css
            self.text = text
            self.source = source
            self.children = children
            self.size = size
            setter = CTFramesetterCreateWithAttributedString(text)
        }

        private func ownsBox(_ element: ReaderEPUBChapter.Element) -> Bool {
            if ["address", "article", "aside", "blockquote", "dd", "div", "dl", "dt", "figcaption", "figure",
                "footer", "h1", "h2", "h3", "h4", "h5", "h6", "header", "hr", "img", "li", "main", "nav",
                "ol", "p", "pre", "section", "svg", "ul", "body"].contains(element.name) { return true }
            let style = css.declarations(for: element)
            if style["position"] == "absolute" || style["position"] == "relative" || style["display"] == "block"
                || style["display"] == "none" || style["visibility"] == "hidden" { return true }
            return children[element.path, default: []].contains(where: ownsBox)
        }

        func box(_ element: ReaderEPUBChapter.Element, flow: CGRect, containing: CGRect, clip: CGRect,
                 link inherited: ReaderEPUBChapter.Link?, resources: Resources) throws -> (height: CGFloat, layers: [Layer]) {
            try Task.checkCancellation()
            let style = css.declarations(for: element)
            guard style["display"] != "none", style["visibility"] != "hidden" else { return (0, []) }
            let absolute = style["position"] == "absolute"
            let relative = style["position"] == "relative"
            let base = absolute ? containing : flow
            let link = element.link ?? inherited
            let em: CGFloat
            let start = resources.layoutRange(element.range).lowerBound
            if start < text.length,
               let value = text.attribute(.init(kCTFontAttributeName as String), at: start, effectiveRange: nil) {
                em = CTFontGetSize(value as! CTFont)
            } else { em = 16 }
            let margin = edges("margin", style: style, width: base.width, em: em)
            let padding = edges("padding", style: style, width: base.width, em: em)
            let left = length(style["left"], relative: base.width, em: em)
            let right = length(style["right"], relative: base.width, em: em)
            let top = length(style["top"], relative: base.height, em: em)
            let bottom = length(style["bottom"], relative: base.height, em: em)
            let intrinsic = element.image.flatMap(resources.imageSize) ?? (element.name == "svg" ? viewBox(element)?.size : nil)
            let alternative = element.name == "img" && intrinsic == nil
                ? element.attributes["alt"].flatMap(Self.normalizedLabel).map { resources.alternativeText($0, element.range.lowerBound) }
                : nil
            let width = length(style["width"] ?? element.attributes["width"], relative: base.width, em: em)
            let height = length(style["height"] ?? element.attributes["height"], relative: base.height, em: em)
            let insetWidth = padding.left + padding.right
            let insetHeight = padding.top + padding.bottom
            let borderBox = style["box-sizing"] == "border-box"
            let maxWidth = max(0, base.width - (left ?? 0) - (right ?? 0) - margin.left - margin.right)
            let measuredWidth = width ?? intrinsic.map { natural in height.map { $0 * natural.width / natural.height } ?? natural.width }
                ?? maxWidth
            let outerWidth = max(0, measuredWidth + (width != nil && !borderBox ? insetWidth : 0))
            let widthForText = max(0, outerWidth - insetWidth)
            let inferredHeight = intrinsic.map { widthForText * $0.height / $0.width }
            let alternativeHeight = alternative.map { value in
                let setter = CTFramesetterCreateWithAttributedString(value)
                let measured = CTFramesetterSuggestFrameSizeWithConstraints(setter, CFRange(), nil,
                    CGSize(width: widthForText, height: CGFloat.greatestFiniteMagnitude), nil)
                return ceil(measured.height) + insetHeight
            }
            let requiredHeight = height.map { max(0, $0 + (borderBox ? 0 : insetHeight)) }
                ?? inferredHeight.map { $0 + insetHeight }
                ?? (absolute && top != nil && bottom != nil
                    ? max(0, base.height - (top ?? 0) - (bottom ?? 0) - margin.top - margin.bottom) : nil)
                ?? alternativeHeight
            let x = base.minX + margin.left + (absolute ? (left ?? right.map { base.width - outerWidth - $0 - margin.left - margin.right } ?? 0)
                : relative ? (left ?? -(right ?? 0)) : 0)
            let y = base.minY + margin.top + (absolute ? (top ?? bottom.map { base.height - (requiredHeight ?? 0) - $0 - margin.top - margin.bottom } ?? 0)
                : relative ? (top ?? -(bottom ?? 0)) : 0)
            let availableHeight = max(0, requiredHeight ?? max(base.maxY - y, size.height))
            let frame = CGRect(x: x, y: y, width: outerWidth, height: availableHeight)
            let contentFrame = CGRect(x: x + padding.left, y: y + padding.top, width: widthForText,
                                      height: max(0, availableHeight - insetHeight))
            let drawingClip = style["overflow"] == "hidden" ? clip.intersection(frame) : clip
            guard !drawingClip.isEmpty else { return (0, []) }
            var contents: [Layer] = []
            var flowHeight: CGFloat = 0
            if let reference = element.image, intrinsic != nil {
                contents.append(Layer(content: .image(reference, contentFrame), clip: drawingClip, link: link))
                flowHeight = contentFrame.height
            } else if let alternative {
                if let layer = Self.alternativeLayer(alternative, element: element, rect: contentFrame, clip: drawingClip, link: link) {
                    contents.append(layer)
                    flowHeight = contentFrame.height
                }
            } else if element.name == "svg" {
                contents = try svg(element, in: contentFrame, clip: drawingClip, link: link, resources: resources)
                flowHeight = contentFrame.height
            } else {
                let nextContaining = absolute || relative ? frame : containing
                var groups: [(z: Int, layers: [Layer])] = []
                var offset = element.range.lowerBound
                func addText(until limit: Int) {
                    guard offset < limit, contentFrame.width > 0 else { return }
                    var first = offset
                    while first < limit, source.character(at: first) == 0x0a { first += 1 }
                    guard first < limit else { return }
                    let range = resources.layoutRange(first..<limit)
                    let rangeCF = CFRange(location: range.lowerBound, length: range.count)
                    let constraints = CGSize(width: contentFrame.width, height: max(0, contentFrame.height - flowHeight))
                    let measured = CTFramesetterSuggestFrameSizeWithConstraints(setter, rangeCF, nil, constraints, nil)
                    guard measured.height.isFinite, measured.height > 0 else { return }
                    let height = min(constraints.height, ceil(measured.height) + 1)
                    let rect = CGRect(x: contentFrame.minX, y: contentFrame.minY + flowHeight, width: contentFrame.width, height: height)
                    groups.append((0, [Layer(content: .text(range, rect), clip: drawingClip, link: link)]))
                    flowHeight += height
                }
                for child in children[element.path, default: []] where ownsBox(child) {
                    addText(until: child.range.lowerBound)
                    offset = max(offset, child.range.upperBound)
                    let start = CGPoint(x: contentFrame.minX, y: contentFrame.minY + flowHeight)
                    let nextFlow = CGRect(origin: start, size: CGSize(width: contentFrame.width,
                                                                    height: max(0, contentFrame.height - flowHeight)))
                    let result = try box(child, flow: nextFlow, containing: nextContaining, clip: drawingClip, link: link,
                                         resources: resources)
                    groups.append((Int(css.declarations(for: child)["z-index"] ?? "") ?? 0, result.layers))
                    flowHeight += result.height
                }
                addText(until: element.range.upperBound)
                contents = groups.enumerated().sorted { ($0.element.z, $0.offset) < ($1.element.z, $1.offset) }.flatMap { $0.element.layers }
            }
            let fillsPage = element.name == "html" || element.name == "body"
            let boxHeight = requiredHeight ?? max(fillsPage ? base.maxY - y - margin.bottom : 0, flowHeight + insetHeight)
            let rect = CGRect(x: x, y: y, width: outerWidth, height: boxHeight)
            var decoration: [Layer] = []
            if let color = color(style["background-color"] ?? style["background"]) {
                decoration.append(Layer(content: .fill(color, rect), clip: clip, link: nil))
            }
            if let reference = css.background(for: element), let natural = resources.imageSize(reference) {
                decoration.append(Layer(content: .image(reference, background(natural, in: rect, style: style)),
                                        clip: clip.intersection(rect), link: link))
            }
            let layers = decoration + contents
            if element.name != "svg", element.range.isEmpty || element.name == "img" {
                resources.recordGraphicAnchor(for: element, layers: layers)
            }
            return (absolute ? 0 : margin.top + boxHeight + margin.bottom, layers)
        }

        private static func normalizedLabel(_ value: String) -> String? {
            let normalized = value.split(whereSeparator: \.isWhitespace).joined(separator: " ")
            return normalized.isEmpty ? nil : normalized
        }

        private static func alternativeLayer(_ text: NSAttributedString, element: ReaderEPUBChapter.Element,
                                             rect: CGRect, transform: CGAffineTransform = .identity, clip: CGRect,
                                             link: ReaderEPUBChapter.Link?, alreadyInSource: Bool = false) -> Layer? {
            guard rect.width > 0, rect.height > 0, clip.intersects(rect.applying(transform)),
                  (transform.a * transform.d - transform.b * transform.c) != 0 else { return nil }
            let setter = CTFramesetterCreateWithAttributedString(text)
            func frame(in size: CGSize) -> CTFrame {
                CTFramesetterCreateFrame(setter, CFRange(), CGPath(rect: CGRect(origin: .zero, size: size), transform: nil), nil)
            }
            var size = rect.size
            var rendered = frame(in: size)
            var scale: CGFloat = 1
            if CTFrameGetVisibleStringRange(rendered).length == 0 {
                let line = CTLineCreateWithAttributedString(text)
                var ascent: CGFloat = 0
                var descent: CGFloat = 0
                var leading: CGFloat = 0
                CTLineGetTypographicBounds(line, &ascent, &descent, &leading)
                scale = min(1, rect.height / max(1, ascent + descent + leading + 1))
                guard scale > 0 else { return nil }
                size = CGSize(width: rect.width / scale, height: rect.height / scale)
                guard size.width.isFinite, size.height.isFinite else { return nil }
                rendered = frame(in: size)
            }
            let placement = CGAffineTransform(scaleX: scale, y: scale)
                .concatenating(CGAffineTransform(translationX: rect.minX, y: rect.minY)).concatenating(transform)
            let alternate = ImageAlternative(frame: rendered, size: size, transform: placement, label: text.string,
                sourceOffset: element.range.lowerBound, sourcePath: element.path, alreadyInSource: alreadyInSource)
            return Layer(content: .imageAlternative(alternate), clip: clip, link: link)
        }

        private func background(_ natural: CGSize, in rect: CGRect, style: [String: String]) -> CGRect {
            let value = style["background-size"]
            let available = [rect.width / natural.width, rect.height / natural.height]
            let parts = value?.split(whereSeparator: \.isWhitespace).map(String.init) ?? []
            let width = length(parts.first, relative: rect.width)
            let height = length(parts.dropFirst().first, relative: rect.height)
            let scale = value == "cover" ? available.max()! : value == "contain" ? available.min()! : 1
            let size = CGSize(width: width ?? height.map { $0 * natural.width / natural.height } ?? natural.width * scale,
                              height: height ?? width.map { $0 * natural.height / natural.width } ?? natural.height * scale)
            let position = style["background-position"]?.split(whereSeparator: \.isWhitespace).map(String.init) ?? []
            func offset(_ token: String?, available: CGFloat) -> CGFloat {
                switch token {
                case "center": return available / 2
                case "right", "bottom": return available
                default: return length(token, relative: available) ?? 0
                }
            }
            return CGRect(x: rect.minX + offset(position.first, available: rect.width - size.width),
                          y: rect.minY + offset(position.dropFirst().first ?? (position.count == 1 ? "center" : nil), available: rect.height - size.height),
                          width: size.width, height: size.height)
        }

        private func edges(_ key: String, style: [String: String], width: CGFloat, em: CGFloat)
            -> (top: CGFloat, right: CGFloat, bottom: CGFloat, left: CGFloat) {
            let values = style[key]?.split(whereSeparator: \.isWhitespace).map(String.init) ?? []
            let top = values.first
            let right = values.dropFirst().first ?? top
            func edge(_ side: String, _ fallback: String?) -> CGFloat {
                length(style["\(key)-\(side)"] ?? fallback, relative: width, em: em) ?? 0
            }
            return (edge("top", top), edge("right", right), edge("bottom", values.dropFirst(2).first ?? top),
                    edge("left", values.dropFirst(3).first ?? right))
        }

        func svg(_ element: ReaderEPUBChapter.Element, in rect: CGRect, clip: CGRect,
                 link: ReaderEPUBChapter.Link?, resources: Resources) throws -> [Layer] {
            let box = viewBox(element) ?? CGRect(origin: .zero, size: rect.size)
            guard box.width > 0, box.height > 0, rect.width > 0, rect.height > 0 else { return [] }
            let fitted = fitSVG(box.size, into: rect, attributes: element.attributes)
            let scaleX = fitted.width / box.width
            let scaleY = fitted.height / box.height
            let map = CGAffineTransform(a: scaleX, b: 0, c: 0, d: scaleY,
                                        tx: fitted.minX - box.minX * scaleX, ty: fitted.minY - box.minY * scaleY)
            return try svgNode(element, transform: map, clip: clip.intersection(rect),
                               inherited: ["fill": "black", "stroke": "none"], link: link, viewport: box.size, resources: resources)
        }

        private func svgNode(_ element: ReaderEPUBChapter.Element, transform: CGAffineTransform, clip: CGRect,
                             inherited: [String: String], link inheritedLink: ReaderEPUBChapter.Link?,
                             viewport: CGSize, resources: Resources) throws -> [Layer] {
            try Task.checkCancellation()
            let style = svgProperties(element, css: css.declarations(for: element), inherited: inherited)
            guard style["display"] != "none", style["visibility"] != "hidden",
                  !["title", "desc", "metadata"].contains(element.name) else { return [] }
            let link = element.link ?? inheritedLink
            var map = (element.attributes["transform"].flatMap(affine) ?? .identity).concatenating(transform)
            if element.name == "text" {
                return try svgText(element, style: style, transform: map, clip: clip, link: link,
                                   viewport: viewport, resources: resources)
            }
            func x(_ key: String) -> CGFloat { length(element.attributes[key], relative: viewport.width) ?? 0 }
            func y(_ key: String) -> CGFloat { length(element.attributes[key], relative: viewport.height) ?? 0 }
            let origin = CGPoint(x: x("x"), y: y("y"))
            let size = CGSize(width: max(0, x("width")), height: max(0, y("height")))
            let rect = CGRect(origin: origin, size: size)
            let vector: CGPath?
            switch element.name {
            case "image":
                let determinant = map.a * map.d - map.b * map.c
                guard determinant.isFinite, determinant != 0 else { return [] }
                let width = length(style["width"], relative: viewport.width)
                let height = length(style["height"], relative: viewport.height)
                let origin = CGPoint(x: length(style["x"], relative: viewport.width) ?? 0,
                                     y: length(style["y"], relative: viewport.height) ?? 0)
                guard let ref = element.image, let natural = resources.imageSize(ref) else {
                    let rect = CGRect(origin: origin, size: CGSize(width: width ?? 0, height: height ?? 0))
                    guard rect.width > 0, rect.height > 0 else { return [] }
                    let labels = children[element.path, default: []].filter { ["title", "desc"].contains($0.name) }
                        .map { source.substring(with: NSRange($0.range)) }.compactMap(Self.normalizedLabel)
                    let value = element.attributes["aria-label"].flatMap(Self.normalizedLabel) ?? labels.first
                    guard let value, let alternate = Self.alternativeLayer(resources.alternativeText(value, element.range.lowerBound),
                        element: element, rect: rect, transform: map, clip: clip, link: link, alreadyInSource: labels.contains(value)) else { return [] }
                    resources.recordGraphicAnchor(for: element, layers: [alternate])
                    return [alternate]
                }
                let size = CGSize(width: width ?? height.map { $0 * natural.width / natural.height } ?? natural.width,
                                  height: height ?? width.map { $0 * natural.height / natural.width } ?? natural.height)
                guard size.width > 0, size.height > 0 else { return [] }
                let viewport = CGRect(origin: origin, size: size)
                let drawing = fitSVG(natural, into: viewport, attributes: element.attributes)
                let localClip = style["overflow"] == "visible" ? nil : viewport
                let image = PositionedImage(reference: ref, rect: drawing, transform: map, clip: localClip)
                let layer = Layer(content: .positionedImage(image), clip: clip, link: link)
                resources.recordGraphicAnchor(for: element, layers: [layer])
                return [layer]
            case "rect":
                let rx = min(rect.width / 2, max(0, x("rx") == 0 ? y("ry") : x("rx")))
                let ry = min(rect.height / 2, max(0, y("ry") == 0 ? x("rx") : y("ry")))
                vector = CGPath(roundedRect: rect, cornerWidth: rx, cornerHeight: ry, transform: nil)
            case "circle", "ellipse":
                let rx = max(0, x(element.name == "circle" ? "r" : "rx"))
                let ry = element.name == "circle" ? rx : max(0, y("ry"))
                vector = CGPath(ellipseIn: CGRect(x: x("cx") - rx, y: y("cy") - ry, width: 2 * rx, height: 2 * ry), transform: nil)
            case "line", "polyline", "polygon":
                let points = element.name == "line" ? [x("x1"), y("y1"), x("x2"), y("y2")] : numbers(element.attributes["points"] ?? "")
                let shape = CGMutablePath()
                if points.count >= 4, points.count.isMultiple(of: 2) {
                    shape.move(to: CGPoint(x: points[0], y: points[1]))
                    for index in stride(from: 2, to: points.count, by: 2) {
                        shape.addLine(to: CGPoint(x: points[index], y: points[index + 1]))
                    }
                    if element.name == "polygon" { shape.closeSubpath() }
                }
                vector = shape
            case "path": vector = element.attributes["d"].flatMap(path)
            default: vector = nil
            }
            var layers: [Layer] = []
            if let vector, let mapped = vector.copy(using: &map), !mapped.isEmpty {
                func paint(_ key: String) -> CGColor? {
                    color(style[key] == "currentColor" ? style["color"] ?? "black" : style[key])
                }
                let scale = sqrt(abs(map.a * map.d - map.b * map.c))
                let width = max(0, length(style["stroke-width"]) ?? 1) * scale
                layers.append(Layer(content: .vector(mapped, fill: paint("fill"), stroke: paint("stroke"), width: width,
                                                     evenOdd: style["fill-rule"] == "evenodd"), clip: clip, link: link))
            }
            let childPaint = style.filter { svgInheritedStyles.contains($0.key) }
            for child in children[element.path, default: []] {
                layers += try svgNode(child, transform: map, clip: clip, inherited: childPaint, link: link, viewport: viewport,
                                      resources: resources)
            }
            if ReaderEPUBFixedPage.isGraphicFragment(element) { resources.recordGraphicAnchor(for: element, layers: layers) }
            return layers
        }

        private func svgText(_ element: ReaderEPUBChapter.Element, style: [String: String],
                             transform: CGAffineTransform, clip: CGRect, link: ReaderEPUBChapter.Link?,
                             viewport: CGSize, resources: Resources) throws -> [Layer] {
            let determinant = transform.a * transform.d - transform.b * transform.c
            guard !element.range.isEmpty, determinant.isFinite, determinant != 0 else { return [] }
            var positions: [(offset: Int, style: [String: String])] = [(element.range.lowerBound, style)]
            func collect(_ parent: ReaderEPUBChapter.Element, style: [String: String]) throws {
                try Task.checkCancellation()
                for child in children[parent.path, default: []] where !child.range.isEmpty {
                    let inherited = style.filter { svgInheritedStyles.contains($0.key) }
                    let values = svgProperties(child, css: css.declarations(for: child), inherited: inherited)
                    if svgCoordinates.contains(where: { values[$0] != nil }) {
                        let start = child.range.lowerBound
                        if positions.last?.offset == start {
                            positions[positions.count - 1].style.merge(values) { _, new in new }
                        } else {
                            positions.append((start, values))
                        }
                    }
                    try collect(child, style: values)
                }
            }
            try collect(element, style: style)
            let typesetter = CTFramesetterGetTypesetter(setter)

            var layers: [Layer] = []
            var chunk: [PositionedText] = []
            var cursor = CGPoint.zero
            var initialX: CGFloat = 0
            var anchor: CGFloat = 0
            var rightToLeft = false
            func finishChunk() {
                let offset = (cursor.x - initialX) * anchor
                for var text in chunk {
                    text.baseline.x -= offset
                    layers.append(Layer(content: .positionedText(text), clip: clip, link: link))
                }
                chunk.removeAll(keepingCapacity: true)
            }
            for (index, position) in positions.enumerated() {
                try Task.checkCancellation()
                let limit = index + 1 < positions.count ? positions[index + 1].offset : element.range.upperBound
                let range = resources.layoutRange(position.offset..<limit)
                guard !range.isEmpty, range.upperBound <= text.length else { continue }
                let value = text.attribute(.init(kCTFontAttributeName as String), at: range.lowerBound, effectiveRange: nil)
                let em = value.map { CTFontGetSize($0 as! CTFont) } ?? 16
                let attributes = position.style
                let x = length(attributes["x"], relative: viewport.width, em: em)
                let y = length(attributes["y"], relative: viewport.height, em: em)
                let dx = length(attributes["dx"], relative: viewport.width, em: em) ?? 0
                let dy = length(attributes["dy"], relative: viewport.height, em: em) ?? 0
                if index == 0 || x != nil || y != nil {
                    finishChunk()
                    cursor = CGPoint(x: (x ?? cursor.x) + dx, y: (y ?? cursor.y) + dy)
                    initialX = cursor.x
                    anchor = switch attributes["text-anchor"] {
                    case "middle": 0.5
                    case "end": 1
                    default: 0
                    }
                    rightToLeft = attributes["direction"] == "rtl"
                } else {
                    cursor.x += dx
                    cursor.y += dy
                }
                let line = CTTypesetterCreateLine(typesetter, CFRange(location: range.lowerBound, length: range.count))
                let advance = CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil))
                guard advance.isFinite else { continue }
                let baseline = CGPoint(x: rightToLeft ? cursor.x - advance : cursor.x, y: cursor.y)
                chunk.append(PositionedText(line: line, baseline: baseline, transform: transform))
                cursor.x += rightToLeft ? -advance : advance
            }
            finishChunk()
            return layers
        }
    }

    private static func affine(_ source: String) -> CGAffineTransform? {
        var result = CGAffineTransform.identity
        var remainder = source[...]
        while !remainder.isEmpty {
            remainder = remainder.drop(while: { $0.isWhitespace || $0 == "," })
            if remainder.isEmpty { break }
            guard let start = remainder.firstIndex(of: "("), let end = remainder[start...].firstIndex(of: ")") else { return nil }
            let name = remainder[..<start].trimmingCharacters(in: .whitespacesAndNewlines)
            let values = numbers(String(remainder[remainder.index(after: start)..<end]))
            let step: CGAffineTransform
            switch (name, values.count) {
            case ("matrix", 6): step = .init(a: values[0], b: values[1], c: values[2], d: values[3], tx: values[4], ty: values[5])
            case ("translate", 1...2): step = .init(translationX: values[0], y: values.count == 2 ? values[1] : 0)
            case ("scale", 1...2): step = .init(scaleX: values[0], y: values.last!)
            case ("rotate", 1): step = .init(rotationAngle: values[0] * .pi / 180)
            case ("rotate", 3):
                step = CGAffineTransform(translationX: values[1], y: values[2]).rotated(by: values[0] * .pi / 180)
                    .translatedBy(x: -values[1], y: -values[2])
            default: return nil
            }
            result = step.concatenating(result)
            remainder = remainder[remainder.index(after: end)...]
        }
        return result
    }

    private static let pathTokens = try! NSRegularExpression(pattern: #"[A-Za-z]|[+-]?(?:[0-9]*\.[0-9]+|[0-9]+\.?[0-9]*)(?:[eE][+-]?[0-9]+)?"#)

    private static func path(_ source: String) -> CGPath? {
        guard source.utf8.count <= 256 * 1024 else { return nil }
        let string = source as NSString
        let matches = pathTokens.matches(in: source, range: NSRange(location: 0, length: string.length))
        var end = 0
        for match in matches {
            let gap = string.substring(with: NSRange(end..<match.range.location))
            guard gap.allSatisfy({ $0.isWhitespace || $0 == "," }) else { return nil }
            end = NSMaxRange(match.range)
        }
        guard string.substring(from: end).allSatisfy({ $0.isWhitespace || $0 == "," }) else { return nil }
        let tokens = matches.map { string.substring(with: $0.range) }
        guard tokens.first?.uppercased() == "M" else { return nil }
        let path = CGMutablePath()
        var index = 0
        var current = CGPoint.zero
        var first = CGPoint.zero
        var command = ""
        var lastControl: CGPoint?
        var previous = ""
        while index < tokens.count {
            if tokens[index].first?.isLetter == true {
                command = tokens[index]
                index += 1
            }
            let operation = command.uppercased()
            let relative = command != operation
            if operation == "Z" {
                path.closeSubpath()
                current = first
                command = ""
                previous = operation
                lastControl = nil
                continue
            }
            let count: Int
            switch operation {
            case "M", "L", "T": count = 2
            case "H", "V": count = 1
            case "Q", "S": count = 4
            case "C": count = 6
            default: return nil
            }
            guard tokens.count - index >= count else { return nil }
            let values = tokens[index..<(index + count)].compactMap { length($0) }
            guard values.count == count else { return nil }
            index += count
            let base = relative ? current : .zero
            func point(_ i: Int) -> CGPoint { CGPoint(x: base.x + values[i], y: base.y + values[i + 1]) }
            func reflectedControl() -> CGPoint {
                guard let lastControl else { return current }
                return CGPoint(x: current.x * 2 - lastControl.x, y: current.y * 2 - lastControl.y)
            }
            switch operation {
            case "M":
                current = point(0)
                path.move(to: current)
                first = current
                command = relative ? "l" : "L"
            case "L":
                current = point(0)
                path.addLine(to: current)
            case "H":
                current.x = base.x + values[0]
                path.addLine(to: current)
            case "V":
                current.y = base.y + values[0]
                path.addLine(to: current)
            case "C", "S":
                let first = operation == "C" ? point(0) : (previous == "C" || previous == "S") ? reflectedControl() : current
                let second = point(count - 4)
                current = point(count - 2)
                path.addCurve(to: current, control1: first, control2: second)
                lastControl = second
            case "Q", "T":
                let control = operation == "Q" ? point(0) : (previous == "Q" || previous == "T") ? reflectedControl() : current
                current = point(count - 2)
                path.addQuadCurve(to: current, control: control)
                lastControl = control
            default: return nil
            }
            previous = operation
        }
        return path
    }
}
