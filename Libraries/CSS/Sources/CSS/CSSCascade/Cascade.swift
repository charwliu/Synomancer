/**
 * @file Cascade.swift
 * @brief 实现 CSS 级联索引构建、选择器匹配优先级裁决与计算样式生成。
 */

import Foundation
import GraphicsCore

/**
 * @brief CSS 级联引擎，负责基于视口过滤活动规则、按桶索引选择器并为任意元素树计算最终样式。
 */
public struct CSSCascade: Sendable {
    /**
     * @brief 展开到单个选择器维度的已索引 CSS 规则项。
     */
    private struct Rule: Sendable {
        /// @brief 该规则项对应的已解析复杂选择器。
        let selector: CSSSyntax.Selector
        /// @brief 规则在所有输入样式表中的全局源码顺序序号。
        let order: Int
        /// @brief 所属样式表的级联来源（用户代理、用户或作者）。
        let origin: CSSOrigin
        /// @brief 规则来源标识（用于解析相对 URL 等上下文）。
        let source: String
        /// @brief 该规则块包含的 CSS 属性声明列表。
        let declarations: [CSSSyntax.Declaration]
    }

    /// @brief 当前级联所使用的文档配置（决定大小写折叠及表现属性处理方式）。
    private let profile: CSSProfile
    /// @brief 按选择器末段索引键（`#id`、`.class`、标签名或 `*`）分组的规则桶映射。
    private let indexed: [String: [Rule]]
    private let firstLetters: [String: [Rule]]
    /// @brief 当前视口媒体条件下生效的 `@font-face` 规则列表。
    private let faces: [CSSFontFaceRule]
    /// @brief 当前视口下处于活动状态的 `@font-face` 规则集合。
    public var activeFontFaces: [CSSFontFaceRule] { faces }

    /**
     * @brief 根据一组样式表、文档配置与视口尺寸构建 CSS 级联索引。
     *
     * @param sheets 按级联顺序传入的样式表列表（最多 256 份）。
     * @param profile 文档解析配置（如 XHTML 或 SVG）。
     * @param viewport 用于评估 `@media` 条件的视口逻辑尺寸（宽高须为有限正数）。
     * @throws 当视口非法、超出样式表/字体/选择器数量上限，或任务被取消时抛出错误。
     */
    public init(sheets: [CSSSheet], profile: CSSProfile, viewport: Size2D) throws {
        try Task.checkCancellation()
        guard viewport.width > 0, viewport.height > 0, viewport.width.isFinite, viewport.height.isFinite else {
            throw CSSError.invalidEnvironment
        }
        guard sheets.count <= 256 else { throw CSSError.limitExceeded }
        let media = CSSSyntax.Media(viewport: viewport)
        var index: [String: [Rule]] = [:]
        var letters: [String: [Rule]] = [:]
        var fonts: [CSSFontFaceRule] = []
        var order = 0
        for sheet in sheets {
            try sheet.active(media) { rule in
                try Task.checkCancellation()
                if let face = rule.face {
                    guard fonts.count < 256 else { throw CSSError.limitExceeded }
                    fonts.append(face)
                }
                for selector in rule.selectors {
                    guard order < 16_384 else { throw CSSError.limitExceeded }
                    let entry = Rule(selector: selector, order: order, origin: sheet.origin,
                                     source: rule.source, declarations: rule.declarations)
                    if selector.firstLetter {
                        letters[selector.key, default: []].append(entry)
                    } else {
                        index[selector.key, default: []].append(entry)
                    }
                    order += 1
                }
            }
        }
        self.profile = profile
        indexed = index
        firstLetters = letters
        faces = fonts
    }

    /**
     * @brief 计算指定元素在给定元素树中的最终 CSS 计算样式。
     *
     * 依次综合 SVG 表现属性（仅 `.svg` 配置）、匹配到的样式表规则及内联 `style` 属性，
     * 按 CSS 级联优先级裁决各属性胜出声明并结合父元素样式完成继承与自定义属性展开。
     *
     * @param id 目标元素的唯一标识。
     * @param tree 提供节点结构、属性与命名空间查询的元素树。
     * @param parent 可选的父元素计算样式，用于继承属性与装饰线传递。
     * @return 目标元素的最终计算样式。
     * @throws 当属性数量、内联样式长度、嵌套深度或匹配预算超限，或任务被取消时抛出错误。
     */
    public func style<T: CSSElementTree>(for id: T.ID, in tree: T,
        inheriting parent: CSSComputedStyle? = nil) throws -> CSSComputedStyle {
        try style(for: id, in: tree, inheriting: parent, inShadowTree: false)
    }

    // A shadow tree has a parentless element but no document :root.
    @_spi(Parsing) public func style<T: CSSElementTree>(for id: T.ID, in tree: T,
        inheriting parent: CSSComputedStyle?, inShadowTree: Bool) throws -> CSSComputedStyle {
        try resolveStyle(for: id, in: tree, inheriting: parent, inShadowTree: inShadowTree, firstLetter: false)
    }

    /// Resolve only SVG paint on the first letter, preserving inline layout and group state.
    @_spi(Parsing) public func firstLetterPaint<T: CSSElementTree>(for id: T.ID, in tree: T,
        base: CSSComputedStyle, inShadowTree: Bool) throws -> CSSComputedStyle? {
        guard profile == .svg, !firstLetters.isEmpty else { return nil }
        let paint = try resolveStyle(for: id, in: tree, inheriting: base, inShadowTree: inShadowTree, firstLetter: true)
        var values = base.values
        var changed = false
        for key in ["color", "fill", "stroke", "fill-opacity", "stroke-opacity"] {
            if let value = paint[key], !paint.inheritsProperty(key), base[key]?.tokens != value.tokens {
                values[key] = value
                changed = true
            }
        }
        guard changed else { return nil }
        var result = CSSComputedStyle(values: values)
        result.inheritedKeys = base.inheritedKeys
        result.ancestorDecorations = base.ancestorDecorations
        return result
    }

    private func resolveStyle<T: CSSElementTree>(for id: T.ID, in tree: T,
        inheriting parent: CSSComputedStyle?, inShadowTree: Bool, firstLetter: Bool) throws -> CSSComputedStyle {
        try Task.checkCancellation()
        let view = TreeView(tree)
        let context = view.context(foldNames: profile == .xhtml, inShadowTree: inShadowTree)
        var winners: [String: Candidate] = [:]
        func apply(_ declarations: [CSSSyntax.Declaration], source: String, origin: CSSOrigin,
                   order: Int, specificity: CSSSyntax.Specificity = .init(), inline: Bool = false) throws {
            for declaration in declarations {
                guard context.spend(1 + declaration.value.utf8.count / 32) else {
                    try Task.checkCancellation()
                    throw CSSError.limitExceeded
                }
                if profile == .svg,
                   Properties.invalidSVGValue(declaration.name, declaration.value),
                   !CSSSyntax.mayUseVariables(declaration.value) { continue }
                let priority = Priority(origin: origin, important: declaration.important, inline: inline,
                                        specificity: specificity, order: order)
                func offer(_ key: String, _ value: CSSSyntax.Declaration) {
                    if let winner = winners[key], priority < winner.priority { return }
                    winners[key] = Candidate(priority: priority, declaration: value, source: source)
                }
                if CSSSyntax.shorthandKeys[declaration.name] != nil,
                   !CSSSyntax.mayUseVariables(declaration.value), !CSSSyntax.wide(declaration.value) {
                    // Invalid literal shorthands must not erase an earlier valid declaration.
                    for (key, value) in CSSSyntax.longhands(declaration.name, declaration.value, svg: profile == .svg) {
                        offer(key, .init(name: key, value: value, important: declaration.important, offset: declaration.offset))
                    }
                } else {
                    for key in Properties.targets(declaration.name) { offer(key, declaration) }
                }
            }
        }

        if !firstLetter, profile == .svg {
            let attributes = tree.presentation(id)
            guard attributes.count <= 4096 else { throw CSSError.limitExceeded }
            for key in attributes.keys.sorted() {
                guard let value = attributes[key], !key.hasPrefix("--"), !value.isEmpty else { continue }
                try apply([.init(name: key, value: value, important: false, offset: 0)],
                          source: "", origin: .author, order: -1)
            }
        }
        let matching = try context.matching(id, indexed: firstLetter ? firstLetters : indexed, selector: \.selector, order: \.order)
        guard view.remaining >= 0 else { throw CSSError.limitExceeded }
        for rule in matching {
            try apply(rule.declarations, source: rule.source, origin: rule.origin,
                      order: rule.order, specificity: rule.selector.specificity)
        }
        if !firstLetter, let style = tree.attribute("style", namespace: nil, of: id) {
            guard style.utf8.count <= 65_536 else { throw CSSError.limitExceeded }
            try CSSSheet.checkDepth(style)
            try apply(CSSSyntax.declarations(style[...]), source: "", origin: .author, order: Int.max, inline: true)
        }
        let result = try Properties.compute(winners, parent: parent, svg: profile == .svg)
        try Task.checkCancellation()
        return result
    }
}

/**
 * @brief 单条 CSS 声明参与级联裁决时使用的可比较优先级键。
 */
private struct Priority: Comparable {
    /// @brief 声明所属样式表的级联来源。
    let origin: CSSOrigin
    /// @brief 是否带有 `!important` 标记。
    let important: Bool
    /// @brief 是否来自元素的内联 `style` 属性。
    let inline: Bool
    /// @brief 匹配选择器的优先级三元组。
    let specificity: CSSSyntax.Specificity
    /// @brief 规则在样式表中的全局出现顺序。
    let order: Int

    /// @brief 结合来源与 `!important` 后的级联层级值（数值越大优先级越高）。
    private var rank: Int {
        let value = switch origin { case .userAgent: 0; case .user: 1; case .author: 2 }
        return important ? 5 - value : value
    }

    /**
     * @brief 比较两个声明优先级键的高低顺序。
     *
     * @param lhs 左侧优先级键。
     * @param rhs 右侧优先级键。
     * @return 当 `lhs` 的级联优先级低于 `rhs` 时返回 `true`。
     */
    static func < (lhs: Self, rhs: Self) -> Bool {
        (lhs.rank, lhs.inline ? 1 : 0, lhs.specificity, lhs.order)
            < (rhs.rank, rhs.inline ? 1 : 0, rhs.specificity, rhs.order)
    }
}

/**
 * @brief 级联裁决过程中某一属性当前的胜出候选声明。
 */
private struct Candidate {
    /// @brief 候选声明对应的级联优先级。
    let priority: Priority
    /// @brief 胜出的属性声明内容。
    let declaration: CSSSyntax.Declaration
    /// @brief 该声明所在样式表或规则的来源标识。
    let source: String
}

/**
 * @brief 面向单次样式查询的轻量元素树视图与缓存适配器。
 *
 * 在一次 `style(for:in:inheriting:)` 调用期间复用子节点列表、兄弟索引与同类型位置缓存，
 * 避免每个组合器重复回源读取宿主元素树，同时通过操作预算防止恶意退化树造成开销失控。
 */
private final class TreeView<T: CSSElementTree> {
    /// @brief 宿主元素树的节点标识类型别名。
    typealias ID = T.ID
    /// @brief 底层元素树实例。
    let tree: T
    /// @brief 本次查询剩余允许消耗的遍历操作预算。
    var remaining = 100_000
    /// @brief 按父节点标识缓存的子元素有序列表。
    private var groups: [ID: [ID]] = [:]
    /// @brief 各子元素在其父节点子列表中的 0 基索引缓存。
    private var indices: [ID: Int] = [:]
    /// @brief 各元素在其同标签兄弟中的 1 基位置与总数缓存。
    private var typed: [ID: (Int, Int)] = [:]

    /**
     * @brief 使用底层元素树初始化单次查询视图。
     *
     * @param tree 待查询的元素树实例。
     */
    init(_ tree: T) { self.tree = tree }

    /**
     * @brief 查询元素的指定属性值，并在无命名空间查询 `id` 时回退检查 `xml:id`。
     *
     * @param id 目标元素标识。
     * @param name 属性本地名。
     * @param uri 可选的命名空间 URI。
     * @return 匹配到的属性值；不存在时返回 `nil`。
     */
    func attribute(_ id: ID, _ name: String, _ uri: String?) -> String? {
        if let value = tree.attribute(name, namespace: uri, of: id) { return value }
        if name == "id", uri == nil {
            return tree.attribute("id", namespace: "http://www.w3.org/XML/1998/namespace", of: id)
        }
        return nil
    }

    /**
     * @brief 获取并缓存指定元素的子元素列表，同时记录各子元素的兄弟索引。
     *
     * @param id 父元素标识。
     * @return 子元素标识数组；超出遍历预算时返回空数组。
     */
    func children(_ id: ID) -> [ID] {
        if let cached = groups[id] { return cached }
        let children = tree.children(id)
        remaining -= children.count
        guard remaining >= 0 else { return [] }
        for (index, child) in children.enumerated() { indices[child] = index }
        groups[id] = children
        return children
    }

    /**
     * @brief 返回指定元素的前一个兄弟元素。
     *
     * @param id 目标元素标识。
     * @return 前序兄弟元素标识；若为首子节点或根节点则返回 `nil`。
     */
    func previous(_ id: ID) -> ID? {
        guard let parent = tree.parent(id) else { return nil }
        let siblings = children(parent)
        guard let index = indices[id], index > 0, index < siblings.count else { return nil }
        return siblings[index-1]
    }

    /**
     * @brief 计算指定元素在兄弟集合（或同类型兄弟集合）中的 1 基序号与总数。
     *
     * @param id 目标元素标识。
     * @param ofType 为 `true` 时仅统计同标签名兄弟，否则统计全部子元素兄弟。
     * @return `(序号, 总数)` 二元组；不可达或超出预算时返回 `nil`。
     */
    func position(_ id: ID, _ ofType: Bool) -> (Int, Int)? {
        guard let parent = tree.parent(id) else { return (1, 1) }
        let siblings = children(parent)
        guard let index = indices[id] else { return nil }
        if !ofType { return (index+1, siblings.count) }
        if let cached = typed[id] { return cached }
        remaining -= siblings.count
        guard remaining >= 0 else { return nil }
        let name = tree.name(id)
        let matching = siblings.filter { tree.name($0) == name }
        for (index, child) in matching.enumerated() { typed[child] = (index+1, matching.count) }
        return typed[id]
    }

    /**
     * @brief 沿元素及其祖先链向上解析最近声明的 `xml:lang` 或 `lang` 语言属性。
     *
     * @param id 起始元素标识。
     * @return 解析到的语言标签字符串；未声明、任务取消或预算耗尽时返回 `nil`。
     */
    func language(_ id: ID) -> String? {
        var node: ID? = id
        while let current = node {
            remaining -= 1
            guard remaining >= 0, !Task.isCancelled else { return nil }
            if let lang = tree.attribute("lang", namespace: "http://www.w3.org/XML/1998/namespace", of: current)
                ?? tree.attribute("lang", namespace: nil, of: current) { return lang }
            node = tree.parent(current)
        }
        return nil
    }

    /**
     * @brief 构造供选择器引擎使用的匹配上下文。
     *
     * @param foldNames 是否对元素标签名进行大小写折叠比较（XHTML 为 `true`，SVG 为 `false`）。
     * @return 绑定当前视图回调的选择器匹配上下文。
     */
    func context(foldNames: Bool, inShadowTree: Bool) -> CSSSyntax.Match<ID> {
        CSSSyntax.Match(cache: .init(), name: tree.name, attribute: attribute,
            anyAttribute: { [tree] id, name in
                [nil, "*"].compactMap { tree.attribute(name, namespace: $0, of: id) }
            }, parent: tree.parent, previous: previous, children: children, position: position,
            language: language, cacheKey: { _ in nil }, root: { [tree] in !inShadowTree && tree.parent($0) == nil },
            foldNames: foldNames, interaction: tree.interaction)
    }
}

/**
 * @brief CSS 属性元数据、简写拆分与计算值求值辅助命名空间。
 */
private enum Properties {
    /// @brief 默认从父元素继承的 CSS 属性名称集合。
    static let inherited: Set<String> = [
        "color", "font-family", "font-style", "font-size", "font-weight", "font-stretch", "font-variant",
        "font-feature-settings", "font-variation-settings", "font-variant-ligatures", "font-kerning", "font-size-adjust",
        "text-underline-offset", "line-height", "letter-spacing", "kerning", "word-spacing",
        "text-align", "text-indent", "text-transform", "white-space", "direction", "writing-mode", "text-orientation", "glyph-orientation-vertical", "visibility",
        "list-style-type", "list-style-image", "list-style-position", "cursor", "pointer-events", "image-rendering",
        "fill", "fill-opacity", "fill-rule", "stroke", "stroke-width", "stroke-opacity", "stroke-linecap",
        "stroke-linejoin", "stroke-dasharray", "stroke-dashoffset", "stroke-miterlimit", "text-anchor", "dominant-baseline",
        "marker-start", "marker-mid", "marker-end", "paint-order", "lighting-color", "color-interpolation", "color-interpolation-filters", "clip-rule"
    ]
    /// @brief 常用 CSS 属性的规范初始值字典。
    static let initial: [String: String] = [
        "color": "black", "fill": "black", "stroke": "none", "stroke-width": "1px", "d": "none",
        "fill-opacity": "1", "stroke-opacity": "1", "opacity": "1", "fill-rule": "nonzero",
        "visibility": "visible", "display": "inline", "position": "static", "direction": "ltr",
        "font-size": "medium", "font-family": "serif", "font-weight": "normal", "font-style": "normal",
        "font-stretch": "normal", "font-variant": "normal", "line-height": "normal", "white-space": "normal",
        "letter-spacing": "normal", "kerning": "auto", "word-spacing": "normal", "text-align": "start", "text-indent": "0px",
        "glyph-orientation-vertical": "auto",
        "background-color": "transparent", "background-image": "none", "image-rendering": "auto", "overflow-x": "visible",
        "overflow-y": "visible", "width": "auto", "height": "auto", "min-width": "auto", "min-height": "auto",
        "max-width": "none", "max-height": "none", "top": "auto", "left": "auto", "right": "auto", "bottom": "auto"
    ]
    /// @brief 盒模型四边属性后缀（顺时针：上、右、下、左）。
    static let edges = ["top", "right", "bottom", "left"]

    /**
     * @brief 返回属性名对应的全部展开目标长写属性列表。
     *
     * @param name 原始 CSS 属性名（可为简写或长写属性）。
     * @return 目标长写属性名数组；非简写属性返回仅含自身的单元素数组。
     */
    static func targets(_ name: String) -> [String] {
        if let keys = CSSSyntax.shorthandKeys[name] { return keys }
        switch name {
        case "margin", "padding": return edges.map { "\(name)-\($0)" }
        case "inset": return edges
        case "overflow": return ["overflow-x", "overflow-y"]
        case "gap": return ["row-gap", "column-gap"]
        case "marker": return ["marker-start", "marker-mid", "marker-end"]
        default: return [name]
        }
    }

    /**
     * @brief 从多值简写属性（如 `margin`、`padding`、`inset`、`overflow`、`gap`）的词元串中提取指定长写分量。
     *
     * @param tokens 变量替换后的属性值文本。
     * @param name 原始声明属性名。
     * @param key 需要提取的目标长写属性名。
     * @return 提取出的单个分量字符串；分量数量非法或找不到目标键时返回 `nil`。
     */
    private static func component(_ tokens: String, from name: String, key: String) -> String? {
        if name == key || name == "marker" { return tokens }
        let keys = targets(name)
        let words = CSSSyntax.words(in: tokens[...])
        guard let i = keys.firstIndex(of: key), CSSSyntax.validComponents(words, limit: keys.count) else { return nil }
        let index = i < words.count ? i : (i == 3 && words.count > 1 ? 1 : 0)
        return String(words[index])
    }

    /**
     * @brief 查询指定 CSS 长写属性的规范初始值。
     *
     * @param name 长写属性名。
     * @return 初始值字符串；若未定义默认初始值则返回 `nil`。
     */
    static func defaultValue(_ name: String) -> String? {
        if name.hasPrefix("margin-") || name.hasPrefix("padding-") { return "0px" }
        if let value = CSSSyntax.defaults[name] { return value }
        return initial[name]
    }

    static func invalidSVGValue(_ name: String, _ value: String) -> Bool {
        switch name {
        case "z-index":
            let token = value.trimmingCharacters(in: .whitespacesAndNewlines)
            return !CSSSyntax.wide(token) && token.lowercased() != "auto" && Int(token) == nil
        case "d":
            let token = value.trimmingCharacters(in: .whitespacesAndNewlines)
            if CSSSyntax.wide(token) || token.lowercased() == "none" { return false }
            guard token.prefix(5).lowercased() == "path(", token.last == ")" else { return true }
            let argument = token.dropFirst(5).dropLast().trimmingCharacters(in: .whitespacesAndNewlines)
            guard let (_, rest) = CSSSyntax.quotedSlice(argument[...]) else { return true }
            return !rest.isEmpty
        case "writing-mode":
            return CSSSyntax.invalidWritingMode(value)
        case "glyph-orientation-vertical":
            let token = value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if token == "auto" || CSSSyntax.wide(token) { return false }
            if let degrees = Double(token) { return !degrees.isFinite || abs(degrees) > 1e8 }
            return CSSSyntax.gradientAngle(token) == nil
        case "mask-type":
            let keyword = value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            return keyword != "alpha" && keyword != "luminance" && !CSSSyntax.wide(keyword)
        case "image-rendering":
            let keyword = value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            return !CSSSyntax.wide(keyword) &&
                !["auto", "optimizespeed", "optimizequality", "smooth", "high-quality", "crisp-edges", "pixelated"].contains(keyword)
        case "font-kerning":
            let keyword = value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            return !CSSSyntax.wide(keyword) && !["auto", "normal", "none"].contains(keyword)
        case "font-variant-ligatures", "font-feature-settings":
            let tokens = value.trimmingCharacters(in: .whitespacesAndNewlines)
            return !CSSSyntax.wide(tokens) && CSSSyntax.fontFeatures(tokens, property: name) == nil
        case "font-stretch", "font-variation-settings":
            let tokens = value.trimmingCharacters(in: .whitespacesAndNewlines)
            if CSSSyntax.wide(tokens) { return false }
            return name == "font-stretch" ? CSSSyntax.fontWidth(tokens) == nil
                : (try? CSSSyntax.variations(tokens)) == nil
        case "font-size-adjust", "kerning", "word-spacing":
            let token = value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let initial = name == "kerning" ? "auto" : name == "word-spacing" ? "normal" : "none"
            if CSSSyntax.wide(token) || token == initial { return false }
            if let number = Double(token) { return !number.isFinite || (name == "font-size-adjust" && number < 0) }
            if name == "word-spacing", token.contains("%") { return true }
            return name == "font-size-adjust" ||
                CSSNumeric(token, allowsViewportUnits: true, allowsFontMetrics: true) == nil
        case "font-size", "font-weight", "text-anchor":
            let token = value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if CSSSyntax.wide(token) { return false }
            switch name {
            case "font-size":
                if let number = Double(token) { return !number.isFinite || number < 0 }
                return CSSSyntax.sizes[token] == nil && token != "larger" && token != "smaller"
                    && CSSNumeric(token, nonnegative: true, allowsViewportUnits: true) == nil
            case "font-weight":
                if let number = Double(token) { return !(1...1000).contains(number) }
                return !["normal", "bold", "lighter", "bolder"].contains(token)
            default:
                return !["start", "middle", "end"].contains(token)
            }
        case "fill", "stroke", "fill-rule", "opacity", "fill-opacity", "stroke-opacity", "paint-order",
             "stroke-linecap", "stroke-linejoin", "stroke-miterlimit", "stroke-width",
             "stroke-dasharray", "stroke-dashoffset", "path-length":
            return invalidSVGPaintValue(name, value)
        default:
            return false
        }
    }

    // CSS2 system colors for static SVG. Keep a deterministic light palette
    // independent of UI framework availability, appearance and display gamut.
    private static let svgSystemColors: [String: String] = [
        "activeborder": "#808080", "activecaption": "#0050a0", "appworkspace": "#b0b0b0",
        "background": "#607080", "buttonface": "#e0e0e0", "buttonhighlight": "#ffffff",
        "buttonshadow": "#808080", "buttontext": "#000000", "captiontext": "#ffffff",
        "graytext": "#606060", "highlight": "#badcff", "highlighttext": "#003366",
        "inactiveborder": "#a0a0a0", "inactivecaption": "#d0d0d0", "inactivecaptiontext": "#303030",
        "infobackground": "#ffffe0", "infotext": "#000000", "menu": "#f0f0f0",
        "menutext": "#000000", "scrollbar": "#d0d0d0", "threeddarkshadow": "#404040",
        "threedface": "#e0e0e0", "threedhighlight": "#ffffff", "threedlightshadow": "#f8f8f8",
        "threedshadow": "#808080", "window": "#ffffff", "windowframe": "#404040", "windowtext": "#000000"
    ]

    private static func svgSystemPaint(_ name: String, tokens: String, keyword: String) -> String? {
        switch name {
        case "fill", "stroke":
            if keyword.hasPrefix("url("), let address = CSSSyntax.address(tokens[...], quoted: false),
               let color = svgSystemColors[address.rest.lowercased()] {
                return String(tokens[..<address.rest.startIndex]) + " " + color
            }
        case "color", "stop-color", "flood-color", "lighting-color": break
        default: return nil
        }
        return svgSystemColors[keyword]
    }

    private static func invalidSVGPaintValue(_ name: String, _ value: String) -> Bool {
        let tokens = value.trimmingCharacters(in: .whitespacesAndNewlines)
        if CSSSyntax.wide(tokens) { return false }
        let keyword = tokens.lowercased()
        func isPaintColor(_ token: String) -> Bool {
            let color = CSSSyntax.svgColorFallback(token)
            let lower = color.lowercased()
            return lower == "none" || svgSystemColors[lower] != nil ||
                CSSColorParser.isCurrent(color) || CSSColorParser.resolve(color) != nil
        }
        func isLength(_ token: String, nonnegative: Bool) -> Bool {
            if let number = Double(token) { return number.isFinite && (!nonnegative || number >= 0) }
            return CSSNumeric(token, nonnegative: nonnegative,
                              allowsViewportUnits: true, allowsFontMetrics: true) != nil
        }
        switch name {
        case "fill", "stroke":
            if let address = CSSSyntax.address(tokens[...], quoted: false) {
                return !address.rest.isEmpty && !isPaintColor(String(address.rest))
            }
            if ["context-fill", "context-stroke"].contains(keyword) || keyword.contains("gradient(") { return false }
            return !isPaintColor(tokens)
        case "fill-rule":
            return keyword != "nonzero" && keyword != "evenodd"
        case "opacity", "fill-opacity", "stroke-opacity":
            return CSSNumeric.numberOrPercentage(tokens) == nil
        case "paint-order":
            return CSSSyntax.svgPaintOrder(tokens) == nil
        case "stroke-linecap":
            return !["butt", "round", "square"].contains(keyword)
        case "stroke-linejoin":
            return !["miter", "miter-clip", "round", "bevel", "arcs"].contains(keyword)
        case "stroke-miterlimit":
            return Double(tokens).map { !$0.isFinite || $0 < 0 } ?? true
        case "path-length":
            return keyword != "none" && (tokens.contains("%") || !isLength(tokens, nonnegative: true))
        case "stroke-dasharray":
            guard let values = CSSSyntax.svgDashValues(tokens) else { return true }
            // Leave oversized valid lists to the renderer's explicit resource limit.
            return values.count <= 4096 && !values.allSatisfy { isLength(String($0), nonnegative: true) }
        default:
            return !isLength(tokens, nonnegative: name == "stroke-width")
        }
    }

    /**
     * @brief 基于级联胜出声明与父级计算样式，完成自定义属性解析、变量展开、关键字处理并生成最终计算样式。
     *
     * @param candidates 各属性（含自定义属性 `--*`）的胜出候选声明映射。
     * @param parent 可选的父元素计算样式。
     * @return 生成的最终 `CSSComputedStyle`。
     * @throws 当自定义属性循环/超限、展开总字节数超过 2 MiB、祖先装饰层超限或任务被取消时抛出错误。
     */
    static func compute(_ candidates: [String: Candidate], parent: CSSComputedStyle?, svg: Bool) throws -> CSSComputedStyle {
        let previous = parent?.values ?? [:]
        var output = previous.filter { inherited.contains($0.key) || $0.key.hasPrefix("--") }
        let custom = candidates.filter { $0.key.hasPrefix("--") }
        let variables = try CSSSyntax.checkedVariables(custom.mapValues { $0.declaration.value },
            inheriting: previous.filter { $0.key.hasPrefix("--") }.mapValues(\.tokens))
        var bytes = 0
        for (key, item) in custom {
            guard let value = variables[key] else { output[key] = nil; continue }
            bytes += value.utf8.count
            guard bytes <= 2_097_152 else { throw CSSError.limitExceeded }
            if !["inherit", "unset"].contains(item.declaration.value.lowercased()) {
                output[key] = (value, item.source)
            }
        }
        var inheritedKeys = Set(output.keys.filter { inherited.contains($0) })
        var expanded: [String: [String: [String: String]]] = [:]
        for (key, item) in candidates where !key.hasPrefix("--") {
            try Task.checkCancellation()
            let raw = item.declaration
            let tokens: String
            if let targets = CSSSyntax.shorthandKeys[raw.name] {
                // A pending shorthand competes per longhand, but substitutes var() only once.
                if expanded[raw.name]?[raw.value] == nil {
                    let value = CSSSyntax.expandVariables(raw.value) { variables[$0] } ?? "unset"
                    let parts = CSSSyntax.wide(value)
                        ? Dictionary(uniqueKeysWithValues: targets.map { ($0, value) })
                        : CSSSyntax.longhands(raw.name, value, svg: svg)
                    expanded[raw.name, default: [:]][raw.value] = parts
                }
                tokens = expanded[raw.name]?[raw.value]?[key] ?? "unset"
            } else {
                tokens = CSSSyntax.expandVariables(raw.value) { variables[$0] }
                    .flatMap { component($0, from: raw.name, key: key) } ?? "unset"
            }
            bytes += tokens.utf8.count
            guard bytes <= 2_097_152 else { throw CSSError.limitExceeded }
            // Substitution produces CSS tokens, not an SVG attribute number.
            // Nonzero CSS widths and heights require a dimension or percentage.
            if svg, (key == "width" || key == "height"), CSSSyntax.mayUseVariables(raw.value),
               let number = Double(tokens.trimmingCharacters(in: .whitespacesAndNewlines)), number != 0 {
                inheritedKeys.remove(key)
                output[key] = ("auto", item.source)
                continue
            }
            // An invalid winning var() leaves the inherited or initial value.
            if svg, invalidSVGValue(key, tokens) { continue }
            let keyword = tokens.lowercased()
            let inherit = keyword == "inherit" || (keyword == "unset" && inherited.contains(key))
                || (key == "color" && keyword == "currentcolor")
            if inherit && parent != nil { inheritedKeys.insert(key) }
            else { inheritedKeys.remove(key) }
            if inherit, let inherited = previous[key] {
                output[key] = inherited
            } else if inherit || keyword == "initial" || keyword == "unset" {
                output[key] = defaultValue(key).map { ($0, item.source) }
            } else {
                let paint = svg ? svgSystemPaint(key, tokens: tokens, keyword: keyword) : nil
                output[key] = (paint ?? tokens, item.source)
            }
        }
        if output["color"] == nil { output["color"] = ("black", "") }
        var result = CSSComputedStyle(values: output)
        result.inheritedKeys = inheritedKeys
        if let parent, !["inline-block", "inline-table", "inline-flex", "inline-grid"].contains(output["display"]?.tokens.lowercased()) {
            result.ancestorDecorations = parent.ancestorDecorations
            if var layer = parent.decorationTokens {
                // currentColor belongs to the element that started the decoration.
                if CSSColorParser.isCurrent(layer["text-decoration-color"]) {
                    layer["text-decoration-color"] = parent["color"]?.tokens ?? "black"
                }
                guard result.ancestorDecorations.count < 256 else { throw CSSError.limitExceeded }
                result.ancestorDecorations.append(layer)
            }
        }
        return result
    }
}
