/**
 * @file TextContent.swift
 * @brief 收集 SVG `<text>` 子树中的文本字符、空白折叠、分段样式、字体请求及逐字符定位列表。
 */

import Foundation
import GraphicsCore
@_spi(Parsing) @_spi(Values) import CSS

/**
 * @brief 表示同一文本元素内共享样式、字体、路径与超链接上下文的连续字符片段。
 */
struct TextPart {
    /// @brief 该片段在收集后完整文本标量序列中的半开区间。
    var range: Range<Int>
    /// @brief 产生该文本片段的 DOM 元素节点索引。
    let node: Int
    /// @brief 该片段对应的 CSS 计算样式。
    var style: CSSComputedStyle
    var bidi: SVGTextBidi
    /// @brief 该片段求值后的字体请求。
    let font: FontRequest
    /// Accumulated displacement from the text chunk's unshifted baseline.
    let baselineShift: Double
    let baselineTable: TextBaselineTable?
    /// @brief 若位于 `<textPath>` 内部则为该 `<textPath>` 节点索引，否则为 `nil`。
    let pathID: Int?
    let letterSpacing: Double
    let wordSpacing: Double
    let kerning: Double?
    let fontSizeAdjust: Double?
    /// @brief 若位于 `<a>` 超链接内部则为目标链接字符串，否则为 `nil`。
    let link: String?
    var sideways = false
    var joined: TextBlob?

    func shapingFont() throws -> FontRequest {
        let request = try layoutFont()
        return try sideways ? request.oriented(.horizontal) : request
    }

    func layoutFont() throws -> FontRequest {
        guard kerning != nil else { return font }
        var features = font.features.values
        features["kern"] = 0
        features["vkrn"] = 0
        return try FontRequest(descriptor: font.descriptor, size: font.size, style: font.style,
                               language: font.language, script: font.script, features: FontFeatures(features),
                               orientation: font.orientation)
    }
}

/**
 * @brief 记录单个文本标量累加后的绝对定位、相对偏移与旋转角度。
 */
struct CharacterPosition {
    /// @brief 可选的绝对横坐标 `x`、绝对纵坐标 `y`、相对偏移 `dx`/`dy` 及字符旋转弧度 `radians`。
    var x, y, dx, dy, radians: Double?
}

/**
 * @brief 封装单个文本容器节点（`<text>`/`<tspan>`/`<textPath>`/`<a>`）上的字符定位属性数组。
 */
private struct PositionList {
    /// @brief 节点声明的 `x`、`y`、`dx`、`dy` 长度数组及 `rotate` 角度（度）数组。
    let x, y, dx, dy, rotation: [Double]
    /// @brief 该容器在全局收集标量序列中的起始偏移量。
    let start: Int

    /**
     * @brief 从指定 SVG 文本元素解析 `x`、`y`、`dx`、`dy` 与 `rotate` 定位属性列表。
     *
     * @param node 目标 SVG 元素节点。
     * @param user 当前视口的用户坐标尺寸。
     * @param start 该节点在全局文本序列中的起始标量偏移。
     * @throws SVGError 当属性列表长度超限或数值/长度语法非法时抛出。
     */
    init(_ node: Element, user: Size2D, start: Int,
         resolve: (String, String, Double) throws -> Double?) throws {
        func lengths(_ key: String, _ basis: Double) throws -> [Double] {
            guard let raw = node.attributes[key] else { return [] }
            // Only top-level separators start a new character position.
            let tokens = raw.contains("(")
                ? CSSSyntax.components(raw[...], separatedBy: ",").flatMap { CSSSyntax.words(in: $0) }
                : raw.split { $0.isWhitespace || $0 == "," }
            guard tokens.count <= 100_000 else { throw SVGError.limitExceeded }
            var result: [Double] = []
            for token in tokens {
                if let number = Double(token), number.isFinite {
                    result.append(number)
                    continue
                }
                guard let value = try resolve(String(token), key, basis) else { return [] }
                result.append(value)
            }
            return result
        }
        self.start = start
        // textPath positions its content via startOffset. Character lists
        // belong to the enclosing text and descendant tspan elements.
        if node.name == "textPath" {
            x = []
            y = []
            dx = []
            dy = []
            rotation = []
            return
        }
        x = try lengths("x", user.width)
        y = try lengths("y", user.height)
        dx = try lengths("dx", user.width)
        dy = try lengths("dy", user.height)
        do { rotation = try svgNumbers(node.attributes["rotate"] ?? "", limit: 100_000) }
        catch SVGError.invalidGeometry { rotation = [] }
    }

    /**
     * @brief 将当前定位列表中对应偏移处的属性覆写应用到目标字符位置结构。
     *
     * @param offset 字符在全局文本标量序列中的绝对偏移索引。
     * @param pos 待更新的字符定位信息（按外层到内层顺序依次覆盖）。
     */
    func apply(_ offset: Int, to pos: inout CharacterPosition) {
        let i = offset - start
        if i < x.count { pos.x = x[i] }
        if i < y.count { pos.y = y[i] }
        if i < dx.count { pos.dx = dx[i] }
        if i < dy.count { pos.dy = dy[i] }
        if !rotation.isEmpty { pos.radians = rotation[min(i, rotation.count - 1)] * (.pi / 180) }
    }
}

/**
 * @brief 递归遍历 `<text>` 子树，执行空白折叠、文本分块与逐字符定位收集的构建辅助器。
 */
final class TextContent {
    /// @brief 所属的场景构建器实例。
    let builder: SceneBuilder
    /// @brief 当前文本收集对应的 DOM 子树视图。
    let tree: Tree
    /// @brief 当前视口的用户坐标尺寸。
    let user: Size2D
    /// @brief 经空白折叠后拼接而成的完整文本字符串。
    var value = ""
    var inlineSize: Double?
    var lineHeights: [Int: Double] = [:]
    var preservedSpaces = Set<Int>()
    var forcedBreaks = false
    /// @brief 按样式、路径与绝对定位边界切分后的文本片段列表。
    var parts: [TextPart] = []
    /// @brief 与 `value` 中每个 Unicode 标量一一对应的字符定位数组。
    var positions: [CharacterPosition] = []
    private(set) var lengths: [TextLengthScope] = []
    private var paintOwners: [Int: (fill: Int, stroke: Int)] = [:]
    private(set) var styles: [Int: CSSComputedStyle] = [:]
    private var scriptBaselines: [Int: TextBaseline.Script] = [:]
    // Explicit CSS colors bypass the SVG brush but still need the declaring
    // node for opacity and font metrics.
    private struct DecorationSource {
        let node: Int
        let usesPaint: Bool
        var paint: Int? { usesPaint ? node : nil }
        let em: Double
    }
    private var decorationOwners: [Int: [DecorationSource?]] = [:]
    /// @brief 当前遍历祖先栈上的字符定位列表。
    private var lists: [PositionList] = []
    private(set) var rootFontSize = 16.0
    /// @brief 标记上一个输出的字符是否为可折叠空白，用于跨子元素合并连续空白并裁剪尾随空格。
    private var collapsibleSpace = false

    /**
     * @brief 初始化文本内容收集器。
     *
     * @param builder 当前场景构建器。
     * @param user 当前视口的用户坐标尺寸。
     */
    init(_ builder: SceneBuilder, tree: Tree, user: Size2D) {
        self.builder = builder
        self.tree = tree
        self.user = user
    }

    func paintOwner(_ channel: String, at node: Int) -> Int {
        guard let owners = paintOwners[node] else { return node }
        return channel == "fill" ? owners.fill : owners.stroke
    }

    func decorationSources(at node: Int) -> [Int?] { decorationOwners[node]?.map { $0?.paint } ?? [] }

    func decorationDeclaration(at node: Int, layer: Int) -> (em: Double, style: CSSComputedStyle)? {
        guard let sources = decorationOwners[node], sources.indices.contains(layer),
              let source = sources[layer], let style = styles[source.node] else { return nil }
        return (source.em, style)
    }

    func resolvedBaseline(_ table: TextBaselineTable?) -> TextBaselineTable? {
        guard var table, case .script(let owner) = table.baseline else { return table }
        let script = scriptBaselines[owner]
        table.baseline = script?.baseline ?? .alphabetic
        table.scriptTag = script?.tag
        return table
    }

    /**
     * @brief 递归收集指定文本元素及其 `<tspan>`/`<tref>`/`<textPath>`/`<a>` 子节点的文本内容与定位属性。
     *
     * @param id 当前处理的文本节点索引。
     * @param style 当前节点的 CSS 计算样式。
     * @param parent 父节点解析得到的字体请求，用于继承与相对字号计算。
     * @param path 当前生效的 `<textPath>` 节点索引（如有）。
     * @param link 当前生效的超链接目标地址（如有）。
     * @param preserve 继承自祖先的 `xml:space="preserve"` 保留空白标志。
     * @param spacing 父文字片段按声明处字号换算的字距与词距。
     * @param kerning 父文字片段已解析为用户单位的旧式字偶距。
     * @throws SVGError 当嵌套深度、字符总数、片段数超限，或遇到不支持的元素时抛出。
     */
    func collect(_ id: Int, style: CSSComputedStyle, parent: FontRequest, parentSize: Double, path: Int?,
                 link: String?, preserve: Bool, kerning inheritedKerning: Double? = nil,
                 spacing inheritedSpacing: (letter: Double, word: Double)? = nil,
                 baselineShift inheritedShift: Double = 0,
                 dominantBaseline inheritedBaseline: TextBaselineTable? = nil,
                 enclosingBidi: SVGTextBidi? = nil) throws {
        try builder.gradients.charge()
        guard lists.count < 64 else { throw SVGError.limitExceeded }
        let node = tree.nodes[id]
        if style["display"]?.tokens == "none" { return }
        if node.name == "textPath", try builder.textPathTarget(id) == nil { return }
        let parentPaint = node.parent.flatMap { paintOwners[$0] }
        paintOwners[id] = (style.inheritsProperty("fill") ? parentPaint?.fill ?? id : id,
                           style.inheritsProperty("stroke") ? parentPaint?.stroke ?? id : id)
        styles[id] = style
        let referenceText: String?
        if node.name == "tref" {
            guard let value = try builder.referencedText(from: id) else { return }
            referenceText = value
        } else { referenceText = nil }
        let keep = node.preservesXMLSpace ?? preserve
        // unicode-bidi itself is not inherited. Ordinary descendants remain
        // inside the current embedding until they open another one.
        let mode = style["unicode-bidi"]?.tokens.lowercased()
        let bidi: SVGTextBidi
        if let enclosingBidi, mode != "embed", mode != "bidi-override" {
            bidi = enclosingBidi
        } else {
            bidi = SVGTextBidi(rightToLeft: style["direction"]?.tokens.lowercased() == "rtl",
                               overrideDirection: mode == "bidi-override")
        }
        let pre = keep || ["pre", "pre-wrap", "break-spaces"].contains(style["white-space"]?.tokens ?? "")
        let viewport = builder.viewport.size
        let verticalInlineAxis = style.verticalViewportInlineAxis
        func sizeContext(_ size: Double, _ css: CSSComputedStyle) throws -> CSSLengthContext {
            try CSSLengthContext(basis: size, em: size, rem: rootFontSize, ex: size / 2, ch: size / 2,
                                 viewport: viewport, verticalInlineAxis: css.verticalViewportInlineAxis)
        }
        // The synthetic parent of <text> has no computed size. Resolve each
        // declaration once along the instance chain, not at the inheriting leaf.
        var parentSize = parentSize
        let weight = style["font-weight"]?.tokens.lowercased()
        let relativeWeight = weight == "bolder" || weight == "lighter"
        let ancestry = lists.isEmpty && (style["font-size"] != nil || relativeWeight)
            ? try builder.fontStyles(id, style: style, usingSceneAncestry: true) : []
        for (index, ancestor) in ancestry.dropLast().enumerated() {
            if !ancestor.inheritsProperty("font-size"), let value = ancestor["font-size"] {
                let declaration = CSSComputedStyle(values: ["font-size": value])
                parentSize = try declaration.svgTextFont(parent: parent, inheritedSize: parentSize,
                                                         context: sizeContext(parentSize, ancestor)).size
            }
            if index == 0 { rootFontSize = parentSize }
        }
        let context = try sizeContext(parentSize, style)
        var values: [String: (String, String)] = [:]
        for name in ["font-family", "font-size", "font-weight", "font-style", "font-stretch", "font-variant",
                     "font-kerning", "font-variant-ligatures", "font-feature-settings", "font-variation-settings", "writing-mode"] {
            if let item = style[name] { values[name] = item }
        }
        if lists.isEmpty, style.inheritsProperty("font-size") { values["font-size"] = nil }
        // A text root starts with a synthetic parent. Resolve relative weights
        // at their declaring ancestors, including the active use instance.
        if lists.isEmpty, relativeWeight {
            var face = parent
            for ancestor in ancestry {
                guard !ancestor.inheritsProperty("font-weight"), let value = ancestor["font-weight"] else { continue }
                let declaration = CSSComputedStyle(values: ["font-weight": value])
                face = try declaration.svgFont(parent: face, context: context, inheritedLineHeight: nil).request
            }
            values["font-weight"] = (String(face.descriptor.weight), "")
        }
        // svgTextFont accepts unitless SVG sizes. Keep inheritance metadata
        // on spans so a numeric size cannot reapply an inherited bolder/lighter.
        let local = lists.isEmpty ? CSSComputedStyle(values: values) : style
        let inherited = try node.languageAttribute.map { try parent.localized($0) } ?? parent
        let resolved = try local.svgTextFont(parent: inherited, inheritedSize: parentSize, context: context)
        let source = style.decorationLayerSources
        let parentDecorations = node.parent.flatMap { decorationOwners[$0] } ?? []
        // Layers from outside the text subtree still use the CSS color snapshot.
        var decorations = Array<DecorationSource?>(repeating: nil, count: max(0, source.inheritedCount - parentDecorations.count))
        decorations += parentDecorations.prefix(source.inheritedCount)
        if let own = source.ownUsesCurrentColor {
            decorations.append(DecorationSource(node: id, usesPaint: own, em: resolved.size))
        }
        decorationOwners[id] = decorations
        // SVG writing-mode belongs to the text element, not individual spans.
        let font = try lists.isEmpty ? resolved.request : resolved.request.oriented(parent.orientation)
        let pathID = node.name == "textPath" ? id : path
        let target = node.name == "a" ? node.href ?? link : link
        let start = positions.count
        let fontSizeAdjust = style["font-size-adjust"].flatMap { Double($0.tokens) }
        var metrics: ShapeFontLengths?
        var lineMetrics: ShapeFontLengths?
        func fontContext(_ units: Set<String>, _ basis: Double) throws -> CSSLengthContext {
            let em = resolved.size
            if units.isEmpty || em == 0 {
                return try CSSLengthContext(basis: basis, em: em, rem: 16, ex: em / 2, ch: em / 2,
                                            viewport: viewport, verticalInlineAxis: verticalInlineAxis)
            }
            // A font request alone cannot recover inherited line-height.
            // Cache the instance and inline ancestry once per positioning list.
            if units.contains("lh"), let height = style["line-height"], height.tokens.lowercased() != "normal" {
                let lengths = try lineMetrics ?? ShapeFontLengths(
                    styles: builder.fontStyles(id, style: style, usingSceneAncestry: true, inlineStyles: styles),
                    viewport: viewport, shaper: builder.text as? any SVGTextShaper)
                lineMetrics = lengths
                return try lengths.context(for: units, basis: basis, viewport: viewport,
                                           verticalInlineAxis: verticalInlineAxis)
            }
            let lengths = metrics ?? ShapeFontLengths(textFont: font, sizeAdjust: fontSizeAdjust,
                                                      shaper: builder.text as? any SVGTextShaper)
            metrics = lengths
            return try lengths.context(for: units, basis: basis, viewport: viewport,
                                       verticalInlineAxis: verticalInlineAxis)
        }
        func resolveLength(_ expression: CSSNumeric, raw: String, property: String, basis: Double) throws -> Double? {
            do {
                // Root units need the full instance ancestry, including inline styles.
                if !expression.fontUnits.isDisjoint(with: ["rem", "rlh"]) {
                    let resolve = builder.styleLengthResolver(id, style: style, user: user, basis: basis, inlineStyles: styles)
                    return try resolve(raw, property)
                }
                return try expression.resolve(in: fontContext(expression.fontUnits, basis))
            } catch CSSError.invalidEnvironment { return nil }
        }
        func positionLength(_ raw: String, _ property: String, _ basis: Double) throws -> Double? {
            guard let expression = CSSNumeric(raw, allowsViewportUnits: true, allowsFontMetrics: true) else { return nil }
            return try resolveLength(expression, raw: raw, property: property, basis: basis)
        }
        if lists.isEmpty, let raw = style["inline-size"]?.tokens, pathID == nil,
           !["nowrap", "pre"].contains(style["white-space"]?.tokens ?? "") {
            let basis = font.orientation == .horizontal ? user.width : user.height
            if let width = try positionLength(raw, "inline-size", basis), width.isFinite, width > 0 {
                inlineSize = width
            }
        }
        let breaks = pathID == nil && ["pre-line", "pre", "pre-wrap", "break-spaces"].contains(style["white-space"]?.tokens ?? "")
        if inlineSize != nil || breaks, let raw = style["line-height"]?.tokens {
            let height = try Double(raw).map { $0 * resolved.size } ?? positionLength(raw, "line-height", resolved.size)
            if let height, height.isFinite, height >= 0 { lineHeights[id] = height }
        }
        // Each inherited distance can originate on a different group or use
        // instance. Only local declarations use the current span's metrics.
        lazy var outerLength = builder.styleLengthResolver(id, style: style, user: user)
        func spacing(_ property: String, inherited: Double?) throws -> Double? {
            let inherits = style.inheritsProperty(property)
            if !lists.isEmpty, inherits { return inherited }
            guard let raw = style[property]?.tokens else { return nil }
            if let number = Double(raw), number.isFinite { return number }
            let pair = property == "kerning"
            guard pair || !raw.contains("%"),
                  let length = CSSNumeric(raw, allowsViewportUnits: true, allowsFontMetrics: true) else { return nil }
            if inherits, !length.fontUnits.isEmpty {
                do { return try outerLength(raw, property) }
                catch CSSError.invalidEnvironment { return nil }
            }
            return try resolveLength(length, raw: raw, property: property, basis: pair ? user.diagonal : resolved.size)
        }
        // Keep auto distinct from zero, which disables native kerning.
        let kerning = try spacing("kerning", inherited: inheritedKerning)
        let letterSpacing = try spacing("letter-spacing", inherited: inheritedSpacing?.letter) ?? 0
        let wordSpacing = try spacing("word-spacing", inherited: inheritedSpacing?.word) ?? 0
        // SVG baseline shifts apply to text content children. An omitted
        // shift or `baseline` contributes zero to the enclosing offset.
        var baselineShift = inheritedShift
        if !lists.isEmpty, let raw = style["baseline-shift"]?.tokens {
            // Match the EBook SVG fallback in the absence of script offsets in
            // FontMetrics. Use the parent em, even when the span changes size.
            let keyword = raw.lowercased()
            if keyword == "sub" {
                baselineShift -= parentSize / 5
            } else if keyword == "super" {
                baselineShift += parentSize / 3
            } else if let number = Double(raw), number.isFinite {
                baselineShift += number
            } else if let shift = try positionLength(raw, "baseline-shift", resolved.size) {
                baselineShift += shift
            }
        }
        guard baselineShift.isFinite else { throw SVGError.invalidGeometry }
        var dominantBaseline = inheritedBaseline
        var scriptStart: Int?
        do {
            let keyword = style["dominant-baseline"]?.tokens.lowercased()
            let local = lists.isEmpty || !style.inheritsProperty("dominant-baseline")
            if local, keyword == "use-script" {
                dominantBaseline = TextBaselineTable(baseline: .script(id), size: resolved.size, usesScriptDefault: true)
                scriptStart = value.utf8.count
            } else if local, let baseline = TextBaseline(keyword: keyword) {
                dominantBaseline = TextBaselineTable(baseline: baseline, size: resolved.size)
            } else if keyword != "no-change" || !local {
                if local && keyword == "reset-size" || baselineShift != inheritedShift {
                    dominantBaseline?.size = resolved.size
                }
            }
        }
        let alignment = TextBaseline(keyword: style["alignment-baseline"]?.tokens.lowercased())
        let baselineTable = alignment.map { TextBaselineTable(baseline: $0, size: resolved.size) } ?? dominantBaseline
        lists.append(try PositionList(node, user: user, start: start, resolve: positionLength))
        defer { lists.removeLast() }
        func append(_ scalar: Unicode.Scalar) throws {
            guard positions.count < min(100_000, builder.document.limits.visits) else { throw SVGError.limitExceeded }
            if positions.count.isMultiple(of: 256) { try Task.checkCancellation() }
            var position = CharacterPosition()
            for list in lists { list.apply(positions.count, to: &position) }
            // Only relative offsets can displace a glyph normal to a path.
            if pathID != nil {
                if font.orientation == .horizontal { position.y = nil }
                else { position.x = nil }
            }
            positions.append(position)
            value.unicodeScalars.append(scalar)
        }
        func collectRun(_ text: String) throws {
            let lower = positions.count
            for scalar in text.unicodeScalars {
                if breaks && (scalar == "\n" || scalar == "\r") {
                    forcedBreaks = true
                    try append("\n")
                    collapsibleSpace = false
                    continue
                }
                // SVG 1.1 default processing deletes line breaks before
                // collapsing tabs and spaces, including between inline glyphs.
                if !pre && style["white-space"] == nil && (scalar == "\n" || scalar == "\r") { continue }
                let whitespace = scalar == " " || scalar == "\n" || scalar == "\r" || scalar == "\t"
                // Keep a collapsed space in its original style and position
                // list. Deferring it to the next span would consume that span's x/y.
                if whitespace && !pre && (positions.isEmpty || collapsibleSpace || (breaks && value.unicodeScalars.last == "\n")) { continue }
                collapsibleSpace = whitespace && !pre
                if pre && whitespace && (breaks || inlineSize != nil) { preservedSpaces.insert(positions.count) }
                try append(whitespace ? " " : scalar)
            }
            guard resolved.size > 0 else { return }
            if positions.count > lower {
                guard parts.count < 4096 else { throw SVGError.limitExceeded }
                parts.append(TextPart(range: lower..<positions.count, node: id, style: style, bidi: bidi,
                                      font: font, baselineShift: baselineShift, baselineTable: baselineTable,
                                      pathID: pathID, letterSpacing: letterSpacing, wordSpacing: wordSpacing, kerning: kerning,
                                      fontSizeAdjust: fontSizeAdjust, link: target))
            }
        }
        if let referenceText {
            try collectRun(referenceText)
        } else {
            let bytes = node.text.utf8
            var cursor = bytes.startIndex
            for i in 0...node.children.count {
                let previous = i == 0 ? 0 : node.childOffsets[i - 1]
                let end = i == node.children.count ? bytes.endIndex : bytes.index(cursor, offsetBy: node.childOffsets[i] - previous)
                let content = String(decoding: bytes[cursor..<end], as: UTF8.self)
                // Indentation between independently positioned lines must not
                // change the preceding line's middle/end anchor.
                let indent = !pre && !breaks && i > 0 && i < node.children.count &&
                    content.contains("\n") && content.allSatisfy { $0 == " " || $0 == "\t" || $0 == "\n" } &&
                    tree.nodes[node.children[i - 1]].name == "tspan" &&
                    tree.nodes[node.children[i]].name == "tspan" &&
                    tree.nodes[node.children[i]].attributes["x"] != nil &&
                    tree.nodes[node.children[i]].attributes["y"] != nil
                if !indent { try collectRun(content) }
                cursor = end
                guard i < node.children.count else { break }
                let child = node.children[i]
                let element = tree.nodes[child]
                let name = element.name
                if ["title", "desc", "metadata", "text"].contains(name) { continue }
                if !builder.conditions.matches(element) {
                    try builder.gradients.charge()
                    continue
                }
                // Ignore unknown subtrees without consuming text positions. Keep
                // legacy altGlyph fallback when a glyph reference is present.
                let legacy = name == "altGlyph" && (tree.nodes[0].svg11 || element.href != nil)
                guard legacy || ["tspan", "tref", "textPath", "a"].contains(name) else { continue }
                // A nested textPath cannot start a second path or consume
                // character positions from the valid outer text.
                if name == "textPath" && pathID != nil { continue }
                let css = try builder.cascade.svgStyle(for: child, in: tree, inheriting: style)
                try collect(child, style: css, parent: font, parentSize: resolved.size,
                            path: pathID, link: target, preserve: keep, kerning: kerning,
                            spacing: (letterSpacing, wordSpacing), baselineShift: baselineShift,
                            dominantBaseline: dominantBaseline, enclosingBidi: bidi)
            }
        }
        // Only the outer text element knows whether this was trailing space.
        if lists.count == 1, collapsibleSpace {
            let previousEnd = positions.count
            value.unicodeScalars.removeLast()
            positions.removeLast()
            if parts.last?.range.upperBound == previousEnd, var last = parts.popLast() {
                last.range = last.range.lowerBound..<positions.count
                if !last.range.isEmpty { parts.append(last) }
            }
        }
        if resolved.size > 0, start < positions.count,
           let raw = node.attributes["textLength"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           let length = try Double(raw) ?? positionLength(raw, "textLength", font.orientation == .horizontal ? user.width : user.height),
           length.isFinite, length >= 0 {
            let mode = node.attributes["lengthAdjust"]?.trimmingCharacters(in: .whitespacesAndNewlines)
            lengths.append(TextLengthScope(range: start..<positions.count, length: length,
                                           scalesGlyphs: mode == "spacingAndGlyphs"))
        }
        if let scriptStart, scriptStart < value.utf8.count {
            try builder.gradients.charge(positions.count - start)
            let suffix = value.utf8.index(value.utf8.startIndex, offsetBy: scriptStart)..<value.utf8.endIndex
            scriptBaselines[id] = TextBaseline.predominantScript(in: String(decoding: value.utf8[suffix], as: UTF8.self))
        }
    }

    /// Keep a grapheme with its first scalar's style and absolute placement.
    func alignGraphemes(_ map: TextIndexMap) throws {
        func boundary(_ offset: Int) throws -> Int {
            let point = try map.range(offset..<offset, in: .unicodeScalar)
            return try map.caret(at: point, affinity: .downstream).bounds.lowerBound
        }
        var alignedParts: [TextPart] = []
        func append(_ part: TextPart, range: Range<Int>) throws {
            guard alignedParts.count < 4096 else { throw SVGError.limitExceeded }
            var aligned = part
            aligned.range = range
            alignedParts.append(aligned)
        }
        for part in parts {
            try Task.checkCancellation()
            let lower = try boundary(part.range.lowerBound), upper = try boundary(part.range.upperBound)
            guard lower < upper else { continue }
            // An absolute position starts a chunk only on an addressable
            // grapheme boundary. A skipped coordinate must not split shaping.
            var start = lower
            for index in (lower + 1)..<upper where positions[index].x != nil || positions[index].y != nil {
                guard try boundary(index) == index else { continue }
                try append(part, range: start..<index)
                start = index
            }
            try append(part, range: start..<upper)
        }
        parts = alignedParts
        lengths = try lengths.compactMap { scope in
            let lower = try boundary(scope.range.lowerBound), upper = try boundary(scope.range.upperBound)
            guard lower < upper else { return nil }
            return TextLengthScope(range: lower..<upper, length: scope.length, scalesGlyphs: scope.scalesGlyphs)
        }
        guard positions.contains(where: { $0.dx != nil || $0.dy != nil }) else { return }
        let full = try map.range(0..<positions.count, in: .unicodeScalar)
        for grapheme in try map.graphemes(overlapping: full) where grapheme.bounds.count > 1 {
            carryDeltas(in: grapheme.bounds, until: positions.count)
        }
    }

    // A ligature can span multiple graphemes. Move its interior offsets
    // before measuring textLength so measurement and placement agree.
    func carryDeltas(in range: Range<Int>, until limit: Int) {
        let next = range.upperBound
        for index in range.dropFirst() {
            if next < limit {
                if let dx = positions[index].dx { positions[next].dx = (positions[next].dx ?? 0) + dx }
                if let dy = positions[index].dy { positions[next].dy = (positions[next].dy ?? 0) + dy }
            }
            positions[index].dx = nil
            positions[index].dy = nil
        }
    }
}

private extension FontRequest {
    func localized(_ language: String) throws -> FontRequest {
        return try FontRequest(descriptor: descriptor, size: size, style: style, language: language.isEmpty ? nil : language,
                               script: script, features: features, orientation: orientation)
    }

    func oriented(_ value: WritingOrientation) throws -> FontRequest {
        guard value != orientation else { return self }
        return try FontRequest(descriptor: descriptor, size: size, style: style, language: language,
                               script: script, features: features, orientation: value)
    }
}

extension TextContent {
    // Explicit SVG vertical orientation selects the advance axis before shaping.
    // A rotate list turns the positioned glyph separately.
    private func verticalSideways(_ part: TextPart) -> Bool? {
        switch part.style["text-orientation"]?.tokens.lowercased() {
        case "sideways": return true
        case "upright": return false
        default: break
        }
        guard let token = part.style["glyph-orientation-vertical"]?.tokens
            .trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), token != "auto" else { return nil }
        guard let degrees = Double(token) ?? CSSSyntax.gradientAngle(token).map({ $0 * 180 / .pi }),
              degrees.isFinite, abs(degrees) <= 1e8 else { return nil }
        let turns = Int((degrees / 90).rounded())
        switch (turns % 4 + 4) % 4 {
        case 0: return false
        case 1: return true
        default: return nil
        }
    }

    /// Split at grapheme boundaries before shaping. Unicode R uses horizontal
    /// metrics turned sideways. U, Tu and Tr request OpenType vertical forms.
    func splitVerticalRuns() throws {
        guard parts.contains(where: { $0.font.orientation != .horizontal }) else { return }
        let rotated = try NSRegularExpression(pattern: #"^\p{vo=R}"#)
        var result: [TextPart] = []
        var index = value.startIndex
        for var part in parts {
            let end = value.unicodeScalars.index(index, offsetBy: part.range.count)
            if part.font.orientation != .horizontal {
                let forced = verticalSideways(part)
                var offset = part.range.lowerBound
                while index < end {
                    if offset.isMultiple(of: 256) { try Task.checkCancellation() }
                    let character = value[index]
                    let first = String(character.unicodeScalars.prefix(1))
                    let sideways = forced ?? (rotated.firstMatch(in: first, range: NSRange(first.startIndex..., in: first)) != nil)
                    if offset > part.range.lowerBound && sideways != part.sideways {
                        guard result.count < 4096 else { throw SVGError.limitExceeded }
                        var prefix = part
                        prefix.range = part.range.lowerBound..<offset
                        result.append(prefix)
                        part.range = offset..<part.range.upperBound
                    }
                    part.sideways = sideways
                    offset += character.unicodeScalars.count
                    index = value.index(after: index)
                }
            }
            index = end
            guard result.count < 4096 else { throw SVGError.limitExceeded }
            result.append(part)
        }
        parts = result
    }
}

extension TextContent {
    /// Keep parts in source order for textLength scopes, hit ranges and compositing.
    /// Only the pen visits them in visual order. Absolute positions start new chunks.
    func visualParts(root: Int, map: TextIndexMap, shaper: any SVGTextShaper) throws -> [Int] {
        guard parts.count > 1 else { return Array(parts.indices) }
        let scalars = Array(value.unicodeScalars)
        let limits = Set(lengths.flatMap { [$0.range.lowerBound, $0.range.upperBound] })
        var result: [TextPart] = []
        var traversal: [Int] = []
        var first = 0
        while first < parts.count {
            let start = parts[first]
            var end = first + 1
            while end < parts.count {
                let next = parts[end]
                let p = positions[next.range.lowerBound]
                guard next.pathID == start.pathID, next.font.orientation == start.font.orientation,
                      p.x == nil, p.y == nil else { break }
                end += 1
            }
            let chunk = parts[first..<end]
            first = end
            guard chunk.count > 1, start.font.orientation == .horizontal else {
                traversal.append(contentsOf: result.count..<(result.count + chunk.count))
                result.append(contentsOf: chunk)
                continue
            }

            // Controls live only in the ICU scratch string. A span common to two
            // successive fragments stays open, including through nested styles.
            var scratch = ""
            var scalarCount = 0
            var active: [Int] = []
            var offsets: [Int] = []
            for part in chunk {
                var owners: [Int] = []
                var ancestor: Int? = part.node
                while let node = ancestor {
                    try builder.gradients.charge()
                    let mode = styles[node]?["unicode-bidi"]?.tokens.lowercased()
                    if mode == "embed" || mode == "bidi-override" { owners.append(node) }
                    if node == root { break }
                    ancestor = tree.nodes[node].parent
                }
                owners.reverse()
                let common = zip(active, owners).prefix { $0 == $1 }.count
                for _ in active.dropFirst(common) { scratch.unicodeScalars.append("\u{202C}") }
                for owner in owners.dropFirst(common) {
                    let rtl = styles[owner]?["direction"]?.tokens.lowercased() == "rtl"
                    let force = styles[owner]?["unicode-bidi"]?.tokens.lowercased() == "bidi-override"
                    scratch.unicodeScalars.append(force ? (rtl ? "\u{202E}" : "\u{202D}") : (rtl ? "\u{202B}" : "\u{202A}"))
                }
                scalarCount += active.count + owners.count - 2 * common
                active = owners
                offsets.append(scalarCount)
                scalarCount += part.range.count
                scratch.unicodeScalars.append(contentsOf: scalars[part.range])
            }
            for _ in active { scratch.unicodeScalars.append("\u{202C}") }
            let rtl = styles[root]?["direction"]?.tokens.lowercased() == "rtl"
            guard let order = try shaper.bidiOrder(scratch, rtl: rtl) else {
                traversal.append(contentsOf: result.count..<(result.count + chunk.count))
                result.append(contentsOf: chunk)
                continue
            }
            var fragments: [(part: TextPart, offset: Int)] = []
            for (part, offset) in zip(chunk, offsets) {
                let range = try map.range(part.range, in: .unicodeScalar)
                var lower = part.range.lowerBound
                func append(to upper: Int) throws {
                    guard result.count + fragments.count < 4096 else { throw SVGError.limitExceeded }
                    let entry = order[offset + lower - part.range.lowerBound]
                    var run = part
                    run.range = lower..<upper
                    run.bidi = SVGTextBidi(rightToLeft: entry.level % 2 != 0, overrideDirection: true)
                    fragments.append((run, offset + lower - part.range.lowerBound))
                    lower = upper
                }
                for cluster in try map.graphemes(overlapping: range).dropFirst() {
                    let next = cluster.bounds.lowerBound
                    if order[offset + next - part.range.lowerBound].level != order[offset + lower - part.range.lowerBound].level {
                        try append(to: next)
                    }
                }
                try append(to: part.range.upperBound)
            }
            // An embedding control or level change breaks the joining context.
            var begin = 0
            var runs: [(slot: Int, index: Int)] = []
            while begin < fragments.count {
                let head = fragments[begin]
                var limit = begin + 1
                while limit < fragments.count {
                    let before = fragments[limit - 1], after = fragments[limit]
                    // An explicit alternate glyph is resolved by its exact source range.
                    guard tree.nodes[before.part.node].name != "altGlyph",
                          tree.nodes[after.part.node].name != "altGlyph",
                          before.offset + before.part.range.count == after.offset,
                          order[head.offset].level == order[after.offset].level else { break }
                    limit += 1
                }
                let context = head.part.range.lowerBound..<fragments[limit - 1].part.range.upperBound
                var span = fragments[begin..<limit].map(\.part)
                if span.count > 1, scalars[context].contains(where: {
                    (0x0600...0x06FF).contains($0.value) || (0x0750...0x077F).contains($0.value)
                        || (0x0870...0x08FF).contains($0.value)
                }) {
                    try joinArabic(&span, context: context, limits: limits, map: map, shaper: shaper)
                }
                for part in span {
                    let offset = head.offset + part.range.lowerBound - context.lowerBound
                    runs.append((order[offset].slot, result.count))
                    result.append(part)
                }
                begin = limit
            }
            traversal.append(contentsOf: runs.sorted { $0.slot < $1.slot }.map(\.index))
        }
        guard result.count <= 4096 else { throw SVGError.limitExceeded }
        parts = result
        return traversal
    }
}

extension TextContent {
    // Context can cross a font change, but a glyph cannot belong to two
    // different fonts. Only compatible fragments may share a ligature.
    private func joinArabic(_ span: inout [TextPart], context: Range<Int>, limits: Set<Int>,
                            map: TextIndexMap, shaper: any SVGTextShaper) throws {
        var first = 0
        while first < span.count {
            try Task.checkCancellation()
            var end = first + 1
            while end < span.count {
                let next = span[end], boundary = next.range.lowerBound
                let p = positions[boundary]
                guard !limits.contains(boundary), p.dx == nil, p.dy == nil,
                      p.radians == positions[boundary - 1].radians,
                      span[first].canLigate(with: next) else { break }
                end += 1
            }
            let range = span[first].range.lowerBound..<span[end - 1].range.upperBound
            // Include adjacent graphemes in GSUB even across a size change.
            // If a substitution consumes an incompatible neighbour, retry
            // without it rather than painting that glyph in the wrong style.
            let before = max(context.lowerBound, range.lowerBound - 1)
            let after = min(context.upperBound, range.upperBound + 1)
            let window = try map.range(before..<after, in: .unicodeScalar)
            let graphemes = try map.graphemes(overlapping: window)
            var lower = graphemes.first?.bounds.lowerBound ?? range.lowerBound
            var upper = graphemes.last?.bounds.upperBound ?? range.upperBound
            for _ in 0..<3 {
                try builder.gradients.charge(upper - lower)
                let input = try map.range(lower..<upper, in: .unicodeScalar)
                let blob = try shaper.shape(input, font: span[first].shapingFont(), bidi: span[first].bidi)
                guard let mapping = blob.mapping, mapping.coverage == input else { throw SVGError.invalidGeometry }
                // Use the face's actual clusters, never a hard-coded lam-alef
                // substitution. The first logical scalar owns an atomic glyph.
                var boundaries: [Int: Int] = [:]
                for cluster in mapping.clusters {
                    let source = cluster.source.bounds
                    for boundary in source.dropFirst() { boundaries[boundary] = source.upperBound }
                }
                if boundaries[range.lowerBound] != nil { lower = range.lowerBound; continue }
                if boundaries[range.upperBound] != nil { upper = range.upperBound; continue }
                var owners: [Int: Int] = [:]
                for i in first..<end {
                    let old = span[i].range
                    let start = boundaries[old.lowerBound] ?? old.lowerBound
                    let stop = boundaries[old.upperBound] ?? old.upperBound
                    span[i].range = start..<stop
                    for scalar in start..<stop { owners[scalar] = i }
                }
                let groups = Dictionary(grouping: mapping.clusters) { owners[$0.source.bounds.lowerBound] }
                let stops = Dictionary(grouping: mapping.carets) {
                    owners[$0.point.bounds.lowerBound - ($0.affinity == .upstream ? 1 : 0)]
                }
                for i in first..<end where !span[i].range.isEmpty {
                    let coverage = try map.range(span[i].range, in: .unicodeScalar)
                    var runs: [GlyphRun] = []
                    var clusters: [GlyphCluster] = []
                    for cluster in groups[i] ?? [] {
                        let run = blob.runs[cluster.runIndex]
                        let glyphs = Array(run.glyphs[cluster.glyphRange])
                        clusters.append(GlyphCluster(source: cluster.source, runIndex: runs.count,
                                                     glyphRange: glyphs.indices))
                        runs.append(try GlyphRun(font: run.font, fontSize: run.fontSize, glyphs: glyphs,
                                                 orientation: run.orientation, runToUser: run.runToUser))
                    }
                    let slice = try TextMapping(runs: runs, coverage: coverage, clusters: clusters, carets: stops[i] ?? [])
                    span[i].joined = try TextBlob(mapping: slice, fonts: blob.fonts)
                }
                break
            }
            first = end
        }
        span.removeAll { $0.range.isEmpty }
    }
}

extension TextPart {
    func canLigate(with other: TextPart) -> Bool {
        let a = font, b = other.font
        let x = a.descriptor, y = b.descriptor
        switch (a.style, b.style) {
        case (.normal, .normal), (.italic, .italic): break
        case let (.oblique(left), .oblique(right)) where left == right: break
        default: return false
        }
        return x.families == y.families && x.face == y.face && x.weight == y.weight &&
            x.width == y.width && x.variations == y.variations && a.size == b.size &&
            a.language == b.language && a.script == b.script && a.features.values == b.features.values &&
            baselineShift == other.baselineShift && fontSizeAdjust == other.fontSizeAdjust &&
            kerning == other.kerning && letterSpacing == other.letterSpacing && link == other.link &&
            style["visibility"]?.tokens == other.style["visibility"]?.tokens
    }
}
