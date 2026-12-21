import CoreText
import Foundation

enum ReaderEPUBWritingMode: String {
    case horizontal, verticalRightToLeft, verticalLeftToRight

    static func cssValue(in declarations: [String: String]) -> String? {
        (declarations["writing-mode"] ?? declarations["-epub-writing-mode"] ?? declarations["-webkit-writing-mode"])?.lowercased()
    }

    static func authored(_ value: String?) -> Self? {
        switch value {
        case "vertical-rl", "tb-rl", "tb": return .verticalRightToLeft
        case "vertical-lr", "tb-lr": return .verticalLeftToRight
        case "horizontal-tb", "lr-tb", "lr", "rl-tb", "rl", "initial": return .horizontal
        default: return nil
        }
    }

    static func supportsCSS(in declarations: [String: String]) -> Bool {
        guard let value = cssValue(in: declarations) else { return true }
        return authored(value) != nil || ["inherit", "unset", "revert", "revert-layer"].contains(value)
    }

    var progression: CTFrameProgression {
        switch self {
        case .horizontal: .topToBottom
        case .verticalRightToLeft: .rightToLeft
        case .verticalLeftToRight: .leftToRight
        }
    }
}

struct ReaderEPUBTypography {
    static let verticalDescenderLift = NSAttributedString.Key("SynomancerVerticalDescenderLift")
    private static let localWritingMode = NSAttributedString.Key("SynomancerLocalWritingMode")
    static let svgPaint = NSAttributedString.Key("SynomancerSVGTextPaint")
    static let svgPointerDisabled = NSAttributedString.Key("SynomancerSVGPointerDisabled")
    static let svgHidden = NSAttributedString.Key("SynomancerSVGHidden")
    static let svgBaselineOffset = NSAttributedString.Key("SynomancerSVGTextBaselineOffset")
    static let svgLineHeight = NSAttributedString.Key("SynomancerSVGTextLineHeight")
    static let svgWhitespace = NSAttributedString.Key("SynomancerSVGWhitespace")
    static let svgWrapPolicy = NSAttributedString.Key("SynomancerSVGWrapPolicy")
    static let svgUprightGlyph = NSAttributedString.Key("SynomancerSVGUprightGlyph")
    private static let svgOrientation = NSAttributedString.Key("SynomancerSVGTextOrientation")
    private static let verticalVariants = try! NSRegularExpression(pattern: #"^[\p{vo=U}\p{vo=Tu}\p{vo=Tr}]"#)
    private static let wordSpaces = CharacterSet(charactersIn: " \u{00a0}")

    private enum SVGTextOrientation: String {
        case mixed, upright, sideways
    }

    struct SVGWrapPolicy: OptionSet, Sendable {
        let rawValue: Int
        static let breakAll = Self(rawValue: 1)
        static let keepAll = Self(rawValue: 2)
        static let emergency = Self(rawValue: 4)
    }
    private static let svgStrokeProperties: Set<String> = [
        "stroke", "stroke-width", "stroke-opacity", "stroke-linecap", "stroke-linejoin", "stroke-miterlimit",
        "stroke-dasharray", "stroke-dashoffset", "paint-order", "vector-effect"
    ]

    private enum Combination: Equatable {
        case all, digits(Int)

        init?(_ value: String) {
            let words = value.lowercased().split(whereSeparator: \.isWhitespace)
            if words == ["all"] || words == ["horizontal"] { self = .all }
            else if words == ["digits"] { self = .digits(2) }
            else if words.count == 2, words[0] == "digits", let count = Int(words[1]), (2...4).contains(count) {
                self = .digits(count)
            } else { return nil }
        }
    }

    private enum SVGBaseline: String, Hashable {
        case alphabetic, central, middle, ideographic, mathematical, hanging
        case textTop = "text-top"
        case textBottom = "text-bottom"

        init?(_ value: String) {
            switch value {
            case "text-before-edge", "before-edge": self = .textTop
            case "text-after-edge", "after-edge": self = .textBottom
            case "auto": self = .alphabetic
            default: self.init(rawValue: value)
            }
        }

        func height(in font: CTFont) -> CGFloat {
            let baseline: CFString
            let fallback: CGFloat
            switch self {
            case .alphabetic: return 0
            case .middle: return CTFontGetXHeight(font) / 2
            case .textTop: return CTFontGetAscent(font)
            case .textBottom: return -CTFontGetDescent(font)
            case .central:
                baseline = kCTBaselineClassIdeographicCentered
                fallback = (CTFontGetAscent(font) - CTFontGetDescent(font)) / 2
            case .ideographic:
                baseline = kCTBaselineClassIdeographicLow
                fallback = -CTFontGetDescent(font)
            case .hanging:
                baseline = kCTBaselineClassHanging
                fallback = CTFontGetSize(font) * 0.6
            case .mathematical:
                baseline = kCTBaselineClassMath
                fallback = CTFontGetXHeight(font) / 2
            }
            // Align the font's selected baseline to zero so Core Text can apply its font tables.
            let line = CTLineCreateWithAttributedString(NSAttributedString(string: " ", attributes: [
                .init(kCTFontAttributeName as String): font,
                .init(kCTBaselineClassAttributeName as String): baseline,
                .init(kCTBaselineReferenceInfoAttributeName as String): [baseline as String: 0]
            ]))
            guard let run = (CTLineGetGlyphRuns(line) as! [CTRun]).first,
                  CTRunGetGlyphCount(run) > 0 else { return fallback }
            var origin = CGPoint.zero
            CTRunGetPositions(run, CFRange(location: 0, length: 1), &origin)
            return origin.y.isFinite ? -origin.y : fallback
        }
    }

    private enum SVGLineHeight: Equatable {
        case normal, points(CGFloat), multiple(CGFloat)

        func points(in font: CTFont) -> CGFloat {
            switch self {
            case .normal: return CTFontGetAscent(font) + CTFontGetDescent(font) + CTFontGetLeading(font)
            case .points(let height): return height
            case .multiple(let multiple): return CTFontGetSize(font) * multiple
            }
        }
    }

    private struct SVGBaselineStyle: Equatable {
        var inText = false
        var dominant: SVGBaseline?
        var alignment: SVGBaseline?
        var lineHeight = SVGLineHeight.normal
        var ownShift: CGFloat = 0
        var shift: CGFloat = 0
        var offset: CGFloat = 0
    }

    private struct Style: Equatable {
        var size: CGFloat = 18
        var fontFamilies: [String] = []
        var bold = false
        var italic = false
        var monospace = false
        var underline = false
        var link = false
        var disablesFontKerning = false
        var ligatureFeatures: [String: Int] = [:]
        var fontFeatures: [String: Int] = [:]
        var letterSpacing: CGFloat?
        var wordSpacing: CGFloat = 0
        var lineHeight: CGFloat?
        var alignment: CTTextAlignment = .natural
        var listInset: CGFloat = 0
        var firstLineIndent: CGFloat = 0
        var direction: CTWritingDirection = .natural
        var mode = ReaderEPUBWritingMode.horizontal
        var combination: Combination?
        var language: String?
        var color: String?
        var svgFill: String?
        var svgFillOpacity: CGFloat = 1
        var svgStroke: [String: String] = [:]
        var svgPointerEvents = ReaderEPUBFixedPage.SVGPointerEvents.auto
        var svgVisible = true
        var svgBaseline = SVGBaselineStyle()
        var svgOrientation = SVGTextOrientation.mixed
        var svgWhitespace = ReaderEPUBTextBuilder.Whitespace.normal
        var svgWrapPolicy: SVGWrapPolicy = []

        func suppressesKerning(in mode: ReaderEPUBWritingMode) -> Bool {
            let tag = mode == .horizontal ? "kern" : "vkrn"
            return fontFeatures[tag].map { $0 == 0 } ?? disablesFontKerning
        }
    }

    struct Ruby {
        let source: ReaderEPUBChapter.RubyReading
        let line: CTLine
        let baseAscent: CGFloat
        let readingSize: CGFloat

        var base: Range<Int> { source.base }
        var reading: ReaderEPUBText { source.text }
        var reservedAscent: CGFloat { baseAscent + readingSize * 1.2 }
    }

    struct CombinedText {
        let source: Range<Int>
        let line: CTLine
        let em: CGFloat
        let origin: CGPoint
        let scale: CGSize

        // Core Text places upright glyphs around the vertical column's baseline.
        var descent: CGFloat { em / 2 }
    }

    struct HorizontalBlock {
        let element: ReaderEPUBChapter.Element
        let width: String?
        let minWidth: String?
        let maxWidth: String?
        let em: CGFloat

        func fittedWidth(natural: CGFloat, available: CGFloat) -> CGFloat {
            let requested = ReaderEPUBFixedPage.length(width, relative: available, em: em) ?? natural
            let lower = ReaderEPUBFixedPage.length(minWidth, relative: available, em: em) ?? 0
            let upper = ReaderEPUBFixedPage.length(maxWidth, relative: available, em: em) ?? available
            return min(available, max(1, lower, min(requested, upper)))
        }
    }

    let attributed: NSAttributedString
    let svgDefinitionText: NSAttributedString
    typealias SVGAncestor = (element: ReaderEPUBChapter.Element, declarations: [String: String])
    enum SVGInstance {
        case clip(host: ReaderEPUBChapter.Element)
        case use(root: [Int], ancestors: [SVGAncestor], variables: ReaderEPUBCSS.Variables)
    }
    enum SVGTextContent { case original, ellipsis }
    typealias SVGTextInstance = (SVGInstance?, ReaderEPUBChapter.Element, SVGTextContent) throws -> NSAttributedString?
    let svgTextInstance: SVGTextInstance
    let writingMode: ReaderEPUBWritingMode
    let rubyGroups: [Ruby]
    let combinedText: [CombinedText]
    let horizontalBlocks: [HorizontalBlock]
    let tableAxes: [[Int]: ReaderEPUBTableAxes]
    let authoredBlockBreaks: [Int]
    let floatClearances: [[Int]: String]
    private let defaultAttributes: [NSAttributedString.Key: Any]

    static func reflowWritingMode(in chapter: ReaderEPUBChapter, stylesheet: ReaderEPUBCSS) -> ReaderEPUBWritingMode {
        let path = chapter.elements.first { $0.name == "body" }?.path ?? []
        var style = Style()
        style.size = 18
        for depth in 0...path.count {
            guard let element = chapter.element(at: Array(path.prefix(depth))) else { continue }
            style = resolvedStyle(for: element, declarations: stylesheet.declarations(for: element),
                                  inherited: style, fixed: false, baseSize: 18)
        }
        return style.mode
    }

    init(chapter: ReaderEPUBChapter, stylesheet: ReaderEPUBCSS, appearance: ReaderWebAppearance,
         publication: (any ReaderReflowPublication)? = nil) throws {
        let baseSize = chapter.fixedMarkup ? 16.0 : 18.0
        let textScale = CGFloat(min(max(appearance.textSize, ReaderWebAppearance.textSizes.lowerBound), ReaderWebAppearance.textSizes.upperBound)) / 100
        var initialStyle = Style()
        initialStyle.size = baseSize
        var embedded = EmbeddedFonts(faces: stylesheet.fontFaces, publication: publication)
        var fontCache: [FontKey: FontFamily] = [:]
        var baselineHeights: [CTFont: [SVGBaseline: CGFloat]] = [:]

        // Inline font and language changes keep the enclosing paragraph's metrics.
        var paragraphs: [ParagraphKey: CTParagraphStyle] = [:]
        // Reflowable text often alternates between a few inline styles. Keep the
        // lookup bounded even in chapters with many distinct authored styles.
        var recentAttributes: [(style: Style, mode: ReaderEPUBWritingMode, paragraph: CTParagraphStyle,
                                values: [NSAttributedString.Key: Any])] = []
        var nextSlot = 0
        func textAttributes(for style: Style, mode: ReaderEPUBWritingMode,
                            enclosing: Style? = nil) -> [NSAttributedString.Key: Any] {
            let paragraph = enclosing ?? style
            let key = ParagraphKey(alignment: paragraph.alignment, direction: paragraph.direction,
                                   size: paragraph.size, lineHeight: paragraph.lineHeight,
                                   listInset: paragraph.listInset, firstLineIndent: paragraph.firstLineIndent)
            let resolved: CTParagraphStyle
            if let cached = paragraphs[key] {
                resolved = cached
            } else {
                resolved = Self.paragraph(key, appearance: appearance)
                if paragraphs.count < 128 { paragraphs[key] = resolved }
            }
            if !chapter.fixedMarkup, let cached = recentAttributes.first(where: {
                $0.paragraph === resolved && $0.mode == mode && $0.style == style
            }) {
                return cached.values
            }
            var attributes = Self.attributes(for: style, mode: mode, appearance: appearance, paragraph: resolved,
                                             fonts: &fontCache, embedded: &embedded)
            if style.direction != paragraph.direction, style.direction != .natural {
                attributes[.init(kCTWritingDirectionAttributeName as String)] = [style.direction.rawValue]
            }
            if !chapter.fixedMarkup {
                let entry = (style, mode, resolved, attributes)
                if recentAttributes.count < 4 {
                    recentAttributes.append(entry)
                } else {
                    recentAttributes[nextSlot] = entry
                    nextSlot = (nextSlot + 1) % recentAttributes.count
                }
            }
            return attributes
        }

        func resolve(_ element: ReaderEPUBChapter.Element, declarations: [String: String], inherited: Style) -> Style {
            var style = Self.resolvedStyle(for: element, declarations: declarations, inherited: inherited,
                                           fixed: chapter.fixedMarkup, baseSize: baseSize)
            if chapter.fixedMarkup {
                Self.resolveSVGBaseline(for: element, declarations: declarations, inherited: inherited, style: &style,
                    font: { Self.styledFont(for: $0, appearance: appearance, fonts: &fontCache, embedded: &embedded).primary },
                    height: { baseline, font in
                        if let cached = baselineHeights[font]?[baseline] { return cached }
                        let height = baseline.height(in: font)
                        baselineHeights[font, default: [:]][baseline] = height
                        return height
                    })
                if element.name == "foreignobject" {
                    style.svgFill = nil
                    style.svgFillOpacity = 1
                    style.svgStroke = [:]
                    style.svgBaseline = .init()
                }
            }
            return style
        }

        var styles = Dictionary<[Int], Style>(minimumCapacity: chapter.elements.count)
        var combinationScopes: [[Int]: [Int]] = [:]
        var horizontalCandidates: [HorizontalBlock] = []
        var tableAxes: [[Int]: ReaderEPUBTableAxes] = [:]
        var tableContent = Set<[Int]>()
        var blockBreaks: Set<Int> = []
        var clearances: [[Int]: String] = [:]
        var paragraphPaths = Set<[Int]>()
        let source = chapter.text.string as NSString
        var documentMode = initialStyle.mode
        var bodyStyle: Style?
        for element in chapter.elements {
            try Task.checkCancellation()
            let parent = Array(element.path.dropLast())
            let inherited = styles[parent] ?? initialStyle
            let declarations = chapter.fixedMarkup && element.namespace == ReaderEPUBMarkup.svgNamespace
                ? stylesheet.svgDeclarations(for: element) : stylesheet.declarations(for: element)
            let style = resolve(element, declarations: declarations, inherited: inherited)
            if element.name == "body" || element.path.isEmpty { documentMode = style.mode }
            styles[element.path] = style
            if !chapter.fixedMarkup, element.name == "table" {
                tableAxes[element.path] = ReaderEPUBTableAxes(mode: style.mode, rightToLeft: style.direction == .rightToLeft)
            }
            if tableAxes[element.path] != nil || tableContent.contains(parent) { tableContent.insert(element.path) }
            if style.combination != nil {
                combinationScopes[element.path] = style.combination == inherited.combination
                    ? combinationScopes[parent] ?? element.path : element.path
            }
            let display = declarations["display"]?.lowercased()
            if display == "block" || Self.paragraphNames.contains(element.name) { paragraphPaths.insert(element.path) }
            if !chapter.fixedMarkup, documentMode == .horizontal, display != "none",
               declarations["float"].map({ $0 == "none" }) ?? true,
               element.isBlock || display == "block" || element.name == "br",
               let clear = declarations["clear"] ?? (element.name == "br" ? element.attributes["clear"] : nil) {
                clearances[element.path] = clear
            }
            if !chapter.fixedMarkup, documentMode == .horizontal, display == "block", !element.isBlock,
               !element.range.isEmpty, element.image == nil, !element.isFormula, element.auxiliaryText == nil {
                for offset in [element.range.lowerBound, element.range.upperBound]
                    where offset > 0 && offset < source.length
                    && source.character(at: offset - 1) != 0x0a && source.character(at: offset) != 0x0a {
                    blockBreaks.insert(offset)
                }
            }
            if !chapter.fixedMarkup, documentMode != .horizontal, !element.range.isEmpty, style.mode == .horizontal,
               display == "block" || (display == nil && element.isBlock) {
                let scale = CGFloat(min(max(appearance.textSize, ReaderWebAppearance.textSizes.lowerBound), ReaderWebAppearance.textSizes.upperBound)) / 100
                horizontalCandidates.append(.init(element: element, width: declarations["width"], minWidth: declarations["min-width"],
                                                   maxWidth: declarations["max-width"], em: style.size * scale))
            }
            if element.name == "body", bodyStyle == nil { bodyStyle = style }
        }
        let documentStyle = bodyStyle ?? styles[[]] ?? initialStyle
        let mode = documentStyle.mode
        writingMode = mode
        authoredBlockBreaks = blockBreaks.sorted()
        floatClearances = clearances
        var blocks: [HorizontalBlock] = []
        if !chapter.fixedMarkup, writingMode != .horizontal {
            for item in horizontalCandidates where blocks.last.map({ $0.element.range.upperBound <= item.element.range.lowerBound }) ?? true {
                blocks.append(item)
            }
        }
        horizontalBlocks = blocks
        self.tableAxes = tableAxes
        var horizontalPaths = Set(blocks.map(\.element.path))
        var modeByPath = Dictionary<[Int], ReaderEPUBWritingMode>(minimumCapacity: chapter.elements.count)
        var defaults = textAttributes(for: documentStyle, mode: writingMode)
        if chapter.fixedMarkup { defaults[Self.localWritingMode] = writingMode.rawValue }
        defaultAttributes = defaults
        let output = NSMutableAttributedString(string: chapter.text.string, attributes: defaults)
        let definitionOutput = NSMutableAttributedString(string: chapter.fixedMarkup ? chapter.svgDefinitionText.string : "",
                                                         attributes: defaults)
        // Reuse the resolved styles. Only previously visited parents have a run mode,
        // so the root still compares against the document defaults, not its own style.
        for element in chapter.elements {
            try Task.checkCancellation()
            guard let style = styles[element.path] else { throw ReaderEPUBError.invalidPackage }
            let parentPath = Array(element.path.dropLast())
            let inheritedMode = modeByPath[parentPath]
            let parent = inheritedMode == nil ? documentStyle : styles[parentPath] ?? documentStyle
            if horizontalPaths.contains(parentPath) { horizontalPaths.insert(element.path) }
            let local = chapter.fixedMarkup || tableContent.contains(element.path)
            let runMode = local ? style.mode : horizontalPaths.contains(element.path) ? .horizontal : writingMode
            let parentMode = inheritedMode ?? writingMode
            modeByPath[element.path] = runMode
            let definitionRange = chapter.fixedMarkup ? element.svgDefinitionRange : nil
            if definitionRange != nil || (!element.range.isEmpty && (style != parent || runMode != parentMode)) {
                let enclosing = Self.paragraphStyle(for: element, in: styles, paragraphs: paragraphPaths)
                var attributes = textAttributes(for: style, mode: runMode, enclosing: enclosing)
                if local || horizontalPaths.contains(element.path) { attributes[Self.localWritingMode] = runMode.rawValue }
                let target = definitionRange == nil ? output : definitionOutput
                let range = NSRange(definitionRange ?? element.range)
                if parent.suppressesKerning(in: parentMode) || parent.letterSpacing != nil {
                    for key in [Self.kernAttribute, Self.trackingAttribute] where attributes[key] == nil {
                        target.removeAttribute(key, range: range)
                    }
                }
                if definitionRange == nil, element.name == "foreignobject" {
                    target.removeAttribute(Self.svgPaint, range: range)
                    target.removeAttribute(Self.svgBaselineOffset, range: range)
                    target.removeAttribute(Self.svgOrientation, range: range)
                }
                target.addAttributes(attributes, range: range)
            }
        }
        let wordSpacings = styles.compactMapValues { $0.wordSpacing == 0 ? nil : $0.wordSpacing }
        try Self.applyWordSpacing(to: output, source: chapter.text, spacings: wordSpacings, scale: textScale)
        try Self.applyWordSpacing(to: definitionOutput, source: chapter.svgDefinitionText, spacings: wordSpacings, scale: textScale)
        let verticalForms = NSAttributedString.Key(kCTVerticalFormsAttributeName as String)
        var horizontalRanges: [Range<Int>] = []
        var hasVertical = false
        if chapter.fixedMarkup || writingMode != .horizontal || tableAxes.values.contains(where: \.vertical) {
            output.enumerateAttributes(in: NSRange(location: 0, length: output.length)) { values, range, _ in
                // SVG uses author coordinates and its own run orientation below.
                if values[verticalForms] as? Bool == true, values[Self.svgOrientation] == nil { hasVertical = true }
                else { horizontalRanges.append(range.location..<(range.location + range.length)) }
            }
        }
        rubyGroups = try chapter.rubyReadings.map { reading in
            try Task.checkCancellation()
            let start = reading.base.lowerBound
            let baseFont = output.attribute(.init(kCTFontAttributeName as String), at: start, effectiveRange: nil) as! CTFont
            let readingSize = max(4, CTFontGetSize(baseFont) * 0.48)
            let font = CTFontCreateCopyWithAttributes(baseFont, readingSize, nil, nil)
            let vertical = output.attribute(verticalForms, at: start, effectiveRange: nil) as? Bool == true
            var attributes: [NSAttributedString.Key: Any] = [
                .init(kCTFontAttributeName as String): font,
                .init(kCTForegroundColorAttributeName as String): Self.foreground(appearance.theme),
                verticalForms: vertical
            ]
            attributes[Self.fontFamily] = output.attribute(Self.fontFamily, at: start, effectiveRange: nil)
            let annotation = NSMutableAttributedString(string: reading.text.string, attributes: attributes)
            Self.applyFontFallbacks(to: annotation)
            return Ruby(source: reading, line: CTLineCreateWithAttributedString(annotation),
                        baseAscent: CTFontGetAscent(baseFont), readingSize: readingSize)
        }
        Self.applyFontFallbacks(to: output)
        Self.applyFontFallbacks(to: definitionOutput)
        try Task.checkCancellation()
        if hasVertical { Self.orientVerticalRuns(in: output, excluding: horizontalRanges) }
        combinedText = if hasVertical, !combinationScopes.isEmpty {
            try Self.combineText(in: output, source: chapter.text, styles: styles, scopes: combinationScopes, excluding: horizontalRanges)
        } else { [] }
        if chapter.fixedMarkup {
            Self.formatSVGVerticalForms(in: output)
            Self.formatSVGVerticalForms(in: definitionOutput)
        }
        attributed = NSAttributedString(attributedString: output)
        svgDefinitionText = NSAttributedString(attributedString: definitionOutput)
        // Reflowable text never instantiates SVG definitions. Release the style table here.
        guard chapter.fixedMarkup else {
            svgTextInstance = { _, _, _ in nil }
            return
        }
        // A text instance inherits from <use>. Its stylesheet selectors are scoped to the referenced subtree.
        var instanceChildren: [[Int]: [ReaderEPUBChapter.Element]]?
        svgTextInstance = { instance, root, content in
            let range = root.svgDefinitionRange ?? root.range
            guard !range.isEmpty else { return nil }
            func ellipsis(for style: Style) -> NSAttributedString {
                var attributes = textAttributes(for: style, mode: style.mode)
                let vertical = style.mode != .horizontal
                if vertical { attributes[Self.svgOrientation] = "upright" }
                let token = NSMutableAttributedString(string: vertical ? "⋮" : "…", attributes: attributes)
                Self.applyFontFallbacks(to: token)
                if vertical { Self.formatSVGVerticalForms(in: token) }
                return token
            }
            guard let instance else {
                guard content == .ellipsis, let style = styles[root.path] else { return nil }
                return ellipsis(for: style)
            }
            let definition = root.svgDefinitionRange != nil
            let instanceRoot: [Int]
            let variables: ReaderEPUBCSS.Variables
            let hostStyle: Style
            switch instance {
            case .clip(let host):
                instanceRoot = root.path
                variables = stylesheet.computedVariables(for: host)
                hostStyle = styles[host.path] ?? initialStyle
            case let .use(path, ancestors, inheritedVariables):
                instanceRoot = path
                variables = inheritedVariables
                hostStyle = ancestors.reduce(initialStyle) { inherited, ancestor in
                    var style = resolve(ancestor.element, declarations: ancestor.declarations, inherited: inherited)
                    style.language = ancestor.element.language ?? inherited.language
                    return style
                }
            }
            if content == .ellipsis {
                let declarations = stylesheet.svgDeclarations(for: root, instanceRoot: instanceRoot, instanceVariables: variables)
                return ellipsis(for: resolve(root, declarations: declarations, inherited: hostStyle))
            }
            let original = definition ? chapter.svgDefinitionText : chapter.text
            let result = NSMutableAttributedString(string: (original.string as NSString).substring(with: NSRange(range)))
            if instanceChildren == nil {
                instanceChildren = Dictionary(grouping: chapter.elements.dropFirst()) { Array($0.path.dropLast()) }
            }
            var wordSpacings: [[Int]: CGFloat] = [:]
            func format(_ element: ReaderEPUBChapter.Element, inherited: Style, paragraph: Style?) throws {
                try Task.checkCancellation()
                let span = definition ? element.svgDefinitionRange ?? 0..<0 : element.range
                guard !span.isEmpty else { return }
                let values = stylesheet.svgDeclarations(for: element, instanceRoot: instanceRoot, instanceVariables: variables)
                var style = resolve(element, declarations: values, inherited: inherited)
                style.language = element.attributes["xml:lang"] ?? element.attributes["lang"] ?? inherited.language
                if style.wordSpacing != 0 { wordSpacings[element.path] = style.wordSpacing }
                let attributes = textAttributes(for: style, mode: style.mode, enclosing: paragraph)
                result.setAttributes(attributes, range: NSRange(location: span.lowerBound - range.lowerBound, length: span.count))
                for child in instanceChildren?[element.path] ?? [] {
                    try format(child, inherited: style, paragraph: paragraph ?? style)
                }
            }
            try format(root, inherited: hostStyle, paragraph: nil)
            try Self.applyWordSpacing(to: result, source: original, offset: range.lowerBound, spacings: wordSpacings, scale: textScale)
            Self.applyFontFallbacks(to: result)
            try Task.checkCancellation()
            Self.formatSVGVerticalForms(in: result)
            return result
        }
    }

    func localTextMode(at offset: Int) -> ReaderEPUBWritingMode? {
        guard offset >= 0, attributed.length > 0,
              let value = attributed.attribute(Self.localWritingMode, at: min(offset, attributed.length - 1),
                                               effectiveRange: nil) as? String else { return nil }
        return ReaderEPUBWritingMode(rawValue: value)
    }

    func imageAlternative(_ value: String, at offset: Int, mode: ReaderEPUBWritingMode? = nil) -> NSMutableAttributedString {
        var style = attributed.length == 0 ? defaultAttributes
            : attributed.attributes(at: min(offset, attributed.length - 1), effectiveRange: nil)
        style.removeValue(forKey: Self.verticalDescenderLift)
        let vertical = (mode ?? writingMode) != .horizontal
        style[.init(kCTVerticalFormsAttributeName as String)] = vertical
        let text = NSMutableAttributedString(string: value, attributes: style)
        Self.applyFontFallbacks(to: text)
        if vertical { Self.orientVerticalRuns(in: text) }
        return text
    }

    private struct FontKey: Hashable {
        let size: CGFloat
        let families: [String]
        let bold: Bool
        let italic: Bool
        let useEmbeddedFonts: Bool
        let features: [String: Int]
    }

    private struct FontChoice {
        let font: CTFont
        let coverage: CharacterSet
        let restricted: Bool
        let providesSpaceMetrics: Bool
        let embedded: Bool

        init(_ font: CTFont, restricting range: CharacterSet? = nil, embedded: Bool = false) {
            let provided = CTFontCopyCharacterSet(font) as CharacterSet
            self.font = font
            coverage = range.map(provided.intersection) ?? provided
            restricted = range != nil
            providesSpaceMetrics = range?.contains(" ") ?? true
            self.embedded = embedded
        }
    }

    private final class FontFamily {
        let primary: CTFont
        let choices: [FontChoice]
        let primaryFace: CTFont
        let systemFallback: CTFont?

        init(primary: CTFont, primaryFace: CTFont? = nil, choices: [FontChoice] = [], systemFallback: CTFont? = nil) {
            self.primary = primary
            self.primaryFace = primaryFace ?? primary
            self.choices = choices
            self.systemFallback = systemFallback
        }
    }

    private static let fontFamily = NSAttributedString.Key("SynomancerEPUBFontFamily")

    private struct EmbeddedFonts {
        let faces: [String: [ReaderEPUBCSS.FontFace]]
        let publication: (any ReaderReflowPublication)?
        private var descriptors: [String: [CTFontDescriptor]] = [:]
        private var remainingBytes = 64 * 1024 * 1024

        init(faces: [ReaderEPUBCSS.FontFace], publication: (any ReaderReflowPublication)?) {
            self.faces = Dictionary(grouping: faces.reversed()) { $0.family.lowercased() }
            self.publication = publication
        }

        mutating func fonts(for family: String, key: FontKey) -> [FontChoice]? {
            guard let candidates = faces[family.lowercased()] else { return nil }
            func distance(_ face: ReaderEPUBCSS.FontFace) -> Int {
                (face.italic == key.italic ? 0 : 2) + (face.bold == key.bold ? 0 : 1)
            }
            let segmented = candidates.contains { $0.unicodeRange != nil }
            var selectedDistance: Int?
            var selected: [FontChoice] = []
            for face in candidates.sorted(by: { distance($0) < distance($1) }) {
                let score = distance(face)
                if let selectedDistance, selectedDistance != score { break }
                for reference in face.sources {
                    let available = load(reference)
                    guard !available.isEmpty else { continue }
                    let fonts = available.map { CTFontCreateWithFontDescriptor($0, key.size, nil) }
                    let font = fonts.first { font in
                        let traits = CTFontGetSymbolicTraits(font)
                        return traits.contains(.boldTrait) == face.bold && traits.contains(.italicTrait) == face.italic
                    } ?? fonts[0]
                    let features = face.features.merging(key.features) { _, authored in authored }
                    let styled = ReaderEPUBTypography.settingFeatures(features, on: font)
                    let choice = FontChoice(styled, restricting: face.unicodeRange, embedded: true)
                    if !segmented { return [choice] }
                    selectedDistance = score
                    if !choice.coverage.isEmpty { selected.append(choice) }
                    break
                }
            }
            return selectedDistance == nil ? nil : selected
        }

        private mutating func load(_ reference: ReaderEPUBReference) -> [CTFontDescriptor] {
            if let cached = descriptors[reference.path] { return cached }
            var result: [CTFontDescriptor] = []
            if remainingBytes > 0, !Task.isCancelled,
               let data = try? publication?.fontData(for: reference, limit: min(ReaderEPUBArchive.resourceLimit, remainingBytes)) {
                remainingBytes -= data.count
                // The descriptor retains its font data, scoped to the layout without registration.
                result = (CTFontManagerCreateFontDescriptorsFromData(data as CFData) as? [CTFontDescriptor]) ?? []
            }
            descriptors[reference.path] = result
            return result
        }
    }

    private static let paragraphNames: Set<String> = ["body", "p", "div", "aside", "li", "dt", "dd", "td", "th", "pre",
        "h1", "h2", "h3", "h4", "h5", "h6", "blockquote", "figcaption", "section", "article",
        "flowroot", "flowdiv", "flowpara", "flowregionbreak"]

    private static func paragraphStyle(for element: ReaderEPUBChapter.Element, in styles: [[Int]: Style],
                                       paragraphs: Set<[Int]>) -> Style? {
        var path = element.path
        while true {
            if paragraphs.contains(path) { return styles[path] }
            guard !path.isEmpty else { return nil }
            path.removeLast()
        }
    }

    private struct LatinGlyph: Hashable {
        let font: ObjectIdentifier
        let scalar: UInt16
    }

    private static func combineText(in attributed: NSAttributedString, source: ReaderEPUBText,
                                    styles: [[Int]: Style], scopes: [[Int]: [Int]], excluding horizontal: [Range<Int>]) throws -> [CombinedText] {
        let text = source.string as NSString
        let runs = source.plainTextRuns()
        let owners = runs.map { Array($0.path.dropLast()) }
        func isDigit(_ offset: Int) -> Bool { (0x30...0x39).contains(text.character(at: offset)) }
        var groups: [CombinedText] = []
        var excluded = 0
        for index in runs.indices {
            try Task.checkCancellation()
            let owner = owners[index]
            guard let rule = styles[owner]?.combination, let scope = scopes[owner] else { continue }
            let range = runs[index].range
            while excluded < horizontal.count, horizontal[excluded].upperBound <= range.lowerBound { excluded += 1 }
            if excluded < horizontal.count, horizontal[excluded].overlaps(range) { continue }
            let joinedBefore = index > 0 && runs[index - 1].range.upperBound == range.lowerBound && scopes[owners[index - 1]] == scope
            let joinedAfter = index + 1 < runs.count && runs[index + 1].range.lowerBound == range.upperBound && scopes[owners[index + 1]] == scope
            switch rule {
            case .all:
                // A horizontal composition cannot cross an inline box or paragraph boundary.
                guard !joinedBefore, !joinedAfter else { continue }
                var start = range.lowerBound
                for end in range.lowerBound...range.upperBound where end == range.upperBound || text.character(at: end) == 0x0a {
                    var lower = start
                    var upper = end
                    let blanks: Set<UInt16> = [0x09, 0x0c, 0x0d, 0x20]
                    while lower < upper, blanks.contains(text.character(at: lower)) { lower += 1 }
                    while upper > lower, blanks.contains(text.character(at: upper - 1)) { upper -= 1 }
                    if let item = combinedLine(in: attributed, range: lower..<upper) { groups.append(item) }
                    start = end + 1
                }
            case .digits(let limit):
                var offset = range.lowerBound
                while offset < range.upperBound {
                    let start = offset
                    let digit = isDigit(offset)
                    repeat { offset += 1 } while offset < range.upperBound && isDigit(offset) == digit
                    guard digit, offset - start <= limit,
                          !(start == range.lowerBound && joinedBefore && isDigit(start - 1)),
                          !(offset == range.upperBound && joinedAfter && isDigit(offset)) else { continue }
                    if let item = combinedLine(in: attributed, range: start..<offset) { groups.append(item) }
                }
            }
        }
        return groups
    }

    private static func combinedLine(in attributed: NSAttributedString, range: Range<Int>) -> CombinedText? {
        guard !range.isEmpty else { return nil }
        let text = NSMutableAttributedString(attributedString: attributed.attributedSubstring(from: NSRange(range)))
        let font = text.attribute(.init(kCTFontAttributeName as String), at: 0, effectiveRange: nil) as! CTFont
        let em = CTFontGetSize(font)
        let full = NSRange(location: 0, length: text.length)
        for key in [kCTKernAttributeName, kCTTrackingAttributeName, kCTParagraphStyleAttributeName, kCTUnderlineStyleAttributeName,
                    kCTUnderlineColorAttributeName] {
            text.removeAttribute(.init(key as String), range: full)
        }
        text.addAttribute(.init(kCTVerticalFormsAttributeName as String), value: false, range: full)
        let line = CTLineCreateWithAttributedString(text)
        let advance = CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil))
        let ink = CTLineGetBoundsWithOptions(line, .useGlyphPathBounds)
        guard advance.isFinite, advance > 0, !ink.isEmpty, !ink.isInfinite else { return nil }
        let left = min(0, ink.minX)
        let right = max(advance, ink.maxX)
        let scale = CGSize(width: min(1, em / (right - left)), height: min(1, em / ink.height))
        let origin = CGPoint(x: -(left + right) * scale.width / 2, y: ink.midY * scale.height)
        return .init(source: range, line: line, em: em, origin: origin, scale: scale)
    }

    private static func orientVerticalRuns(in text: NSMutableAttributedString, excluding horizontal: [Range<Int>] = []) {
        // Core Text draws vertical forms upright. Keep common Latin, Hebrew and Arabic
        // runs sideways while leaving East Asian vertical variants and emoji upright.
        let key = NSAttributedString.Key(kCTVerticalFormsAttributeName as String)
        let fontKey = NSAttributedString.Key(kCTFontAttributeName as String)
        var lifts: [LatinGlyph: CGFloat] = [:]
        var start: Int?
        var offset = 0
        var excluded = 0
        for character in text.string {
            let scalar = character.unicodeScalars.first?.value ?? 0
            let length = character.utf16.count
            while excluded < horizontal.count, horizontal[excluded].upperBound <= offset { excluded += 1 }
            let isHorizontal = excluded < horizontal.count && horizontal[excluded].contains(offset)
            let sideways = !isHorizontal && character != "\n" && ((0x20...0x024f).contains(scalar) || (0x0590...0x08ff).contains(scalar))
            if sideways, start == nil { start = offset }
            else if !sideways, let lower = start {
                text.addAttribute(key, value: false, range: NSRange(lower..<offset))
                start = nil
            }
            // Move the whole grapheme so a decomposed accent follows its base glyph.
            if !isHorizontal, (0x61...0x024f).contains(scalar), character.isLowercase,
               let value = text.attribute(fontKey, at: offset, effectiveRange: nil) {
                let font = value as! CTFont
                let glyph = LatinGlyph(font: ObjectIdentifier(font), scalar: UInt16(scalar))
                let lift = lifts[glyph] ?? Self.descenderLift(glyph.scalar, font: font)
                lifts[glyph] = lift
                if lift > 0 {
                    text.addAttribute(verticalDescenderLift, value: lift, range: NSRange(location: offset, length: length))
                }
            }
            offset += length
        }
        if let start { text.addAttribute(key, value: false, range: NSRange(start..<offset)) }
        for range in horizontal { text.addAttribute(key, value: false, range: NSRange(range)) }
    }

    private static let kernAttribute = NSAttributedString.Key(kCTKernAttributeName as String)
    private static let trackingAttribute = NSAttributedString.Key(kCTTrackingAttributeName as String)

    private static func applyWordSpacing(to text: NSMutableAttributedString, source: ReaderEPUBText, offset: Int = 0,
                                         spacings: [[Int]: CGFloat], scale: CGFloat) throws {
        guard !spacings.isEmpty else { return }
        let string = text.string as NSString
        var start = 0
        while start < string.length {
            try Task.checkCancellation()
            let space = string.rangeOfCharacter(from: wordSpaces, range: NSRange(start..<string.length))
            guard space.location != NSNotFound else { break }
            start = NSMaxRange(space)
            // A collapsed space can be emitted inside the next element while belonging to the preceding source text.
            guard let point = source.sourcePoint(at: offset + space.location, affinity: .after),
                  let spacing = spacings[Array(point.path.dropLast())] else { continue }
            let kern = text.attribute(kernAttribute, at: space.location, effectiveRange: nil) as? CGFloat
            let key = kern == 0 ? trackingAttribute : kernAttribute
            let existing = text.attribute(key, at: space.location, effectiveRange: nil) as? CGFloat ?? 0
            text.addAttribute(key, value: existing + spacing * scale, range: space)
        }
    }

    static func svgWritingMode(in text: NSAttributedString, at offset: Int) -> ReaderEPUBWritingMode {
        guard (0..<text.length).contains(offset),
              let mode = text.attribute(localWritingMode, at: offset, effectiveRange: nil) as? String else { return .horizontal }
        return ReaderEPUBWritingMode(rawValue: mode) ?? .horizontal
    }

    private static func formatSVGVerticalForms(in text: NSMutableAttributedString) {
        let forms = NSAttributedString.Key(kCTVerticalFormsAttributeName as String)
        let source = text.string as NSString
        var changes: [(range: NSRange, native: Bool, upright: Bool)] = []
        text.enumerateAttribute(svgOrientation, in: NSRange(location: 0, length: text.length)) { value, range, _ in
            guard let value = value as? String, let orientation = SVGTextOrientation(rawValue: value) else { return }
            if orientation == .sideways {
                changes.append((range, false, false))
                return
            }
            var offset = range.location
            while offset < NSMaxRange(range) {
                let end = min(NSMaxRange(range), NSMaxRange(source.rangeOfComposedCharacterSequence(at: offset)))
                let span = NSRange(offset..<end)
                let character = source.substring(with: span)
                let native = verticalVariants.firstMatch(in: character, range: NSRange(location: 0, length: span.length)) != nil
                let upright = orientation == .upright && !native
                if let last = changes.last, NSMaxRange(last.range) == offset, last.native == native, last.upright == upright {
                    changes[changes.count - 1].range.length += span.length
                } else {
                    changes.append((span, native, upright))
                }
                offset = end
            }
        }
        for change in changes {
            text.addAttribute(forms, value: change.native, range: change.range)
            if change.upright { text.addAttribute(svgUprightGlyph, value: true, range: change.range) }
        }
    }

    private static func descenderLift(_ scalar: UInt16, font: CTFont) -> CGFloat {
        var character = scalar
        var glyph: CGGlyph = 0
        guard CTFontGetGlyphsForCharacters(font, &character, &glyph, 1), glyph != 0 else { return 0 }
        let bounds = CTFontGetBoundingRectsForGlyphs(font, .horizontal, &glyph, nil, 1)
        let em = CTFontGetSize(font)
        let descent = -bounds.minY
        // Ignore tiny optical overshoots on round letters and keep the optical lift subtle.
        guard descent.isFinite, descent > em * 0.04 else { return 0 }
        return min(descent * 0.75, em * 0.15)
    }

    private static func resolvedStyle(for element: ReaderEPUBChapter.Element, declarations: [String: String],
                                      inherited: Style, fixed: Bool, baseSize: CGFloat) -> Style {
        let svg = fixed && element.namespace == ReaderEPUBMarkup.svgNamespace
        var style = defaultStyle(for: element, inherited: inherited)
        var values = declarations
        if svg {
            let properties = element.attributes.filter {
                ["font-family", "font-size", "font-style", "font-weight", "font-kerning", "font-feature-settings",
                 "font-variant-ligatures", "direction", "letter-spacing", "word-spacing",
                 "writing-mode", "text-orientation", "glyph-orientation-vertical", "text-decoration",
                 "fill", "fill-opacity", "color", "pointer-events", "visibility"].contains($0.key) || svgStrokeProperties.contains($0.key)
            }
            values = properties.merging(values) { _, new in new }
            style.svgPointerEvents = .resolve(values["pointer-events"], inheriting: inherited.svgPointerEvents)
            style.svgVisible = ReaderEPUBFixedPage.svgVisibility(values["visibility"], inheriting: inherited.svgVisible)
            for key in ["font-size", "letter-spacing", "word-spacing"] {
                if let value = values[key], Double(value) != nil { values[key] = value + "px" }
            }
            let orientation = values["text-orientation"]?.lowercased()
            let legacy = values["glyph-orientation-vertical"]?.lowercased()
            if let orientation = orientation.flatMap(SVGTextOrientation.init(rawValue:)) {
                style.svgOrientation = orientation
            } else if orientation == "initial" || orientation == "revert" || orientation == "revert-layer" {
                style.svgOrientation = .mixed
            } else if orientation == nil {
                switch legacy {
                case "0", "0deg": style.svgOrientation = .upright
                case "90", "90deg": style.svgOrientation = .sideways
                case "auto", "initial": style.svgOrientation = .mixed
                default: break
                }
            }
            if let fill = values["fill"], fill != "inherit", fill != "unset" {
                style.svgFill = fill == "initial" ? "black" : fill
            } else { style.svgFill = inherited.svgFill ?? "black" }
            style.svgFillOpacity = values["fill-opacity"].flatMap {
                $0 == "unset" ? inherited.svgFillOpacity : ReaderEPUBFixedPage.svgOpacity($0, inheriting: inherited.svgFillOpacity)
            } ?? inherited.svgFillOpacity
            for key in svgStrokeProperties {
                let value = values[key]
                if value == "initial" || (key == "vector-effect" && value != "inherit") {
                    style.svgStroke[key] = key == "vector-effect" && value == "non-scaling-stroke" ? value : nil
                } else if let value, value != "inherit", value != "unset" {
                    style.svgStroke[key] = value
                }
            }
            style.underline = inherited.underline
        }
        apply(values, to: &style, inherited: inherited, baseSize: baseSize)
        // Reflow flattens nested lists into paragraphs. Carry the list boxes' leading
        // padding so a hanging first line stays inside the column.
        if !fixed, style.mode == .horizontal, ["ol", "ul", "li"].contains(element.name) {
            let edge = style.direction == .rightToLeft ? "padding-right" : "padding-left"
            if let value = values[edge], let padding = spacingLength(value, em: style.size, rem: baseSize),
               padding.isFinite, padding > 0 {
                style.listInset = min(inherited.listInset + padding, baseSize * 6)
            }
        }
        if fixed {
            let xmlSpace = element.attributes["xml:space"] ?? element.attributes["{http://www.w3.org/XML/1998/namespace}space"]
            style.svgWhitespace = .resolve(css: values["white-space"], xml: xmlSpace, inherited: inherited.svgWhitespace)
            switch (values["overflow-wrap"] ?? values["word-wrap"])?.lowercased() {
            case "anywhere", "break-word": style.svgWrapPolicy.insert(.emergency)
            case "initial", "normal": style.svgWrapPolicy.remove(.emergency)
            default: break
            }
            switch values["word-break"]?.lowercased() {
            case "break-all":
                style.svgWrapPolicy.remove(.keepAll)
                style.svgWrapPolicy.insert(.breakAll)
            case "keep-all":
                style.svgWrapPolicy.remove(.breakAll)
                style.svgWrapPolicy.insert(.keepAll)
            case "break-word":
                style.svgWrapPolicy.subtract([.keepAll, .breakAll])
                style.svgWrapPolicy.insert(.emergency)
            case "initial", "normal": style.svgWrapPolicy.subtract([.keepAll, .breakAll])
            default: break
            }
        }
        if svg, !ReaderEPUBMarkup.svgTextRoots.contains(element.name), inherited.svgBaseline.inText { style.mode = inherited.mode }
        if svg, let authoredSize = values["font-size"],
           let size = length(authoredSize, em: inherited.size, rem: baseSize), size > 0, size <= 32_768 {
            style.size = size
        }
        if let spacing = values["letter-spacing"]?.lowercased() {
            if spacing == "normal" || spacing == "initial" { style.letterSpacing = nil }
            else if let points = spacingLength(spacing, em: style.size, rem: baseSize) { style.letterSpacing = points }
        }
        if let spacing = values["word-spacing"]?.lowercased() {
            if spacing == "normal" || spacing == "initial" { style.wordSpacing = 0 }
            else if let points = spacingLength(spacing, em: style.size, rem: baseSize), abs(points) <= 32_768 {
                style.wordSpacing = points
            }
        }
        if fixed, let color = values["color"], ReaderEPUBCSSColor.resolve(color) != nil { style.color = color }
        return style
    }

    static func supportsSVGBaseline(_ properties: [String: String]) -> Bool {
        let defaults = ["inherit", "initial", "unset", "revert", "revert-layer"]
        for name in ["dominant-baseline", "alignment-baseline"] {
            guard let value = properties[name] else { continue }
            if !(defaults.contains(value) || SVGBaseline(value) != nil || (name == "alignment-baseline" && value == "baseline")) {
                return false
            }
        }
        guard let shift = properties["baseline-shift"] else { return true }
        return (defaults + ["baseline", "super", "sub"]).contains(shift)
            || svgShiftInUserUnits(shift) != nil || ReaderEPUBCSSMeasurement(shift) != nil
    }

    private static func svgShiftInUserUnits(_ value: String) -> CGFloat? {
        guard let points = Double(value), abs(points) <= 32_768 else { return nil }
        return CGFloat(points)
    }

    private static func resolveSVGBaseline(for element: ReaderEPUBChapter.Element, declarations: [String: String],
                                           inherited: Style, style: inout Style, font: (Style) -> CTFont,
                                           height: (SVGBaseline, CTFont) -> CGFloat) {
        func property(_ key: String) -> String? {
            (declarations[key] ?? element.attributes[key])?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        }
        if let lineHeight = property("line-height") {
            if ["normal", "initial", "revert", "revert-layer"].contains(lineHeight) {
                style.svgBaseline.lineHeight = .normal
            } else if let multiple = Double(lineHeight), multiple.isFinite, multiple >= 0 {
                style.svgBaseline.lineHeight = .multiple(min(CGFloat(multiple), 64))
            } else if let length = ReaderEPUBCSSMeasurement(lineHeight, nonnegative: true) {
                style.svgBaseline.lineHeight = .points(length.resolve(relative: style.size, em: style.size))
            }
        }
        guard element.namespace == ReaderEPUBMarkup.svgNamespace else { return }
        let authoredDominant = property("dominant-baseline")
        if let value = authoredDominant {
            if ["auto", "initial", "revert", "revert-layer"].contains(value) { style.svgBaseline.dominant = nil }
            else if let baseline = SVGBaseline(value) { style.svgBaseline.dominant = baseline }
        }
        let root = ReaderEPUBMarkup.svgTextRoots.contains(element.name)
        guard root || inherited.svgBaseline.inText else { return }
        style.svgBaseline.inText = true
        let changesDominant = authoredDominant.map { SVGBaseline($0) != nil || ["initial", "revert", "revert-layer"].contains($0) } ?? false
        if root || changesDominant { style.svgBaseline.alignment = nil }
        if let value = property("alignment-baseline"), value != "inherit" {
            style.svgBaseline.alignment = value == "auto" ? nil : SVGBaseline(value)
        }
        let automatic: SVGBaseline = style.mode == .horizontal ? .alphabetic : .central
        let alignment = style.svgBaseline.alignment ?? style.svgBaseline.dominant ?? automatic
        let shift = property("baseline-shift")
        let own: CGFloat
        switch shift {
        case "inherit":
            own = inherited.svgBaseline.ownShift
        case "sub", "super":
            let superscript = shift == "super"
            let parent = font(inherited)
            let size = CTFontGetSize(parent)
            let fallback = superscript ? size / 3 : size / 5
            let offset = superscript ? 24 : 16
            if let data = CTFontCopyTable(parent, CTFontTableTag(kCTFontTableOS2), []), CFDataGetLength(data) > offset + 1,
               let bytes = CFDataGetBytePtr(data), CTFontGetUnitsPerEm(parent) > 0 {
                let units = Int16(bitPattern: UInt16(bytes[offset]) << 8 | UInt16(bytes[offset + 1]))
                let distance = CGFloat(units) * size / CGFloat(CTFontGetUnitsPerEm(parent))
                own = (superscript ? 1 : -1) * (distance > 0 ? distance : fallback)
            } else {
                own = superscript ? fallback : -fallback
            }
        default:
            if let shift, let points = svgShiftInUserUnits(shift) {
                own = points
            } else if let shift, let amount = ReaderEPUBCSSMeasurement(shift) {
                let current = font(style)
                own = amount.resolve(relative: style.svgBaseline.lineHeight.points(in: current), em: CTFontGetSize(current))
            } else { own = 0 }
        }
        style.svgBaseline.ownShift = own
        style.svgBaseline.shift = inherited.svgBaseline.shift + own
        let baselineHeight = alignment == automatic ? 0 : height(alignment, font(style)) - height(automatic, font(style))
        // A positive CSS shift moves the glyph toward the over edge of the line.
        style.svgBaseline.offset = baselineHeight - style.svgBaseline.shift
    }

    private static func defaultStyle(for element: ReaderEPUBChapter.Element, inherited: Style) -> Style {
        var style = inherited
        if element.link != nil {
            style.link = true
            style.underline = true
        }
        style.language = element.language ?? inherited.language
        switch element.attributes["dir"]?.lowercased() {
        case "rtl": style.direction = .rightToLeft
        case "ltr": style.direction = .leftToRight
        case "auto": style.direction = .natural
        default: break
        }
        switch element.name {
        case "b", "strong", "th": style.bold = true
        case "em", "i", "cite", "dfn", "var": style.italic = true
        case "u", "ins": style.underline = true
        case "code", "kbd", "samp", "pre": style.monospace = true
        case "small": style.size *= 0.85
        case "h1", "h2", "h3", "h4", "h5", "h6":
            style.bold = true
            let rank = Int(element.name.suffix(1)) ?? 6
            style.size *= [1.9, 1.55, 1.3, 1.15, 1.0, 0.93][rank - 1]
        default: break
        }
        return style
    }

    private static func apply(_ declarations: [String: String], to style: inout Style, inherited: Style, baseSize: CGFloat) {
        if let family = declarations["font-family"] {
            style.fontFamilies = ReaderEPUBCSS.families(family)
            style.monospace = false
        }
        if let size = declarations["font-size"], let points = length(size, em: inherited.size, rem: baseSize) {
            style.size = min(max(points, 5), 144)
        }
        if let weight = declarations["font-weight"] {
            switch weight.lowercased() {
            case "bold", "bolder": style.bold = true
            case "normal", "lighter": style.bold = false
            default: if let weight = Int(weight) { style.bold = weight >= 600 }
            }
        }
        switch declarations["font-style"]?.lowercased() {
        case "italic", "oblique": style.italic = true
        case "normal": style.italic = false
        default: break
        }
        switch declarations["font-kerning"]?.lowercased() {
        case "none": style.disablesFontKerning = true
        case "auto", "normal", "initial": style.disablesFontKerning = false
        default: break
        }
        if let value = declarations["font-variant-ligatures"],
           let features = ReaderEPUBCSS.fontFeatures(value, property: "font-variant-ligatures") {
            style.ligatureFeatures = features
        }
        if let value = declarations["font-feature-settings"],
           let features = ReaderEPUBCSS.fontFeatures(value, property: "font-feature-settings") {
            style.fontFeatures = features
        }
        if let decoration = declarations["text-decoration-line"] ?? declarations["text-decoration"] {
            style.underline = decoration.lowercased().split(whereSeparator: \.isWhitespace).contains("underline")
        }
        if let height = declarations["line-height"] {
            if height == "normal" { style.lineHeight = nil }
            else if let multiple = Double(height), multiple.isFinite, multiple > 0 { style.lineHeight = min(multiple * style.size, 432) }
            else if let points = length(height, em: style.size, rem: baseSize), points > 0 { style.lineHeight = min(points, 432) }
        }
        switch declarations["direction"]?.lowercased() {
        case "rtl": style.direction = .rightToLeft
        case "ltr": style.direction = .leftToRight
        default: break
        }
        if let indent = declarations["text-indent"]?.lowercased() {
            if ["initial", "revert", "revert-layer"].contains(indent) { style.firstLineIndent = 0 }
            else if !indent.contains("%"), let length = ReaderEPUBCSSMeasurement(indent) {
                style.firstLineIndent = length.resolve(relative: 0, em: style.size, rem: baseSize)
            }
        }
        switch declarations["text-align"]?.lowercased() {
        case "center": style.alignment = .center
        case "justify": style.alignment = .justified
        case "left": style.alignment = .left
        case "right": style.alignment = .right
        case "start": style.alignment = .natural
        case "end": style.alignment = style.direction == .rightToLeft ? .left : .right
        default: break
        }
        style.mode = ReaderEPUBWritingMode.authored(ReaderEPUBWritingMode.cssValue(in: declarations)) ?? style.mode
        if let combine = declarations["text-combine-upright"] ?? declarations["-epub-text-combine"] ?? declarations["-webkit-text-combine"] {
            if ["none", "initial"].contains(combine.lowercased()) { style.combination = nil }
            else if let value = Combination(combine) { style.combination = value }
        }
    }

    private static func length(_ value: String, em: CGFloat, rem: CGFloat) -> CGFloat? {
        for (suffix, scale) in [("rem", rem), ("em", em), ("px", 1), ("pt", 4.0 / 3), ("%", em / 100)] where value.hasSuffix(suffix) {
            guard let number = Double(value.dropLast(suffix.count)), number.isFinite else { return nil }
            return number * scale
        }
        return value == "0" ? 0 : nil
    }

    private static func spacingLength(_ value: String, em: CGFloat, rem: CGFloat) -> CGFloat? {
        guard !value.contains("%") else { return nil }
        if let points = length(value, em: em, rem: rem) { return points }
        return ReaderEPUBCSSMeasurement(value)?.resolve(relative: 0, em: em, rem: rem)
    }

    private static func styledFont(for style: Style, appearance: ReaderWebAppearance,
                                   fonts: inout [FontKey: FontFamily], embedded: inout EmbeddedFonts) -> FontFamily {
        let scale = CGFloat(min(max(appearance.textSize, ReaderWebAppearance.textSizes.lowerBound), ReaderWebAppearance.textSizes.upperBound)) / 100
        let size = style.size * scale
        let families: [String]
        if style.monospace { families = ["monospace"] }
        else {
            switch appearance.font {
            case .publication: families = style.fontFamilies
            case .serif: families = ["serif"]
            case .sansSerif: families = ["sans-serif"]
            }
        }
        let key = FontKey(size: size, families: families, bold: style.bold, italic: style.italic,
                          useEmbeddedFonts: appearance.font == .publication && !style.monospace,
                          features: style.ligatureFeatures.merging(style.fontFeatures) { _, lowLevel in lowLevel })
        let font = fonts[key] ?? makeFont(key, embedded: &embedded)
        fonts[key] = font
        return font
    }

    private static func attributes(for style: Style, mode: ReaderEPUBWritingMode, appearance: ReaderWebAppearance,
                                   paragraph: CTParagraphStyle, fonts: inout [FontKey: FontFamily],
                                   embedded: inout EmbeddedFonts) -> [NSAttributedString.Key: Any] {
        let scale = CGFloat(min(max(appearance.textSize, ReaderWebAppearance.textSizes.lowerBound), ReaderWebAppearance.textSizes.upperBound)) / 100
        let family = styledFont(for: style, appearance: appearance, fonts: &fonts, embedded: &embedded)
        let font = family.primary
        let size = CTFontGetSize(font)
        let spacing: CGFloat? = switch appearance.letterSpacing {
        case .publication: style.letterSpacing.map { min(max($0 * scale, -size / 4), size) }
        case .tight: -size * 0.025
        case .regular: 0
        case .wide: size * 0.055
        }
        let fillsWithSVG = ReaderEPUBFixedPage.isSVGPaintReference(style.svgFill)
        let color: String? = switch style.svgFill {
        case let fill? where ReaderEPUBCSSColor.isCurrent(fill): style.color ?? "black"
        case "none": "transparent"
        case _ where fillsWithSVG: "transparent"
        case let fill?: fill
        case nil: style.color
        }
        let textColor = ReaderEPUBCSSColor.resolve(color)
            ?? (style.link ? linkColor(appearance.theme) : foreground(appearance.theme))
        let fill = style.svgFillOpacity == 1 ? textColor
            : textColor.copy(alpha: textColor.alpha * style.svgFillOpacity) ?? textColor
        var attributes: [NSAttributedString.Key: Any] = [
            .init(kCTFontAttributeName as String): font,
            fontFamily: family,
            .init(kCTForegroundColorAttributeName as String): fill,
            .init(kCTVerticalFormsAttributeName as String): mode != .horizontal,
            .init(kCTParagraphStyleAttributeName as String): paragraph,
            .init(kCTUnderlineStyleAttributeName as String): style.underline ? CTUnderlineStyle.single.rawValue : 0
        ]
        if style.suppressesKerning(in: mode) {
            // A zero kern suppresses font pairs while tracking still supplies authored spacing.
            attributes[kernAttribute] = 0
            if let spacing { attributes[trackingAttribute] = spacing }
        } else if let spacing {
            attributes[kernAttribute] = spacing
        }
        if let language = style.language { attributes[.init(kCTLanguageAttributeName as String)] = language }
        if style.svgFill != nil {
            var painting: [String: String] = [:]
            if let stroke = style.svgStroke["stroke"], stroke != "none" {
                painting = style.svgStroke
            }
            if fillsWithSVG {
                painting["fill"] = style.svgFill
                painting["fill-opacity"] = String(Double(style.svgFillOpacity))
            }
            if !painting.isEmpty { painting["color"] = style.color }
            // A plain tspan must clear the paint installed by its parent.
            attributes[svgPaint] = painting as NSDictionary
        }
        if style.svgBaseline.inText {
            let painted = style.svgFill != "none" || style.svgStroke["stroke"].map { $0 != "none" } == true
            attributes[svgPointerDisabled] = !style.svgPointerEvents.admits(visible: style.svgVisible, painted: painted)
            attributes[svgHidden] = !style.svgVisible
            attributes[svgBaselineOffset] = style.svgBaseline.offset
            attributes[svgLineHeight] = style.svgBaseline.lineHeight.points(in: font)
            attributes[svgWhitespace] = style.svgWhitespace.rawValue
            attributes[svgWrapPolicy] = style.svgWrapPolicy.rawValue
            attributes[localWritingMode] = mode.rawValue
            attributes[svgOrientation] = mode == .horizontal ? "horizontal" : style.svgOrientation.rawValue
        }
        return attributes
    }

    private static func makeFont(_ key: FontKey, embedded: inout EmbeddedFonts) -> FontFamily {
        var choices: [FontChoice] = []
        for family in key.families {
            if key.useEmbeddedFonts, let authored = embedded.fonts(for: family, key: key) {
                choices.append(contentsOf: authored)
            } else if let font = installedFont(for: family, key: key) {
                choices.append(FontChoice(font))
            }
        }
        func systemFont() -> CTFont {
            installedFont(for: "serif", key: key) ?? CTFontCreateWithName("Georgia" as CFString, key.size, nil)
        }
        guard !choices.isEmpty else { return FontFamily(primary: systemFont()) }
        // Use the space face for line metrics. The cluster pass retains the full authored order.
        let metricsIndex = choices.firstIndex(where: \.providesSpaceMetrics) ?? 0
        let metrics = choices[metricsIndex]
        if metrics.embedded, isEmbeddedSerif(metrics.font), let serif = installedFont(for: "TimesNewRomanPSMT", key: key) {
            choices.append(FontChoice(serif, restricting: phoneticLetters))
        }
        // Enforce subset coverage in the cluster pass before Core Text can choose a system substitute.
        let cascade = choices.enumerated().compactMap { index, face in
            index == metricsIndex || face.restricted ? nil : CTFontCopyFontDescriptor(face.font)
        }
        let font: CTFont
        if cascade.isEmpty {
            font = metrics.font
        } else {
            let descriptor = CTFontDescriptorCreateWithAttributes(
                [kCTFontCascadeListAttribute as String: cascade] as CFDictionary)
            font = CTFontCreateCopyWithAttributes(metrics.font, 0, nil, descriptor)
        }
        return FontFamily(primary: font, primaryFace: metrics.font, choices: choices, systemFallback: metrics.restricted ? systemFont() : nil)
    }

    private static func applyFontFallbacks(to text: NSMutableAttributedString) {
        let fontKey = NSAttributedString.Key(kCTFontAttributeName as String)
        let source = text.string as NSString
        var changes: [(NSRange, CTFont)] = []
        text.enumerateAttribute(fontFamily, in: NSRange(location: 0, length: source.length)) { value, range, stop in
            guard !Task.isCancelled else {
                stop.pointee = true
                return
            }
            guard let family = value as? FontFamily, family.choices.count > 1 || family.systemFallback != nil else { return }
            // Ruby and other inline runs can change size within one font family.
            // Attribute ranges remain valid until the deferred replacements below.
            var fontRange = NSRange(location: 0, length: 0)
            var currentFont: CTFont?
            // A subset earlier in the cascade can override the face used for space metrics.
            let first = family.choices.first
            let primaryCoverage = first?.font === family.primaryFace ? first?.coverage : nil
            var offset = range.location
            while offset < NSMaxRange(range) {
                if offset.isMultiple(of: 256), Task.isCancelled {
                    stop.pointee = true
                    break
                }
                // The previous full cluster established this boundary. Look beyond the font
                // range as a combining mark or variation selector may start the next run.
                if let primaryCoverage, currentFont === family.primary, offset < NSMaxRange(fontRange) {
                    let unit = source.character(at: offset)
                    if (0x20...0x7e).contains(unit), offset + 1 < source.length,
                       source.character(at: offset + 1) < 0x80,
                       primaryCoverage.contains(Unicode.Scalar(UInt8(unit))) {
                        offset += 1
                        continue
                    }
                }
                let cluster = source.rangeOfComposedCharacterSequence(at: offset)
                offset = NSMaxRange(cluster)
                guard cluster.location >= range.location, offset <= NSMaxRange(range) else { continue }
                let choice: FontChoice?
                if cluster.length == 1, let scalar = Unicode.Scalar(source.character(at: cluster.location)) {
                    choice = family.choices.first { $0.coverage.contains(scalar) }
                } else {
                    // A decomposed accent or emoji sequence must use one face for the whole cluster.
                    let characters = source.substring(with: cluster)
                    let original = characters.unicodeScalars
                    let composed = characters.precomposedStringWithCanonicalMapping.unicodeScalars
                    choice = family.choices.first {
                        original.allSatisfy($0.coverage.contains) || composed.allSatisfy($0.coverage.contains)
                    }
                }
                guard let selected = choice?.font ?? family.systemFallback else { continue }
                if cluster.location >= NSMaxRange(fontRange) {
                    currentFont = text.attribute(fontKey, at: cluster.location, effectiveRange: &fontRange).map { $0 as! CTFont }
                }
                guard let current = currentFont else { continue }
                let font = selected === family.primaryFace || selected == family.primaryFace ? family.primary : selected
                if font === current { continue }
                let size = CTFontGetSize(current)
                let sized = CTFontGetSize(font) == size ? font : CTFontCreateCopyWithAttributes(font, size, nil, nil)
                guard sized != current else { continue }
                // Keep cluster selection intact, but apply adjacent replacements in one edit.
                if let last = changes.last, NSMaxRange(last.0) == cluster.location, last.1 === sized {
                    changes[changes.count - 1].0.length += cluster.length
                } else {
                    changes.append((cluster, sized))
                }
            }
        }
        for (range, font) in changes { text.addAttribute(fontKey, value: font, range: range) }
    }

    private static func installedFont(for family: String, key: FontKey) -> CTFont? {
        let name: String
        switch family.lowercased() {
        case "serif": name = "Georgia"
        case "sans-serif", "system-ui": name = "Helvetica Neue"
        case "monospace": name = "Menlo"
        default: name = family
        }
        var font = CTFontCreateWithName(name as CFString, key.size, nil)
        guard [CTFontCopyPostScriptName(font), CTFontCopyFamilyName(font), CTFontCopyFullName(font)].contains(where: {
            ($0 as String).caseInsensitiveCompare(name) == .orderedSame
        }) else { return nil }
        var traits: CTFontSymbolicTraits = []
        if key.bold { traits.insert(.boldTrait) }
        if key.italic { traits.insert(.italicTrait) }
        if !traits.isEmpty {
            font = CTFontCreateCopyWithSymbolicTraits(font, 0, nil, traits, traits) ?? font
        }
        return settingFeatures(key.features, on: font)
    }

    private static let phoneticLetters = CharacterSet(charactersIn: "\u{0250}"..."\u{02af}")
        .union(CharacterSet(charactersIn: "\u{1d00}"..."\u{1dbf}"))

    private static func isEmbeddedSerif(_ font: CTFont) -> Bool {
        guard let data = CTFontCopyTable(font, CTFontTableTag(kCTFontTableOS2), []),
              CFDataGetLength(data) >= 34, let bytes = CFDataGetBytePtr(data) else { return false }
        // The OS/2 table can identify a serif face through its family class or PANOSE Latin Text serif style.
        let familyClass = bytes[30]
        return (1...5).contains(familyClass) || familyClass == 7
            || (familyClass == 0 && bytes[32] == 2 && (2...10).contains(bytes[33]))
    }

    private static func settingFeatures(_ features: [String: Int], on font: CTFont) -> CTFont {
        guard !features.isEmpty else { return font }
        let settings: [[String: Any]] = features.sorted { $0.key < $1.key }.map { tag, value in
            [kCTFontOpenTypeFeatureTag as String: tag, kCTFontOpenTypeFeatureValue as String: value]
        }
        let descriptor = CTFontDescriptorCreateWithAttributes(
            [kCTFontFeatureSettingsAttribute as String: settings] as CFDictionary)
        return CTFontCreateCopyWithAttributes(font, 0, nil, descriptor)
    }

    // Appearance is constant for one typography pass.
    private struct ParagraphKey: Hashable {
        let alignment: CTTextAlignment
        let direction: CTWritingDirection
        let size: CGFloat
        let lineHeight: CGFloat?
        let listInset: CGFloat
        let firstLineIndent: CGFloat
    }

    private static func paragraph(_ style: ParagraphKey, appearance: ReaderWebAppearance) -> CTParagraphStyle {
        let textScale = CGFloat(min(max(appearance.textSize, ReaderWebAppearance.textSizes.lowerBound), ReaderWebAppearance.textSizes.upperBound)) / 100
        var alignment = style.alignment
        var direction = style.direction
        var gap = 6.0 * textScale
        let head = style.listInset * textScale
        let indent = head + style.firstLineIndent * textScale
        var leading = appearance.lineSpacing.additionalLeading(at: style.size, publicationLineHeight: style.lineHeight) * textScale
        return withUnsafePointer(to: &alignment) { alignment in
            withUnsafePointer(to: &direction) { direction in
                withUnsafePointer(to: &gap) { gap in
                    withUnsafePointer(to: &leading) { leading in
                        withUnsafePointer(to: indent) { indent in
                            withUnsafePointer(to: head) { head in
                                let settings = [
                                    CTParagraphStyleSetting(spec: .alignment, valueSize: MemoryLayout<CTTextAlignment>.size, value: alignment),
                                    CTParagraphStyleSetting(spec: .baseWritingDirection, valueSize: MemoryLayout<CTWritingDirection>.size, value: direction),
                                    CTParagraphStyleSetting(spec: .paragraphSpacing, valueSize: MemoryLayout<CGFloat>.size, value: gap),
                                    CTParagraphStyleSetting(spec: .lineSpacingAdjustment, valueSize: MemoryLayout<CGFloat>.size, value: leading),
                                    CTParagraphStyleSetting(spec: .headIndent, valueSize: MemoryLayout<CGFloat>.size, value: head),
                                    CTParagraphStyleSetting(spec: .firstLineHeadIndent, valueSize: MemoryLayout<CGFloat>.size, value: indent)
                                ]
                                return CTParagraphStyleCreate(settings, settings.count)
                            }
                        }
                    }
                }
            }
        }
    }

    static func background(_ theme: ReaderWebAppearance.Theme) -> CGColor {
        switch theme {
        case .light: CGColor(gray: 1, alpha: 1)
        case .paper: CGColor(red: 0.98, green: 0.94, blue: 0.85, alpha: 1)
        case .dark: CGColor(red: 0.10, green: 0.10, blue: 0.12, alpha: 1)
        }
    }

    static func foreground(_ theme: ReaderWebAppearance.Theme) -> CGColor {
        CGColor(gray: theme == .dark ? 0.93 : 0.10, alpha: 1)
    }

    private static func linkColor(_ theme: ReaderWebAppearance.Theme) -> CGColor {
        theme == .dark ? CGColor(red: 0.55, green: 0.76, blue: 1, alpha: 1) : CGColor(red: 0.05, green: 0.30, blue: 0.68, alpha: 1)
    }
}
