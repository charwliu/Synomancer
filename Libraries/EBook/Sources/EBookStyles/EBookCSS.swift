/**
 * @file EBookCSS.swift
 * @brief 实现原生电子书排版引擎的 CSS 样式表加载、媒体查询求值、选择器匹配、层叠与自定义属性解析。
 */

@_spi(Parsing) import CSS
import PublicationCore
import Foundation
import GraphicsCore
import os

/**
 * @brief 解析并应用原生排版引擎所支持的 CSS 排版与绘图样式声明。
 *
 * 样式规则与资源 URL 均以纯数据形式处理，支持选择器匹配、媒体查询、
 * `@font-face` 字体注册、CSS 自定义属性（`var()`）展开、SVG 表现属性及外部样式表缓存。
 */
public struct EBookCSS {
    /**
     * @brief 从 `@font-face` 规则解析得到的自定义字体声明。
     */
    public struct FontFace: Sendable {
        /// @brief 字体族名称。
        public let family: String
        /// @brief 是否匹配粗体字重（`bold` 或数值不小于 600）。
        public var bold: Bool { weight >= 600 }
        public let weight: Int
        /// @brief 是否匹配斜体字形（`italic` 或 `oblique`）。
        public let italic: Bool
        /// @brief 按声明顺序排列的字体资源引用列表（最多保留 16 项）。
        public let sources: [EBookReference]
        /// @brief 关联的 OpenType 字体特性开关表（如 `liga`、`kern` 等）。
        public let features: [String: Int]
        /// @brief 可选的 `unicode-range` 字符覆盖集合；未声明时表示覆盖全部字符。
        public let unicodeRange: CharacterSet?
    }

    /**
     * @brief 单条已解析的 CSS 属性声明及其来源元数据。
     */
    private struct Declaration: Sendable {
        /// @brief 声明值字符串（若包含 `var()`，则保留原始未展开表达式）。
        let value: String
        /// @brief 是否带有 `!important` 优先级标记。
        let important: Bool
        // Shared rules remember the presence of var(), never its element-specific value.
        /// @brief 标记该声明是否在元素求值阶段需要展开 `var()` 自定义属性或延迟简写展开。
        var needsExpansion = false
        /// @brief 声明所在样式表的出版物路径，用于解析相对 URL。
        let path: String
        /// @brief 若声明源自延迟展开的简写属性（如 `margin`、`mask`），记录原简写属性名。
        var shorthand: String? = nil
    }

    /// @brief 底层 `CSSSyntax` 解析生成的选择器类型别名。
    private typealias Selector = CSSSyntax.Selector
    /// Scoped to a reading session. No browser or system history is queried.
    public struct LinkState: Equatable, Sendable {
        public var visited: Set<EBookChapter.Link> = []
        public var hoveredPath: [Int]?
        public var activePath: [Int]?
        public init() {}
    }

    private var links = LinkState()

    public func interacting(_ state: LinkState) -> Self {
        var copy = self
        copy.links = state
        // Structural selectors and custom properties can depend on link state.
        copy.selectorCache = CSSSyntax.Cache<[Int]>()
        copy.variableCache = VariableCache()
        return copy
    }

    /// @brief 按元素路径缓存选择器匹配结果的样式查询缓存。
    private var selectorCache = CSSSyntax.Cache<[Int]>()

    /**
     * @brief 绑定单一选择器、已解析声明表及源顺序编号的样式规则。
     */
    private struct Rule: Sendable {
        /// @brief 规则对应的匹配选择器。
        let selector: Selector
        /// @brief 规则体中解析出的有效声明字典。
        let declarations: [String: Declaration]
        /// @brief 规则在样式表加载顺序中的单调递增序号，用于同优先级决胜。
        let order: Int
    }

    /// @brief 原生排版与 SVG/布局渲染引擎支持解析的标准 CSS 属性白名单集合。
    private static let properties = Set(["font-family", "font-size", "font-style", "font-weight", "font-kerning",
        "font-synthesis", "font-synthesis-weight",
        "font-feature-settings", "font-variant-ligatures", "direction",
        "writing-mode", "-epub-writing-mode", "-webkit-writing-mode", "text-orientation", "glyph-orientation-vertical",
        "line-height", "letter-spacing", "word-spacing", "text-align", "text-align-last", "hyphens", "-webkit-hyphens", "-epub-hyphens", "text-indent", "vertical-align", "baseline-source",
        "text-combine-upright", "-epub-text-combine", "-webkit-text-combine",
        "text-decoration", "text-decoration-line", "color", "position", "inset", "top", "right", "bottom", "left", "width", "min-width",
        "max-width", "height", "min-height", "max-height", "min-inline-size", "column-span",
        "object-fit", "object-position",
        "display", "visibility", "break-before", "break-after", "margin", "margin-top", "margin-right", "margin-bottom", "margin-left",
        "padding", "padding-top", "padding-right", "padding-bottom", "padding-left", "z-index", "box-sizing",
        "background", "background-color", "background-image", "background-size", "background-position", "background-repeat",
        "background-origin", "background-clip", "background-attachment", "background-blend-mode", "box-shadow",
        "d", "fill", "stroke", "stroke-width", "fill-rule", "marker", "marker-start", "marker-mid", "marker-end",
        "stroke-linecap", "stroke-linejoin", "stroke-miterlimit", "stroke-dasharray", "stroke-dashoffset",
        "paint-order", "vector-effect", "shape-rendering", "image-rendering", "pointer-events",
        "transform", "transform-origin", "transform-box", "translate", "rotate", "scale",
        "float", "clear", "clip-path", "filter", "opacity", "overflow",
        "mix-blend-mode", "isolation",
        "text-anchor", "fill-opacity", "stroke-opacity", "dominant-baseline", "alignment-baseline", "baseline-shift",
        "stop-color", "stop-opacity", "color-interpolation", "color-interpolation-filters", "flood-color", "flood-opacity", "lighting-color",
        "clip-rule", "mask", "mask-image", "mask-mode", "mask-type", "mask-composite",
        "mask-position", "mask-size", "mask-repeat", "mask-origin", "mask-clip",
        "inline-size", "block-size", "shape-inside", "shape-subtract", "shape-padding", "shape-margin", "white-space", "tab-size",
        "text-overflow", "overflow-wrap", "word-wrap", "word-break", "x", "y", "cx", "cy", "r", "rx", "ry", "dx", "dy",
        "border-collapse", "border-spacing", "caption-side"])

    /// @brief 当前章节关联的样式支持能力提供者类型。
    private var support: any ChapterStyleSupport.Type { chapter.support }
    /// @brief 样式表所绑定的目标章节。
    private let chapter: EBookChapter
    /// @brief 可选的出版物资源提供者，用于解析外部背景图与样式资源。
    private let publication: (any ChapterResources)?
    /// @brief 内联 `data:` 图像 URL 缓存。
    private let inlineImages = EBookInlineImageCache()
    /// @brief 按最右侧复合选择器桶键（`#id`/`.class`/`tag`/`*`）分桶索引的规则表。
    private let indexed: [String: [Rule]]
    /// @brief 指示当前样式或章节内联样式是否声明了任何 `--*` 自定义属性。
    private let hasCustomProperties: Bool
    /// @brief 元素路径到已计算 CSS 自定义属性表的缓存。
    private var variableCache: VariableCache
    /// @brief 从样式表 `@font-face` 规则提取出的所有有效字体声明列表。
    public let fontFaces: [FontFace]

    /// @brief 元素级 CSS 自定义属性（`--*`）名称到计算值的映射表类型别名。
    public typealias Variables = [String: String]

    /**
     * @brief 管理单个章节内已计算 CSS 自定义属性映射的 `NSCache` 封装。
     */
    private final class VariableCache {
        /**
         * @brief 供 `NSCache` 持有的自定义属性字典引用包装。
         */
        final class Entry {
            /// @brief 元素计算得到的自定义属性表。
            let values: Variables

            /**
             * @brief 使用已计算自定义属性表初始化缓存项。
             *
             * @param values 自定义属性字典。
             */
            init(_ values: Variables) { self.values = values }
        }

        /// @brief 底层 `NSCache`（最多 512 项，总成本上限 8 MiB）。
        let entries: NSCache<NSString, Entry>

        /**
         * @brief 创建带容量和成本限制的变量缓存实例。
         */
        init() {
            entries = NSCache()
            entries.countLimit = 512
            entries.totalCostLimit = 8 * 1024 * 1024
        }
    }

    /**
     * @brief 跨章节可安全共享的不可变已编译样式表规则产物。
     */
    private struct Compiled: Sendable {
        /// @brief 分桶索引后的规则表。
        let indexed: [String: [Rule]]
        /// @brief 已提取的 `@font-face` 声明列表。
        let faces: [FontFace]
        /// @brief 编译规则中是否包含 `--*` 自定义属性声明。
        let hasCustomProperties: Bool
    }

    /**
     * @brief 出版物级外部样式表编译结果线程安全缓存。
     *
     * 每本出版物独立持有自己的规则缓存；绝不跨文档共享章节元素、已解析变量或选择器匹配缓存。
     */
    public final class RuleCache: Sendable {
        /**
         * @brief 创建一个空的外部样式表规则缓存。
         */
        public init() {}

        /**
         * @brief 绑定样式表列表与视口尺寸的缓存条目。
         */
        private struct Entry: Sendable {
            /// @brief 章节引用的外部样式表有序列表。
            let sheets: [EBookChapter.Stylesheet]
            /// @brief 编译时用于求值 `@media` 查询的视口尺寸。
            let viewport: Size2D?
            /// @brief 对应的已编译样式规则。
            let rules: Compiled
        }

        /// @brief 受自旋锁保护的近期缓存条目数组（最多保留 2 项）。
        private let entries = OSAllocatedUnfairLock(initialState: [Entry]())

        /**
         * @brief 加载并缓存仅包含外部样式表的章节 `EBookCSS`。
         *
         * I/O 与解析操作在锁外执行，避免后台分页计数与前台排版并发请求同一样式表时互相阻塞。
         *
         * @param chapter 目标章节。
         * @param publication 出版物资源提供者。
         * @param viewport 用于求值媒体查询的视口尺寸。
         * @return 绑定到 `chapter` 的 `EBookCSS` 实例。
         */
        fileprivate func load(_ chapter: EBookChapter, publication: any ChapterResources, viewport: Size2D?) -> EBookCSS {
            let sheets = chapter.stylesheets
            let matches: @Sendable (Entry) -> Bool = { $0.viewport == viewport && $0.sheets == sheets }
            if let rules = entries.withLock({ $0.first(where: matches)?.rules }) {
                return EBookCSS(chapter: chapter, publication: publication, compiled: rules)
            }
            // Do I/O and parsing outside the lock: background page counting
            // and foreground layout can request the same stylesheet.
            let media = Media(viewport: viewport)
            var loader = Stylesheets(publication: publication, media: media)
            let rules = EBookCSS.compile(chapter.support, loader.read(chapter), publication: publication, media: media)
            if loader.complete, !Task.isCancelled {
                entries.withLock { entries in
                    guard !entries.contains(where: matches) else { return }
                    // Keep the chapter parser and most recent layout viewport.
                    if entries.count >= 2 { entries.removeFirst() }
                    entries.append(Entry(sheets: sheets, viewport: viewport, rules: rules))
                }
            }
            return EBookCSS(chapter: chapter, publication: publication, compiled: rules)
        }
    }

    /**
     * @brief 为指定章节加载并编译全部样式表（含外部样式与内联 `<style>`），可复用出版物级 `RuleCache`。
     *
     * @param chapter 目标章节。
     * @param publication 提供外部样式表与资源解析能力的出版物对象。
     * @param viewport 可选的视口尺寸；为 `nil` 时对固定版面章节自动推断作者声明视口。
     */
    public init(chapter: EBookChapter, publication: any ChapterResources, viewport: Size2D? = nil) {
        let media = Media(viewport: viewport ?? Self.authoredViewport(for: chapter))
        if let cache = publication.externalStyleCache, !chapter.stylesheets.isEmpty,
           chapter.stylesheets.count <= Stylesheets.limit, chapter.stylesheets.allSatisfy(\.isExternal) {
            self = cache.load(chapter, publication: publication, viewport: media.viewport)
            return
        }
        var loader = Stylesheets(publication: publication, media: media)
        self.init(chapter: chapter, publication: publication,
                  compiled: Self.compile(chapter.support, loader.read(chapter), publication: publication, media: media))
    }

    /**
     * @brief 为独立的嵌入式 SVG 文档构建样式解析器（不访问外部出版物资源）。
     *
     * @param chapter 封装嵌入式 SVG 标记树的章节对象。
     * @param viewport 可选的视口尺寸；为 `nil` 时自动按嵌入 SVG 规则推导视口。
     */
    public init(embeddedSVG chapter: EBookChapter, viewport: Size2D? = nil) {
        let media = Media(viewport: viewport ?? Self.authoredViewport(for: chapter, embeddedSVG: true))
        var loader = Stylesheets(publication: nil, media: media)
        self.init(chapter: chapter, publication: nil,
                  compiled: Self.compile(chapter.support, loader.read(chapter), publication: nil, media: media))
    }

    /**
     * @brief 直接从给定的 CSS 源码字符串列表构建样式解析器（常用于测试或自定义样式注入）。
     *
     * @param sources 按层叠顺序排列的 CSS 源码字符串数组。
     * @param chapter 目标章节。
     * @param paths 与 `sources` 一一对应的虚拟或实际样式表路径，不足时回退到 `chapter.reference.path`。
     * @param publication 可选的出版物资源提供者。
     */
    public init(sources: [String], chapter: EBookChapter, paths: [String] = [], publication: (any ChapterResources)? = nil) {
        let media = Media(viewport: Self.authoredViewport(for: chapter))
        let sheets = sources.indices.map { (css: sources[$0], path: $0 < paths.count ? paths[$0] : chapter.reference.path) }
        self.init(chapter: chapter, publication: publication,
                  compiled: Self.compile(chapter.support, sheets, publication: publication, media: media))
    }

    /**
     * @brief 为固定版面章节或嵌入式 SVG 推导作者声明的逻辑视口尺寸。
     *
     * @param chapter 目标章节。
     * @param embeddedSVG 是否按嵌入式 SVG 模式推导，默认为 `false`。
     * @return 固定版面视口尺寸；流式章节返回 `nil`。
     */
    private static func authoredViewport(for chapter: EBookChapter, embeddedSVG: Bool = false) -> Size2D? {
        guard chapter.fixedMarkup else { return nil }
        return chapter.support.viewport(chapter, embeddedSVG: embeddedSVG)
    }

    /**
     * @brief 使用已编译规则产物初始化章节绑定的 `EBookCSS` 实例。
     *
     * @param chapter 目标章节。
     * @param publication 可选的出版物资源提供者。
     * @param compiled 已编译样式规则与字体声明。
     */
    private init(chapter: EBookChapter, publication: (any ChapterResources)?, compiled: Compiled) {
        self.chapter = chapter
        self.publication = publication
        indexed = compiled.indexed
        fontFaces = compiled.faces
        hasCustomProperties = compiled.hasCustomProperties || chapter.elements.contains { $0.attributes["style"]?.contains("--") == true }
        variableCache = VariableCache()
    }

    /**
     * @brief 将一组 CSS 源码与路径编译为分桶规则索引与 `@font-face` 声明集合。
     *
     * 支持 `@namespace`、`@media` 嵌套求值、`@font-face` 解析，并限制总规则数（4096）与字体数（256）。
     *
     * @param support 样式支持能力类型。
     * @param sheets 待编译的 `(css, path)` 样式表序列。
     * @param publication 可选出版物资源提供者。
     * @param media 媒体查询求值器。
     * @return 编译产物 `Compiled`。
     */
    private static func compile(_ support: any ChapterStyleSupport.Type, _ sheets: [(css: String, path: String)], publication: (any ChapterResources)?,
                                media: Media) -> Compiled {
        var indexed: [String: [Rule]] = [:]
        var faces: [FontFace] = []
        var order = 0
        for (source, path) in sheets {
            guard let sheet = try? CSSSheet(source, source: path) else { continue }
            sheet.visitRules(viewport: media.viewport.map { .init(width: $0.width, height: $0.height) }) { selectors, declarations, face in
                if face != nil {
                    if faces.count < 256, let font = Self.fontFace(support, declarations, path: path, publication: publication) {
                        faces.append(font)
                    }
                    return
                }
                let values = Self.parse(support, declarations, path: path)
                guard !values.isEmpty else { return }
                for selector in selectors where order < 4096 {
                    indexed[selector.key, default: []].append(Rule(selector: selector, declarations: values, order: order))
                    order += 1
                }
            }
        }
        let hasCustomProperties = indexed.values.contains { rules in
            rules.contains { $0.declarations.keys.contains(where: CSSSyntax.isCustomProperty) }
        }
        return Compiled(indexed: indexed, faces: faces, hasCustomProperties: hasCustomProperties)
    }

    /**
     * @brief 封装视口尺寸并将 CSS `@media` 查询委派给共享 `CSSSyntax.Media` 求值的轻量适配器。
     */
    private struct Media {
        /// @brief 当前排版的逻辑视口尺寸；未指定时为 `nil`。
        let viewport: Size2D?

        /**
         * @brief 判断给定的媒体查询表达式是否与当前视口条件匹配。
         *
         * @param expression CSS 媒体查询条件字符串；为 `nil` 时默认匹配。
         * @return 媒体查询成立时返回 `true`。
         */
        func matches(_ expression: String?) -> Bool {
            CSSSyntax.Media(viewport: viewport.map { .init(width: $0.width, height: $0.height) }).matches(expression)
        }
    }

    /**
     * @brief 带容量、数量、循环引用与深度限制的章节样式表及 `@import` 递归加载器。
     */
    private struct Stylesheets {
        /// @brief 可选出版物资源提供者。
        let publication: (any ChapterResources)?
        /// @brief 媒体查询求值器，用于过滤不匹配的样式表与 `@import`。
        let media: Media
        /// @brief 按层叠顺序收集的 `(css, path)` 列表。
        private var sheets: [(css: String, path: String)] = []
        /// @brief 当前正在递归加载的资源路径集合，用于检测 `@import` 环路。
        private var active: Set<String> = []
        /// @brief 标记全部外部样式表是否均成功读取（若存在失败则不写入 `RuleCache`）。
        private(set) var complete = true
        /// @brief 允许读取的剩余总字节预算（初始 2 MiB）。
        private var remainingBytes = 2 * 1024 * 1024
        /// @brief 单章节最多允许加载的样式表总数上限（128）。
        static let limit = 128
        /// @brief 剩余可加载样式表计数。
        private var remainingSheets = Self.limit
        /// @brief 指示预算充足且当前任务未被取消。
        private var available: Bool { remainingSheets > 0 && remainingBytes > 0 && !Task.isCancelled }
        /// @brief 单份样式表的字节读取上限（不超过 512 KiB 且不超过剩余总预算）。
        private var sheetLimit: Int { min(remainingBytes, 512 * 1024) }

        /**
         * @brief 初始化样式表加载器。
         *
         * @param publication 可选出版物资源提供者。
         * @param media 媒体查询求值器。
         */
        init(publication: (any ChapterResources)?, media: Media) {
            self.publication = publication
            self.media = media
        }

        /**
         * @brief 按顺序读取章节声明的全部匹配样式表及其递归 `@import` 依赖。
         *
         * @param chapter 目标章节。
         * @return 展开后的 `(css, path)` 样式表序列。
         */
        mutating func read(_ chapter: EBookChapter) -> [(css: String, path: String)] {
            for sheet in chapter.stylesheets where available {
                switch sheet {
                case let .embedded(css, condition) where media.matches(condition):
                    remainingSheets -= 1
                    add(css, path: chapter.reference.path, depth: 0)
                case let .resource(reference, condition) where media.matches(condition):
                    addResource(reference, depth: 0)
                default: break
                }
            }
            return sheets
        }

        /**
         * @brief 读取单份外部样式表资源并递归处理其中的 `@import`。
         *
         * @param reference 外部样式表资源引用。
         * @param depth 当前 `@import` 递归深度（最大 16 层）。
         */
        private mutating func addResource(_ reference: EBookReference, depth: Int) {
            guard let publication, available, depth <= 16, active.insert(reference.path).inserted else { return }
            defer { active.remove(reference.path) }
            remainingSheets -= 1
            guard let css = try? publication.stylesheet(for: reference, limit: sheetLimit) else {
                complete = false
                return
            }
            add(css, path: reference.path, depth: depth)
        }

        /**
         * @brief 扣减字节预算，先加载前置 `@import` 样式表，再追加当前样式表正文。
         *
         * @param css 样式表源码。
         * @param path 样式表所在出版物路径。
         * @param depth 当前 `@import` 递归深度。
         */
        private mutating func add(_ css: String, path: String, depth: Int) {
            let size = css.utf8.count
            guard size <= sheetLimit else { return }
            remainingBytes -= size
            let leading = EBookCSS.imports(in: EBookCSS.withoutComments(css), media: media)
            for item in leading.references where available {
                if let reference = publication?.styleResource(item, from: path) { addResource(reference, depth: depth + 1) }
            }
            sheets.append((leading.body, path))
        }
    }

    /**
     * @brief 解析样式表开头连续的 `@charset` 与 `@import` 规则，返回满足当前媒体查询的导入地址及剩余主体。
     *
     * @param css 已去除注释的 CSS 源码。
     * @param media 媒体查询求值器。
     * @return 元组 `(references, body)`，包含符合条件的导入 URL 列表与剩余规则体。
     */
    private static func imports(in css: String, media: Media) -> (references: [String], body: String) {
        var text = css.drop(while: { $0.isWhitespace || $0 == "\u{feff}" })
        var references: [String] = []
        while true {
            let prefix = text.prefix(8).lowercased()
            let keyword = prefix == "@charset" ? "@charset" : "@import"
            guard prefix.hasPrefix(keyword) else { break }
            let value = text.dropFirst(keyword.count)
            guard let first = value.first, first.isWhitespace || first == "\"" || first == "'",
                  let end = CSSSyntax.boundaries(in: value, for: [";", "{", "}"]).first(where: { _ in true }), value[end] == ";" else { break }
            let statement = value[..<end]
            text = value[value.index(after: end)...].drop(while: \.isWhitespace)
            if keyword == "@import", references.count < 128, let address = address(in: statement, allowQuoted: true),
               media.matches(String(address.rest)) {
                references.append(address.url)
            }
        }
        return (references, String(text))
    }

    /**
     * @brief 移除 CSS 源码中的块注释（`/* ... */`）。
     *
     * @param css 原始 CSS 字符串。
     * @return 移除注释后的 CSS 字符串。
     */
    private static func withoutComments(_ css: String) -> String {
        CSSSyntax.withoutComments(css)
    }

    /**
     * @brief 计算并返回指定章节元素层叠与变量展开后的所有 CSS 声明值。
     *
     * @param element 目标章节元素。
     * @param instanceRoot 可选的 SVG `<use>` 实例根路径；普通文档匹配传 `nil`。
     * @return 属性名到最终声明值字符串的字典。
     */
    public func declarations(for element: EBookChapter.Element, instanceRoot: [Int]? = nil) -> [String: String] {
        resolved(for: element, instanceRoot: instanceRoot).mapValues(\.value)
    }

    /**
     * @brief 指示当前样式表或章节内联属性中是否存在任何 `display` 或 `visibility` 声明。
     *
     * 可用于在不存在相关规则时快速跳过固定版面可见性全树扫描。
     */
    public var hasDisplayOrVisibilityStyles: Bool {
        indexed.values.contains { rules in
            rules.contains { $0.declarations["display"] != nil || $0.declarations["visibility"] != nil }
        } || chapter.elements.contains { element in
            element.attributes["display"] != nil || element.attributes["visibility"] != nil
                || element.attributes["style"]?.localizedCaseInsensitiveContains("display") == true
                || element.attributes["style"]?.localizedCaseInsensitiveContains("visibility") == true
        }
    }

    /**
     * @brief 指示当前样式表或章节内联样式中是否存在任何 `white-space` 声明。
     */
    public var hasWhitespaceStyles: Bool {
        indexed.values.contains { rules in rules.contains { $0.declarations["white-space"] != nil } }
            || chapter.elements.contains { $0.attributes["style"]?.localizedCaseInsensitiveContains("white-space") == true }
    }

    /**
     * @brief 计算 SVG 元素最终生效的 CSS 与表现属性声明。
     *
     * 在常规层叠和 `var()` 展开的基础上，进一步处理：
     * - SVG 表现属性与 `clip-path`/`d` 的 `inherit` 回溯；
     * - 独立变换属性（`translate`/`rotate`/`scale`）与 `transform` 的合成；
     * - 外部样式表中 `fill`、`stroke`、`clip-path`、`mask-image`、`marker-*`、`shape-*`、`filter` 相对 URL 的路径重定基。
     *
     * @param element 目标 SVG 元素。
     * @param instanceRoot 若处于 `<use>` 实例化子树中，则为实例根路径；否则为 `nil`。
     * @param instanceVariables 从 `<use>` 宿主继承的自定义属性表。
     * @param instancePathData 从 `<use>` 宿主继承的 SVG `d` 路径数据（用于 `d: inherit`）。
     * @return 规范化后的 SVG 样式属性字典。
     */
    public func svgDeclarations(for element: EBookChapter.Element, instanceRoot: [Int]? = nil,
                         instanceVariables: Variables = [:], instancePathData: String? = nil) -> [String: String] {
        let isSVG = element.namespace == EBookMarkup.svgNamespace
        var declarations = resolved(for: element, instanceRoot: instanceRoot, instanceVariables: instanceVariables,
                                    includePresentationAttributes: isSVG)
        if declarations["clip-path"]?.value == "inherit" {
            declarations["clip-path"] = inheritedClipDeclaration(for: element, instanceRoot: instanceRoot,
                                                               instanceVariables: instanceVariables)
                ?? Declaration(value: "none", important: false, path: chapter.reference.path)
        }
        var values = declarations.mapValues(\.value)
        let transforms = Self.individualTransforms.compactMap { property -> String? in
            guard let specified = values.removeValue(forKey: property),
                  let value = nonInheritedValue(specified, for: property, at: element),
                  !Self.transformKeywords.contains(value.lowercased()) else { return nil }
            return Self.transformFunction(value, property: property)
        }
        if !transforms.isEmpty {
            let base = values["transform"] ?? (isSVG ? element.attributes["transform"] : nil)
            let list = base.flatMap { nonInheritedValue($0, for: "transform", at: element) }
            let functions = list.flatMap { Self.transformKeywords.contains($0.lowercased()) ? nil : $0 }
            values["transform"] = (transforms + (functions.map { [$0] } ?? [])).joined(separator: " ")
        }
        // In SVG markup, rotate assigns angles to individual glyphs.
        if isSVG, let rotation = element.attributes["rotate"], CSSSyntax.mayUseVariables(rotation) {
            let variables = computedVariables(for: element, instanceRoot: instanceRoot, instanceVariables: instanceVariables)
            let expanded = CSSSyntax.expandVariables(rotation) { variables[$0] }
            values["rotate"] = expanded.flatMap { $0.isEmpty ? nil : $0 } ?? "0"
        }
        if values["d"] == "inherit" {
            values["d"] = inheritedSVGPathData(for: element, instanceRoot: instanceRoot,
                                               instanceVariables: instanceVariables, instancePathData: instancePathData)
        }
        func rebase(_ value: Substring, from path: String, acceptsImageData: Bool = false) -> String {
            guard let address = Self.address(in: value), !address.url.hasPrefix("#") else { return String(value) }
            if acceptsImageData, EBookReference.isDataURL(address.url) { return String(value) }
            if let reference = EBookReference(href: address.url, from: path) {
                let directoryDepth = chapter.reference.path.split(separator: "/").dropLast().count
                let encodedPath = reference.path.split(separator: "/").map { Self.encodeURLComponent(String($0)) }.joined(separator: "/")
                let path = String(repeating: "../", count: directoryDepth) + encodedPath
                let fragment = reference.fragment.map { "#" + Self.encodeURLComponent($0) } ?? ""
                return "url(\"\(path)\(fragment)\")\(address.rest)"
            } else {
                if publication?.styleResource(address.url, from: path) != nil { return String(value) }
                // Keep a resource that could not be resolved against the stylesheet invalid in the reading document.
                let fragment = address.url.contains("#") ? "#resource" : ""
                return "url(\"about:invalid\(fragment)\")\(address.rest)"
            }
        }
        for key in ["fill", "stroke", "clip-path", "mask-image"] + ["marker-start", "marker-mid", "marker-end"] {
            guard let declaration = declarations[key], declaration.path != chapter.reference.path else { continue }
            let value = declaration.value[...]
            if key == "mask-image" {
                values[key] = Self.components(value, separatedBy: ",")
                    .map { rebase($0, from: declaration.path, acceptsImageData: true) }.joined(separator: ",")
            } else {
                values[key] = rebase(value, from: declaration.path)
            }
        }
        for key in ["shape-inside", "shape-subtract"] {
            guard let declaration = declarations[key], declaration.path != chapter.reference.path else { continue }
            values[key] = Self.components(declaration.value[...], separatedBy: ",").map { component in
                Self.words(in: component).map { rebase($0, from: declaration.path) }.joined(separator: " ")
            }.joined(separator: ", ")
        }
        if let filter = declarations["filter"], filter.path != chapter.reference.path, filter.value.utf8.count <= 16_384 {
            var rest = filter.value.drop(while: \.isWhitespace)
            var tokens: [String] = []
            while !rest.isEmpty, tokens.count < 16 {
                if let address = Self.address(in: rest) {
                    tokens.append(rebase(rest[..<address.rest.startIndex], from: filter.path))
                    rest = address.rest
                } else if let function = Self.filterFunction(in: rest) {
                    tokens.append(String(rest[..<function.rest.startIndex]))
                    rest = function.rest
                } else { break }
                rest = rest.drop(while: \.isWhitespace)
            }
            if rest.isEmpty { values["filter"] = tokens.joined(separator: " ") }
        }
        return values
    }

    /**
     * @brief 沿祖先链向上解析 SVG 元素 `clip-path: inherit` 对应的非继承声明。
     *
     * @param element 当前 SVG 元素。
     * @param instanceRoot `<use>` 实例根路径。
     * @param instanceVariables 实例继承的自定义属性表。
     * @return 首个非 `inherit` 的 `clip-path` 声明；到达根部仍未找到时返回 `nil`。
     */
    private func inheritedClipDeclaration(for element: EBookChapter.Element, instanceRoot: [Int]?,
                                          instanceVariables: Variables) -> Declaration? {
        var path = element.path
        while !path.isEmpty, path != instanceRoot {
            path.removeLast()
            guard let parent = chapter.element(at: path) else { return nil }
            let clip = resolved(for: parent, instanceRoot: instanceRoot, instanceVariables: instanceVariables,
                                includePresentationAttributes: parent.namespace == EBookMarkup.svgNamespace)["clip-path"]
            if clip?.value != "inherit" { return clip }
        }
        return nil
    }

    /**
     * @brief 沿祖先链向上解析 SVG 元素 `d: inherit` 对应的路径数据字符串。
     *
     * @param element 当前 SVG 元素。
     * @param instanceRoot `<use>` 实例根路径。
     * @param instanceVariables 实例继承的自定义属性表。
     * @param instancePathData 实例宿主传入的继承路径数据。
     * @return 解析得到的 SVG 路径数据字符串；无可用路径时返回空串。
     */
    private func inheritedSVGPathData(for element: EBookChapter.Element, instanceRoot: [Int]?,
                                      instanceVariables: Variables, instancePathData: String?) -> String {
        var path = element.path
        while true {
            if path == instanceRoot { return instancePathData ?? "" }
            guard !path.isEmpty else { return "" }
            path.removeLast()
            guard let parent = chapter.element(at: path) else { return "" }
            let style = resolved(for: parent, instanceRoot: instanceRoot, instanceVariables: instanceVariables,
                                 includePresentationAttributes: parent.namespace == EBookMarkup.svgNamespace)
            guard let value = style["d"]?.value else { return parent.attributes["d"] ?? "" }
            if value != "inherit" { return value }
        }
    }

    /**
     * @brief 解析 CSS 函数调用形式（如 `blur(4px)`、`path("...")`），返回小写函数名、括号内参数与后续文本。
     *
     * @param text 以函数名开头的 CSS 子串。
     * @return 元组 `(name, arguments, rest)`；括号不匹配或缺少函数名时返回 `nil`。
     */
    public static func filterFunction(in text: Substring) -> (name: String, arguments: Substring, rest: Substring)? {
        guard let open = text.firstIndex(of: "("), open != text.startIndex else { return nil }
        let name = text[..<open].lowercased()
        let start = text.index(after: open)
        var depth = 1
        for index in text[start...].indices {
            if text[index] == "(" { depth += 1 }
            if text[index] == ")" { depth -= 1 }
            if depth == 0 { return (name, text[start..<index], text[text.index(after: index)...]) }
        }
        return nil
    }

    /**
     * @brief 对 URL 路径段或片段标识执行 RFC 3986 非保留字符集百分号编码。
     *
     * @param value 待编码的路径段或片段字符串。
     * @return 百分号编码后的字符串。
     */
    private static func encodeURLComponent(_ value: String) -> String {
        let unreserved = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
        return value.addingPercentEncoding(withAllowedCharacters: unreserved) ?? value
    }

    /**
     * @brief 解析元素背景相关 CSS 声明，并在其来源样式表路径下提供背景图像资源解析器。
     *
     * @param element 目标章节元素。
     * @param make 接收样式字典与相对地址解析闭包并构造调用方所需背景对象的回调。
     * @return 回调 `make` 返回的结果。
     */
    public func backgrounds<Result>(for element: EBookChapter.Element, make: ([String: String], (String) -> EBookReference?) -> Result) -> Result {
        let values = resolved(for: element)
        let path = values["background-image"]?.path ?? chapter.reference.path
        var style = values.mapValues(\.value)
        style["background-blend-mode"] = nonInheritedValue(style["background-blend-mode"], for: "background-blend-mode", at: element)
        return make(style) { address in
            if EBookReference.isDataURL(address) { return inlineImages.reference(for: address) }
            return Self.reference(address, from: path, publication: publication)
        }
    }

    /**
     * @brief 对非默认继承的 CSS 属性处理显式 `inherit` 关键字，沿祖先元素链查找实际指定值。
     *
     * @param specified 当前元素上的属性值。
     * @param property CSS 属性名。
     * @param element 当前章节元素。
     * @return 解析后的属性值；若非 `inherit` 则原样返回，若直至根部仍无有效值则返回 `nil`。
     */
    public func nonInheritedValue(_ specified: String?, for property: String, at element: EBookChapter.Element) -> String? {
        guard specified?.lowercased() == "inherit" else { return specified }
        for depth in (0..<element.path.count).reversed() {
            guard let ancestor = chapter.element(at: Array(element.path.prefix(depth))) else { continue }
            let value = declarations(for: ancestor)[property]
            if value?.lowercased() != "inherit" { return value }
        }
        return nil
    }

    public enum BlendMode: Sendable, Hashable, CaseIterable {
        case normal, multiply, screen, overlay, darken, lighten, colorDodge, colorBurn
        case hardLight, softLight, difference, exclusion, hue, saturation, color, luminosity, plusLighter
    }

    /**
     * @brief 将 CSS 混合模式名称映射为 `BlendMode`。
     *
     * @param value CSS 混合模式关键字（大小写不敏感）。
     * @return 对应的 `BlendMode`；不受支持或为 `nil` 时返回 `nil`。
     */
    public static func blendMode(_ value: String?) -> BlendMode? {
        value.flatMap { blendModes[$0.lowercased()] }
    }

    /// @brief CSS 混合模式关键字到 `BlendMode` 的静态映射表。
    private static let blendModes: [String: BlendMode] = [
        "normal": .normal, "multiply": .multiply, "screen": .screen, "overlay": .overlay,
        "darken": .darken, "lighten": .lighten, "color-dodge": .colorDodge, "color-burn": .colorBurn,
        "hard-light": .hardLight, "soft-light": .softLight, "difference": .difference, "exclusion": .exclusion,
        "hue": .hue, "saturation": .saturation, "color": .color, "luminosity": .luminosity, "plus-lighter": .plusLighter
    ]

    /**
     * @brief 校验 `mix-blend-mode` 或 `isolation` 属性值是否合法。
     *
     * @param value 声明值。
     * @param property 属性名（`isolation` 或 `mix-blend-mode`）。
     * @return 合法时返回 `true`。
     */
    private static func validCompositingValue(_ value: String, property: String) -> Bool {
        let normalized = value.lowercased()
        if ["initial", "inherit", "unset", "revert", "revert-layer"].contains(normalized) { return true }
        if property == "isolation" { return normalized == "auto" || normalized == "isolate" }
        return blendMode(normalized) != nil
    }

    /**
     * @brief 对指定元素执行选择器匹配、优先级与源序排序、规则合并及内联 `style` 覆盖。
     *
     * @param element 目标章节元素。
     * @param instanceRoot 可选的 `<use>` 实例根路径。
     * @return 层叠完成但尚未展开 `var()` 的声明字典。
     */
    private func cascaded(for element: EBookChapter.Element, instanceRoot: [Int]?) -> [String: Declaration] {
        guard !indexed.isEmpty else {
            return element.attributes["style"].map { Self.parse(support, CSSSyntax.declarations($0[...]), path: chapter.reference.path) } ?? [:]
        }
        // Preserve the original URL attributes and even CFI steps, including hidden siblings.
        func node(_ path: [Int]) -> EBookChapter.Element? {
            path == element.path ? element : chapter.selectorElement(at: path)
        }
        func attributes(_ path: [Int], _ name: String) -> [String: String] {
            guard let sibling = node(path) else { return [:] }
            return EBookChapter.Element.urlAttributes.contains(name.lowercased())
                ? sibling.selectorURLAttributes : sibling.attributes
        }
        func parent(_ path: [Int]) -> [Int]? {
            path.isEmpty || path == instanceRoot ? nil : Array(path.dropLast())
        }
        let context = CSSSyntax.Match(cache: selectorCache, name: { path in
            let item = node(path)
            return (item?.namespace, item?.name ?? "")
        }, attribute: { path, key, uri in
            if key == "id", uri == nil { return node(path)?.id }
            return attributes(path, key)[uri.map { "{\($0)}\(key)" } ?? key]
        }, anyAttribute: { path, key in
            attributes(path, key).compactMap { name, value in
                name == key || (name.hasPrefix("{") && name.hasSuffix("}\(key)")) ? value : nil
            }
        }, parent: parent, previous: { path in
            guard path != instanceRoot, let last = path.last, last > 2 else { return nil }
            return Array(path.dropLast()) + [last - 2]
        }, children: { path in
            (0..<(node(path)?.childElementCount ?? 0)).map { path + [($0 + 1) * 2] }
        }, position: { path, typed in
            guard let container = parent(path), let step = path.last else { return (1, 1) }
            if typed { return node(path)?.typePosition }
            guard let count = node(container)?.childElementCount else { return nil }
            return (step / 2, count)
        }, language: { node($0)?.language }, cacheKey: { path in
            let scope = instanceRoot?.map(String.init).joined(separator: "/") ?? "document"
            return path.map(String.init).joined(separator: "/") + "|" + scope
        }, root: { $0.isEmpty }, interaction: { path in
            var state: CSSInteraction = []
            if links.hoveredPath?.starts(with: path) == true { state.insert(.hover) }
            if links.activePath?.starts(with: path) == true { state.insert(.active) }
            if !links.visited.isEmpty, let link = node(path)?.link, links.visited.contains(link) {
                state.insert(.visited)
            }
            return state
        })
        guard let matching = try? context.matching(element.path, indexed: indexed, selector: \.selector, order: \.order)
        else { return [:] }
        var result = matching.first?.declarations ?? [:]
        for rule in matching.dropFirst() { result.merge(rule.declarations, uniquingKeysWith: Self.preferred) }
        if let style = element.attributes["style"] {
            result.merge(Self.parse(support, CSSSyntax.declarations(style[...]), path: chapter.reference.path), uniquingKeysWith: Self.preferred)
        }
        return result
    }

    /**
     * @brief 计算并返回指定元素生效的全部 CSS 自定义属性（`--*`）映射表（含继承与循环依赖检测）。
     *
     * 普通文档元素的结果会缓存在 `variableCache` 中以加速深层子树求值。
     *
     * @param element 目标章节元素。
     * @param instanceRoot 可选的 `<use>` 实例根路径。
     * @param instanceVariables 从 `<use>` 宿主继承的自定义属性表。
     * @return 自定义属性名到计算值的字典。
     */
    public func computedVariables(for element: EBookChapter.Element, instanceRoot: [Int]? = nil,
                           instanceVariables: Variables = [:]) -> Variables {
        if !hasCustomProperties { return instanceVariables }
        let cacheKey = instanceRoot == nil ? element.path.map(String.init).joined(separator: "/") as NSString : nil
        if let cacheKey, let cached = variableCache.entries.object(forKey: cacheKey) { return cached.values }
        let local = cascaded(for: element, instanceRoot: instanceRoot)
        let values = computedVariables(for: element, local: local, instanceRoot: instanceRoot, instanceVariables: instanceVariables)
        if let cacheKey {
            let cost = values.reduce(0) { $0 + $1.key.utf8.count + $1.value.utf8.count + 32 }
            variableCache.entries.setObject(VariableCache.Entry(values), forKey: cacheKey, cost: cost)
        }
        return values
    }

    /**
     * @brief 结合父元素继承变量与当前元素的本地自定义属性声明解析最终变量表。
     *
     * @param element 目标元素。
     * @param local 元素已层叠的本地声明字典。
     * @param instanceRoot 可选 `<use>` 实例根路径。
     * @param instanceVariables 宿主实例继承的自定义属性表。
     * @return 解析完成的自定义属性表。
     */
    private func computedVariables(for element: EBookChapter.Element, local: [String: Declaration],
                                   instanceRoot: [Int]?, instanceVariables: Variables) -> Variables {
        let inherited: Variables
        if element.path == instanceRoot || element.path.isEmpty {
            inherited = instanceVariables
        } else if let parent = chapter.element(at: Array(element.path.dropLast())) {
            inherited = computedVariables(for: parent, instanceRoot: instanceRoot, instanceVariables: instanceVariables)
        } else { inherited = instanceVariables }
        let custom = local.filter { CSSSyntax.isCustomProperty($0.key) }.mapValues(\.value)
        guard !custom.isEmpty else { return inherited }
        return CSSSyntax.variables(custom, inheriting: inherited)
    }

    /**
     * @brief 执行完整的元素声明求解流程：层叠、合并 SVG 表现属性、展开 `var()`、延迟简写展开及展开后合法性回退。
     *
     * @param element 目标元素。
     * @param instanceRoot 可选 `<use>` 实例根路径。
     * @param instanceVariables 宿主实例继承的自定义属性表。
     * @param includePresentationAttributes 是否将 SVG 元素属性作为表现属性参与变量展开与求值。
     * @return 剔除 `--*` 声明后的最终属性声明字典。
     */
    private func resolved(for element: EBookChapter.Element, instanceRoot: [Int]? = nil,
                          instanceVariables: Variables = [:], includePresentationAttributes: Bool = false) -> [String: Declaration] {
        let local = cascaded(for: element, instanceRoot: instanceRoot)
        var output = local
        if includePresentationAttributes {
            if output["clip-path"] == nil, let value = element.attributes["clip-path"], !CSSSyntax.mayUseVariables(value) {
                output["clip-path"] = Declaration(value: support.clipValue(value) ?? "none",
                                                  important: false, path: chapter.reference.path)
            }
            for (property, value) in element.attributes where (Self.properties.contains(property) || support.additionalProperties.contains(property))
                && !Self.individualTransforms.contains(property) && CSSSyntax.mayUseVariables(value) {
                let shorthand = property == "marker" || property == "mask" ? property : nil
                for key in support.expand(property, value: value, pending: CSSSyntax.mayUseVariables(value)).keys
                    where output[key] == nil && (shorthand == nil || element.attributes[key] == nil) {
                    output[key] = Declaration(value: value, important: false, needsExpansion: true,
                                              path: chapter.reference.path, shorthand: shorthand)
                }
            }
        }
        var variables: Variables?
        for (key, declaration) in output {
            if CSSSyntax.isCustomProperty(key) {
                output.removeValue(forKey: key)
                continue
            }
            guard declaration.needsExpansion else { continue }
            if variables == nil {
                variables = hasCustomProperties
                    ? computedVariables(for: element, local: local, instanceRoot: instanceRoot, instanceVariables: instanceVariables)
                    : instanceVariables
            }
            var value = CSSSyntax.expandVariables(declaration.value) { variables?[$0] }
            if value?.isEmpty == true { value = nil }
            if let shorthand = declaration.shorthand {
                value = value.flatMap { support.expand(shorthand, value: $0, pending: CSSSyntax.mayUseVariables($0))[key] }
                if shorthand == "inset", value == nil { value = "auto" }
                if shorthand == "margin", value == nil { value = "0" }
            }
            if key == "paint-order", let candidate = value, !Self.validPaintOrder(support, candidate) { value = nil }
            if key == "shape-rendering", value.map(Self.validShapeRendering) != true { value = "unset" }
            if key == "image-rendering", value.map(support.supportsSampling) != true { value = "unset" }
            if key == "pointer-events", value.map({ Self.validPointerEvents(support, $0) }) != true { value = "unset" }
            if Self.fontFeatureProperties.contains(key),
               value.map({ Self.validFontFeatures($0, property: key) }) != true { value = "unset" }
            if ["object-fit", "object-position"].contains(key),
               value.map({ Self.validObjectPlacement(support, $0, property: key) }) != true { value = "initial" }
            if key == "z-index", value.map(Self.validZIndex) != true { value = "auto" }
            if key == "clip-path" { value = value.flatMap(support.clipValue) ?? "none" }
            if key == "d" { value = value.flatMap { Self.svgPathDeclaration(support, $0) } ?? "" }
            if value == nil, includePresentationAttributes, !Self.individualTransforms.contains(key),
               element.attributes[key] != nil || declaration.shorthand.map({ element.attributes[$0] != nil }) == true {
                value = Self.invalidPresentationValue(key)
            }
            output[key] = value.map { Declaration(value: $0, important: declaration.important, path: declaration.path) }
        }
        if let display = output["display"], display.value != "none", display.value.lowercased() == "none" {
            output["display"] = Declaration(value: "none", important: display.important, path: display.path)
        }
        return output
    }

    /**
     * @brief 返回 SVG 表现属性在 `var()` 展开失效时应使用的规范初始/回退值。
     *
     * @param property SVG 表现属性名。
     * @return 对应的回退值字符串；无特定回退值时返回 `nil`。
     */
    private static func invalidPresentationValue(_ property: String) -> String? {
        switch property {
        case "fill", "stroke": return "unset"
        case "clip-path", "mask-image", "filter", "marker-start", "marker-mid", "marker-end": return "none"
        case "opacity", "fill-opacity", "stroke-opacity": return "1"
        case "x", "y", "cx", "cy", "r", "dx", "dy", "rotate", "baseline-shift": return "0"
        case "width", "height", "rx", "ry", "dominant-baseline", "alignment-baseline": return "auto"
        case "visibility": return "visible"
        case "display": return "inline"
        case "paint-order": return "initial"
        default: return nil
        }
    }

    /**
     * @brief 解析 CSS `font-family` 列表，去除首尾空白与引号并过滤空项。
     *
     * @param source `font-family` 属性值字符串。
     * @return 按优先级顺序排列的字体族名称数组。
     */
    public static func families(_ source: String) -> [String] {
        CSSSyntax.families(source)
    }

    /// @brief 支持解析为 OpenType 特性表的字体特性 CSS 属性集合。
    private static let fontFeatureProperties: Set<String> = ["font-feature-settings", "font-variant-ligatures"]

    /**
     * @brief 将 `font-feature-settings` 或 `font-variant-ligatures` 声明解析为 OpenType 四字符标签开关字典。
     *
     * @param source 属性值字符串。
     * @param property 属性名（`font-feature-settings` 或 `font-variant-ligatures`）。
     * @return 4 字节 ASCII 标签到整型值（`0`/`1`/索引）的映射表；语法非法时返回 `nil`。
     */
    public static func fontFeatures(_ source: String, property: String) -> [String: Int]? {
        CSSSyntax.fontFeatures(source, property: property)
    }

    /**
     * @brief 校验字体特性属性值是否为 CSS 全局关键字或合法的 OpenType 特性声明。
     *
     * @param value 属性值字符串。
     * @param property 属性名。
     * @return 合法时返回 `true`。
     */
    private static func validFontFeatures(_ value: String, property: String) -> Bool {
        ["inherit", "unset", "revert", "revert-layer"].contains(value.lowercased()) || fontFeatures(value, property: property) != nil
    }

    /**
     * @brief 解析 `@font-face` 声明块并构建 `FontFace` 描述。
     *
     * @param support 样式支持能力类型。
     * @param source `@font-face` 大括号内部的声明文本。
     * @param path 样式表所在出版物路径。
     * @param publication 可选出版物资源提供者。
     * @return 有效的 `FontFace` 实例；缺少 `font-family` 或有效 `src` 时返回 `nil`。
     */
    private static func fontFace(_ support: any ChapterStyleSupport.Type, _ source: [CSSSyntax.Declaration], path: String, publication: (any ChapterResources)?) -> FontFace? {
        let declarations = parse(support, source, path: path,
                                 allowing: ["font-family", "font-style", "font-weight", "src", "font-feature-settings", "unicode-range"])
        guard let name = declarations["font-family"]?.value, let family = families(name).first,
              let src = declarations["src"]?.value else { return nil }
        let sources = components(src[...], separatedBy: ",").prefix(16).compactMap { component -> EBookReference? in
            guard let address = address(in: component) else { return nil }
            return reference(address.url, from: path, publication: publication)
        }
        guard !sources.isEmpty else { return nil }
        let weight = declarations["font-weight"]?.value.lowercased() ?? "normal"
        let slant = declarations["font-style"]?.value.lowercased() ?? "normal"
        let features = declarations["font-feature-settings"].flatMap { fontFeatures($0.value, property: "font-feature-settings") } ?? [:]
        return FontFace(family: family, weight: weight == "bold" ? 700 : Int(weight).flatMap { (1...1000).contains($0) ? $0 : nil } ?? 400,
                        italic: slant == "italic" || slant.hasPrefix("oblique"), sources: sources, features: features,
                        unicodeRange: declarations["unicode-range"].flatMap { unicodeRange($0.value) })
    }

    /**
     * @brief 解析 `@font-face` 的 `unicode-range` 列表（支持单码点、区间 `U+A-B` 与通配符 `U+4??`）。
     *
     * 自动跳过 UTF-16 代理项码位区间 `0xD800...0xDFFF`。
     *
     * @param value `unicode-range` 属性值字符串。
     * @return 解析得到的 `CharacterSet`；存在语法错误或非法码点范围时返回 `nil`。
     */
    private static func unicodeRange(_ value: String) -> CharacterSet? {
        func codePoint(_ text: Substring) -> UInt32? {
            guard (1...6).contains(text.utf8.count), text.utf8.allSatisfy({
                (48...57).contains($0) || (65...70).contains($0) || (97...102).contains($0)
            }) else { return nil }
            return UInt32(text, radix: 16)
        }
        var coverage = CharacterSet()
        for token in value.split(separator: ",", omittingEmptySubsequences: false) {
            let token = token.trimmingCharacters(in: .whitespacesAndNewlines)
            guard token.hasPrefix("U+") || token.hasPrefix("u+") else { return nil }
            let payload = token.dropFirst(2)
            let lower: UInt32
            let upper: UInt32
            if let wildcard = payload.firstIndex(of: "?") {
                let digits = payload[..<wildcard]
                let suffix = payload[wildcard...]
                guard payload.utf8.count <= 6, suffix.allSatisfy({ $0 == "?" }),
                      let prefix = digits.isEmpty ? 0 : codePoint(digits) else { return nil }
                let shift = suffix.utf8.count * 4
                lower = prefix << shift
                upper = lower + (1 << shift) - 1
            } else {
                let bounds = payload.split(separator: "-", omittingEmptySubsequences: false)
                guard (1...2).contains(bounds.count), let first = codePoint(bounds[0]),
                      let last = codePoint(bounds[bounds.count - 1]) else { return nil }
                lower = first
                upper = last
            }
            guard lower <= upper, upper <= 0x10ffff else { return nil }
            // Surrogate code points have no Unicode scalar, even inside a valid authored interval.
            for block: ClosedRange<UInt32> in [0...0xd7ff, 0xe000...0x10ffff] {
                let start = max(lower, block.lowerBound)
                let end = min(upper, block.upperBound)
                if start <= end, let first = Unicode.Scalar(start), let last = Unicode.Scalar(end) {
                    coverage.insert(charactersIn: first...last)
                }
            }
        }
        return coverage
    }

    /**
     * @brief 基于样式表所在路径将 CSS 资源 URL 解析为 `EBookReference`。
     *
     * @param url 原始 URL 字符串。
     * @param path 来源样式表的出版物路径。
     * @param publication 可选出版物资源提供者。
     * @return 解析得到的资源引用；无效地址时返回 `nil`。
     */
    private static func reference(_ url: String, from path: String, publication: (any ChapterResources)?) -> EBookReference? {
        if let publication { return publication.styleResource(url, from: path) }
        return EBookReference(href: url, from: path)
    }

    /**
     * @brief 从 CSS 词法片段开头提取 `url(...)` 或（当 `allowQuoted` 为 `true` 时）裸引号字符串地址。
     *
     * @param source 输入 CSS 子串。
     * @param allowQuoted 是否允许无 `url()` 包裹的纯引号字符串（如 `@import "..."`），默认为 `false`。
     * @return 元组 `(url, rest)`，分别为提取出的非空 URL 与紧随其后的剩余子串；不匹配时返回 `nil`。
     */
    public static func address(in source: Substring, allowQuoted: Bool = false) -> (url: String, rest: Substring)? {
        CSSSyntax.address(source, quoted: allowQuoted)
    }


    /**
     * @brief 解析 CSS `d` 属性值（`path("...")`、引号路径串或 `none`/`inherit` 关键字）并校验路径有效性。
     *
     * @param support 样式支持能力类型。
     * @param value `d` 属性原始声明值。
     * @return 规范化后的路径数据、`"inherit"` 或 `""`；语法或路径非法时返回 `nil`。
     */
    private static func svgPathDeclaration(_ support: any ChapterStyleSupport.Type, _ value: String) -> String? {
        let value = value.trimmingCharacters(in: .whitespacesAndNewlines)
        switch value.lowercased() {
        case "inherit": return "inherit"
        case "none", "initial", "unset", "revert", "revert-layer": return ""
        default: break
        }
        let argument: Substring
        if let first = value.first, first == "\"" || first == "'" {
            argument = value[...]
        } else {
            guard let function = filterFunction(in: value[...]), function.name == "path", function.rest.isEmpty else { return nil }
            argument = function.arguments
        }
        let quoted = argument.trimmingCharacters(in: .whitespacesAndNewlines)
        guard support.supportsPathSize(quoted),
              let (data, rest) = CSSSyntax.quotedCSSString(quoted[...]), rest.isEmpty,
              support.supportsPath(data) else { return nil }
        return data
    }


    /**
     * @brief 校验 SVG `paint-order` 属性值是否有效。
     *
     * @param support 样式支持能力类型。
     * @param value 属性值。
     * @return 有效时返回 `true`。
     */
    private static func validPaintOrder(_ support: any ChapterStyleSupport.Type, _ value: String) -> Bool {
        ["inherit", "initial", "unset", "revert"].contains(value) || support.supportsPaintOrder(value)
    }

    /**
     * @brief 校验 SVG `shape-rendering` 属性值是否有效。
     *
     * @param value 属性值。
     * @return 有效时返回 `true`。
     */
    private static func validShapeRendering(_ value: String) -> Bool {
        ["auto", "optimizespeed", "crispedges", "geometricprecision",
         "inherit", "initial", "unset", "revert", "revert-layer"].contains(value.lowercased())
    }

    /**
     * @brief 校验 `pointer-events` 属性值是否有效。
     *
     * @param support 样式支持能力类型。
     * @param value 属性值。
     * @return 有效时返回 `true`。
     */
    private static func validPointerEvents(_ support: any ChapterStyleSupport.Type, _ value: String) -> Bool {
        let value = value.lowercased()
        return support.supportsPointerEvents(value)
            || ["inherit", "initial", "unset", "revert", "revert-layer"].contains(value)
    }

    /**
     * @brief 校验 `object-fit` 或 `object-position` 属性值是否有效。
     *
     * @param support 样式支持能力类型。
     * @param value 属性值。
     * @param property 属性名。
     * @return 有效时返回 `true`。
     */
    private static func validObjectPlacement(_ support: any ChapterStyleSupport.Type, _ value: String, property: String) -> Bool {
        if ["initial", "inherit", "unset", "revert", "revert-layer"].contains(value.lowercased()) { return true }
        return support.supportsObjectPlacement(value, property: property)
    }

    /**
     * @brief 校验 `z-index` 属性值是否为整数或合法 CSS 关键字。
     *
     * @param value 属性值。
     * @return 有效时返回 `true`。
     */
    private static func validZIndex(_ value: String) -> Bool {
        Int(value) != nil || ["auto", "inherit", "initial", "unset", "revert", "revert-layer"].contains(value.lowercased())
    }

    // CSS composes these properties before the existing transform function list.
    /// @brief 按 CSS 规范合成顺序排列的独立变换属性列表（先于 `transform` 生效）。
    private static let individualTransforms = ["translate", "rotate", "scale"]
    /// @brief 独立变换与 `transform` 属性中的无变换/全局关键字集合。
    private static let transformKeywords: Set<String> = ["none", "inherit", "initial", "unset", "revert", "revert-layer"]

    /**
     * @brief 将独立 CSS 变换属性（`translate`、`rotate`、`scale`）转换为等效的标准 `transform` 函数调用文本。
     *
     * @param value 独立变换属性值。
     * @param property 属性名（`translate`/`rotate`/`scale`）。
     * @return 等效变换函数字符串（如 `translate(...)`、`rotate3d(...)`、`scale(...)`）；非法时返回 `nil`。
     */
    private static func transformFunction(_ value: String, property: String) -> String? {
        guard value.utf8.count <= 16_384 else { return nil }
        let parts = words(in: value[...])
        switch property {
        case "translate":
            guard (1...3).contains(parts.count),
                  parts.allSatisfy({ EBookCSSMeasurement(String($0), allowsViewportUnits: true) != nil }),
                  parts.count != 3 || !parts[2].contains("%") else { return nil }
            let function = parts.count == 3 ? "translate3d" : "translate"
            return "\(function)(\(parts.joined(separator: ", ")))"
        case "rotate":
            func angle(_ part: Substring) -> Double? {
                if Double(part) == 0 { return 0 }
                return EBookCSSMeasurement(String(part), dimension: .angle)?.resolve(relative: 0, em: 0)
            }
            func rotation(_ axis: ArraySlice<Substring>, by radians: Double) -> String? {
                if axis.isEmpty { return "rotate(\(radians)rad)" }
                if axis.count == 1, let keyword = axis.first?.lowercased(), ["x", "y", "z"].contains(keyword) {
                    return "rotate\(keyword)(\(radians)rad)"
                }
                let vector = axis.compactMap { EBookCSSMeasurement(String($0), dimension: .number)?.resolve(relative: 0, em: 0) }
                guard axis.count == 3, vector.count == 3 else { return nil }
                if vector[0] == 0, vector[1] == 0 {
                    let turn = vector[2] == 0 ? 0 : vector[2] < 0 ? -radians : radians
                    return "rotate(\(turn)rad)"
                }
                return "rotate3d(\(vector[0]), \(vector[1]), \(vector[2]), \(radians)rad)"
            }
            guard [1, 2, 4].contains(parts.count) else { return nil }
            return parts.last.flatMap(angle).flatMap { rotation(parts.dropLast(), by: $0) }
                ?? parts.first.flatMap(angle).flatMap { rotation(parts.dropFirst(), by: $0) }
        case "scale":
            let values = parts.compactMap { EBookCSSMeasurement.numberOrPercentage(String($0)) }
            guard (1...3).contains(parts.count), values.count == parts.count else { return nil }
            if values.count == 3, values[2] != 1 { return "scale3d(\(values[0]), \(values[1]), \(values[2]))" }
            return "scale(\(values[0]), \(values[values.count == 1 ? 0 : 1]))"
        default:
            return nil
        }
    }

    /**
     * @brief 解析 CSS 声明块（规则体或内联 `style` 属性），完成厂商前缀规范化、合法性校验与简写展开。
     *
     * @param support 样式支持能力类型。
     * @param source 分号分隔的声明文本子串。
     * @param path 来源样式表的出版物路径。
     * @param allowed 可选属性名白名单；为 `nil` 时使用默认受支持属性集与 `support.additionalProperties`。
     * @return 解析并按 `!important` 与后写优先合并后的声明字典。
     */
    private static func parse(_ support: any ChapterStyleSupport.Type, _ source: [CSSSyntax.Declaration], path: String, allowing allowed: Set<String>? = nil) -> [String: Declaration] {
        var result: [String: Declaration] = [:]
        for entry in source {
            let name = entry.name
            let custom = CSSSyntax.isCustomProperty(name)
            let property = switch custom ? name : name.lowercased() {
            case "-webkit-transform": "transform"
            case "-webkit-transform-origin": "transform-origin"
            case "-webkit-box-shadow": "box-shadow"
            case "page-break-before": "break-before"
            case "page-break-after": "break-after"
            case let prefixed where prefixed.hasPrefix("-webkit-")
                && support.isFlexProperty(String(prefixed.dropFirst("-webkit-".count))):
                String(prefixed.dropFirst("-webkit-".count))
            case let standard: standard
            }
            guard custom || (allowed?.contains(property) ?? (properties.contains(property) || support.additionalProperties.contains(property))) else { continue }
            var value = entry.value
            let important = entry.important
            if (property == "break-before" || property == "break-after"),
               name.lowercased().hasPrefix("page-break-"), value.lowercased() == "always" {
                value = "page"
            }
            let usesVariables = CSSSyntax.mayUseVariables(value)
            if property == "d", !usesVariables {
                guard let pathData = svgPathDeclaration(support, value) else { continue }
                value = pathData
            }
            if property == "clip-path", !usesVariables {
                guard let clip = support.clipValue(value) else { continue }
                value = clip
            }
            if property == "paint-order", !usesVariables, !validPaintOrder(support, value) { continue }
            if property == "shape-rendering", !usesVariables, !validShapeRendering(value) { continue }
            if property == "image-rendering", !usesVariables, !support.supportsSampling(value) { continue }
            if property == "pointer-events", !usesVariables, !validPointerEvents(support, value) { continue }
            if property == "unicode-range", unicodeRange(value) == nil { continue }
            if fontFeatureProperties.contains(property), !usesVariables, !validFontFeatures(value, property: property) { continue }
            if ["object-fit", "object-position"].contains(property), !usesVariables,
               !validObjectPlacement(support, value, property: property) { continue }
            if property == "z-index", !usesVariables, !validZIndex(value) { continue }
            if individualTransforms.contains(property), !usesVariables,
               !transformKeywords.contains(value.lowercased()), transformFunction(value, property: property) == nil { continue }
            if property == "box-shadow", !usesVariables, !support.supportsShadow(value) { continue }
            if ["mix-blend-mode", "isolation"].contains(property), !usesVariables,
               !validCompositingValue(value, property: property) { continue }
            if property.hasPrefix("background-"), !usesVariables, !support.supportsBackground(property, value) { continue }
            if ["margin-top", "margin-right", "margin-bottom", "margin-left"].contains(property), !usesVariables,
               !["auto", "inherit", "initial", "unset", "revert", "revert-layer"].contains(value.lowercased()),
               EBookCSSMeasurement(value, allowsViewportUnits: true) == nil { continue }
            let pending = usesVariables && (property == "mask" || property == "marker" || property == "inset" || property == "margin"
                || property == "border-radius" || property == "background" || support.isShorthand(property))
            for (key, component) in support.expand(property, value: value, pending: usesVariables) {
                let needsExpansion = pending || (component == value ? usesVariables : CSSSyntax.mayUseVariables(component))
                let declaration = Declaration(value: pending ? value : component, important: important,
                                              needsExpansion: needsExpansion, path: path, shorthand: pending ? property : nil)
                result[key] = result[key].map { preferred($0, declaration) } ?? declaration
            }
        }
        return result
    }

    /**
     * @brief 按顶层分隔符拆分 CSS 子串，自动忽略引号、转义、圆括号（及可选方括号）内部的分隔符。
     *
     * @param source 待拆分的 CSS 子串。
     * @param separator 顶层分隔字符（如 `,`、`;`、`:`）。
     * @param skippingBrackets 是否跳过方括号 `[...]` 内部内容，默认为 `false`。
     * @return 拆分得到的子串数组。
     */
    public static func components(_ source: Substring, separatedBy separator: Character, skippingBrackets: Bool = false) -> [Substring] {
        CSSSyntax.components(source, separatedBy: separator, skippingBrackets: skippingBrackets)
    }

    /**
     * @brief 按顶层 CSS 空白字符拆分非空词元，自动保持引号与圆括号内的表达式完整。
     *
     * @param source 待拆分的 CSS 子串。
     * @return 拆分出的非空词元子串数组。
     */
    public static func words(in source: Substring) -> [Substring] {
        CSSSyntax.words(in: source)
    }

    /**
     * @brief 比较先后两条同名声明，依据 `!important` 与后声明覆盖原则返回胜出者。
     *
     * @param first 先前的声明。
     * @param second 随后的声明。
     * @return 层叠胜出的声明。
     */
    private static func preferred(_ first: Declaration, _ second: Declaration) -> Declaration {
        first.important && !second.important ? first : second
    }
}
