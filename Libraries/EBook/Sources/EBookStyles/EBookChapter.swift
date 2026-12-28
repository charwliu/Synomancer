/**
 * @file EBookChapter.swift
 * @brief 定义电子书章节模型、已解析章节缓存以及从标记树构建章节的构建器。
 */

import PublicationCore
import Foundation
import GraphicsCore
import os

/**
 * @brief 表示已完成解析的单个电子书章节内容、元素树、注音读音、公式与定位索引。
 *
 * 封装了章节正文文本、SVG 定义文本、结构元素、样式表引用、链接、注音及固定版面元信息，
 * 并提供全文检索、朗读分段、EPUB CFI 以及 KF8 源码位置的双向映射能力。
 */
public struct EBookChapter: Sendable {
    /**
     * @brief 解析 SVG `visibility` 属性或样式值并结合继承状态判定元素是否可见。
     *
     * @param value 元素自身的 `visibility` 属性或样式字符串，可为 `nil`。
     * @param inherited 从父元素继承的可见性状态，默认为 `true`。
     * @return 元素最终是否可见；`visible`/`initial` 返回 `true`，`hidden`/`collapse` 返回 `false`，其余沿用 `inherited`。
     */
    public static func svgVisibility(_ value: String?, inheriting inherited: Bool = true) -> Bool {
        switch value?.lowercased() {
        case "visible", "initial": true
        case "hidden", "collapse": false
        default: inherited
        }
    }

    /// @brief 章节全文搜索文本提取规则的版本号，用于在提取逻辑变更时触发索引重建。
    public static let searchTextVersion = 19
    /// @brief 不作为可视化正文参与固定版面检索的 SVG 描述类元素标签集合。
    fileprivate static let svgDescriptionElements: Set<String> = ["title", "desc", "metadata"]

    /**
     * @brief 章节内超链接指向的目标类型。
     */
    public enum Link: Equatable, Sendable {
        /// @brief 指向同一电子书内部资源或锚点的引用。
        case book(EBookReference)
        /// @brief 指向外部 HTTP/HTTPS 网页地址的链接。
        case web(URL)
    }

    /**
     * @brief 章节声明或引用的 CSS 样式表来源。
     */
    public enum Stylesheet: Equatable, Sendable {
        /// @brief 内嵌于 `<style>` 标签的 CSS 源码及其可选媒体查询条件。
        case embedded(String, media: String?)
        /// @brief 通过 `<link>` 或 XML 处理指令引用的外部样式表资源及其可选媒体查询条件。
        case resource(EBookReference, media: String?)

        /// @brief 指示当前样式表是否来自外部资源文件（即 `.resource`）。
        public var isExternal: Bool {
            if case .resource = self { return true }
            return false
        }
    }

    /**
     * @brief 章节标记树中单个已解析元素的元数据、属性、文本范围与结构位置。
     */
    public struct Element: Sendable {
        /// @brief 在 CSS 属性选择器中按原始作者 URL 匹配的 HTML/SVG URL 属性名集合。
        public static let urlAttributes: Set<String> = ["action", "data", "formaction", "href", "ping", "poster", "src", "srcdoc", "srcset"]

        /// @brief 该元素在文档树中的 EPUB CFI 偶数步骤路径。
        public let path: [Int]
        /// @brief 规范化为小写的本地元素标签名。
        public let name: String
        /// @brief 元素所属的 XML 命名空间 URI；无显式命名空间时为 `nil`。
        public let namespace: String?
        /// @brief 经过安全过滤（排除事件处理器与部分原始 URL 属性）后的元素属性字典。
        public let attributes: [String: String]
        /// @brief 元素自身声明或继承自祖先的语言标签（如 `xml:lang` / `lang`）。
        public let language: String?
        /// @brief 元素自身声明或继承自祖先的书写方向属性（`dir`）。
        public let direction: String?
        /// @brief 若元素为有效超链接，则为其解析后的链接目标；否则为 `nil`。
        public let link: Link?
        /// @brief 若元素承载图像（如 `<img>`、`<image>` 或图像型 `<object>`），则为其资源引用。
        public let image: EBookReference?
        /// @brief 辅助文本内容（例如 `<rt>` 注音或 MathML `<annotation>` 文本）。
        public let auxiliaryText: EBookText?
        /// @brief 该元素在章节正文 `text` 中覆盖的 UTF-16 字符范围。
        public var range: Range<Int>
        /// @brief 若元素位于 SVG 定义区（如 `<defs>`），其在 `svgDefinitionText` 中的 UTF-16 字符范围。
        public var svgDefinitionRange: Range<Int>? = nil
        /// @brief 仅供 CSS 属性选择器匹配的原始 URL 类属性字典，不直接暴露给绘制逻辑。
        public var selectorURLAttributes: [String: String] = [:]
        /// @brief 作者原始标记中该元素直接包含的子元素数量（含被忽略或隐藏的兄弟元素）。
        public var childElementCount = 0
        /// @brief 当前元素在同父、同标签且同命名空间兄弟元素中的 1 基序号及总数，供 `*-of-type` 伪类使用。
        public var typePosition: (index: Int, count: Int) = (1, 1)

        /// @brief 元素的标识符，优先取 `id` 属性，其次回退到 `xml:id`。
        public var id: String? { attributes["id"] ?? attributes["xml:id"] }
        /// @brief 指示元素标签名是否属于标准块级 HTML 元素。
        public var isBlock: Bool { EBookChapterBuilder.isBlock(name) }
        /// @brief 指示元素是否为数学公式（`<math>` 元素或带有 `role="math"` 的 `<img>`）。
        public var isFormula: Bool {
            name == "math" || (name == "img" && attributes["role"]?.split(whereSeparator: \.isWhitespace).contains("math") == true)
        }
    }

    /**
     * @brief 记录单个注音（Ruby）读音与其对应基准正文文本范围的绑定关系。
     */
    public struct RubyReading: Sendable {
        /// @brief 对应 `<rt>` 元素在文档树中的路径。
        public let path: [Int]
        /// @brief 该注音所标注的正文基准文本在章节 `text` 中的 UTF-16 范围。
        public let base: Range<Int>
        /// @brief 注音文本内容。
        public let text: EBookText
    }

    /**
     * @brief 在章节构建期间配对 `<ruby>` 内 `<rb>` / 隐式基准文本与 `<rt>` 读音的状态机。
     */
    private struct RubyPairing {
        /// @brief 尚未分配给 `<rt>` 的基准文本扫描起始偏移。
        private var start: Int
        /// @brief 当前批次中显式通过 `<rb>` 收集的基准文本范围列表。
        var explicitBases: [Range<Int>] = []
        /// @brief 当前待消耗的基准文本单元切片。
        private var remainingBases: ArraySlice<Range<Int>> = []
        /// @brief 当前批次注音容器的父元素路径（区分 `<ruby>` 与 `<rtc>`）。
        private var annotationParent: [Int]?

        /**
         * @brief 使用 `<ruby>` 基准文本起始偏移初始化配对器。
         *
         * @param start `<ruby>` 在章节正文中的起始 UTF-16 偏移。
         */
        init(start: Int) { self.start = start }

        /**
         * @brief 为下一个 `<rt>` 元素分配对应的基准文本范围。
         *
         * @param end 当前 `<rt>` 开始前的正文边界偏移。
         * @param parent 当前 `<rt>` 的父节点路径。
         * @param span `<rt>` 的 `rbspan` 跨度值（至少为 1）。
         * @param body 章节正文 `NSString`，用于过滤纯空白隐式基准片段。
         * @return 匹配到的基准文本 UTF-16 范围；若无可用基准或父容器不匹配则返回 `nil`。
         */
        mutating func nextBase(endingAt end: Int, parent: [Int], span: Int, in body: NSString) -> Range<Int>? {
            if start < end || !explicitBases.isEmpty {
                var units: [Range<Int>] = []
                var cursor = start
                func appendImplicit(through boundary: Int) {
                    if cursor < boundary, !body.substring(with: NSRange(cursor..<boundary)).allSatisfy(\.isWhitespace) {
                        units.append(cursor..<boundary)
                    }
                }
                for base in explicitBases {
                    appendImplicit(through: base.lowerBound)
                    units.append(base)
                    cursor = base.upperBound
                }
                appendImplicit(through: end)
                remainingBases = units[...]
                explicitBases.removeAll(keepingCapacity: true)
                annotationParent = parent
                start = end
            }
            guard annotationParent == parent else { return nil }
            let covered = remainingBases.prefix(min(span, remainingBases.count))
            guard let first = covered.first, let last = covered.last else { return nil }
            remainingBases = remainingBases.dropFirst(covered.count)
            return first.lowerBound..<last.upperBound
        }
    }

    /**
     * @brief 表示在注音（Ruby）文本中命中的搜索结果定位信息。
     */
    public struct RubySearchMatch: Equatable, Sendable {
        /**
         * @brief 创建注音搜索命中描述。
         *
         * @param path 对应 `<rt>` 元素在文档树中的路径。
         * @param base 被标注的正文基准文本 UTF-16 范围。
         * @param range 命中片段在注音文本内的 UTF-16 范围。
         */
        public init(path: [Int], base: Range<Int>, range: Range<Int>) {
            self.path = path
            self.base = base
            self.range = range
        }

        /// @brief 命中注音对应的 `<rt>` 元素路径。
        public let path: [Int]
        /// @brief 该注音关联的正文基准文本 UTF-16 范围。
        public let base: Range<Int>
        /// @brief 命中子串在注音文本内的 UTF-16 范围。
        public let range: Range<Int>
    }

    /**
     * @brief 搜索结果在章节中的目标归属位置。
     */
    public enum SearchTarget {
        /// @brief 命中章节正文中的指定 UTF-16 范围（已自动扩展完整覆盖重叠公式）。
        case body(Range<Int>)
        /// @brief 命中注音读音文本中的指定位置。
        case ruby(RubySearchMatch)
    }

    /// @brief 本章节在电子书书脊（spine）中的零基索引。
    public let spineIndex: Int
    /// @brief 指向本章节源文档的出版物引用。
    public let reference: EBookReference
    /// @brief 章节主体可读文本及源码位置映射。
    public let text: EBookText
    /// @brief 位于 SVG 定义区块（如 `<defs>`）内的文本集合。
    public let svgDefinitionText: EBookText
    /// @brief 章节中解析出的所有数学公式列表。
    public let formulas: [EBookFormula]
    /// @brief 章节中参与布局与语义索引的文档元素列表（按前序遍历排列）。
    public let elements: [Element]
    /// @brief 章节中所有已配对的注音（Ruby）读音列表。
    public let rubyReadings: [RubyReading]
    /// @brief 适用于本章节的样式表列表（含共享样式、内嵌样式与外部链接样式）。
    public let stylesheets: [Stylesheet]
    /// @brief 若该章节为纯图像固定页，则指向页面主图像的资源引用。
    public let imagePage: EBookReference?
    /// @brief 从 `<meta name="viewport">` 提取的原始视口声明字符串。
    public let viewport: String?
    /// @brief 固定版面页面的显式尺寸；流式章节或未声明时为 `nil`。
    public var fixedPageSize: Size2D?
    /// @brief 指示该章节是否采用固定版面标记（如固定版式 XHTML 或 SVG 页面）。
    public let fixedMarkup: Bool
    /// @brief 指示当前章节是否为固定版面页（固定版面标记或纯图像页）。
    public var isFixedPage: Bool { fixedMarkup || imagePage != nil }

    /**
     * @brief 当章节仅包含单张非链接独立插图且无正文与公式时，返回该插图元素。
     *
     * 用于流式阅读中识别全页封面或独立插图页；固定版面页或含文本/公式/多图/链接包裹图像时返回 `nil`。
     */
    public var standaloneIllustration: Element? {
        guard !isFixedPage, text.length == 0, formulas.isEmpty else { return nil }
        let illustrations = elements.filter { $0.image != nil }
        guard illustrations.count == 1, let image = illustrations.first, image.name == "img",
              !linkIndices.contains(where: { image.path.starts(with: elements[$0].path) }) else { return nil }
        return image
    }
    /// @brief 章节对应的 OPF 包文档 CFI 路径步骤前缀。
    private let packageSteps: [EPUBCFI.Step]
    /// @brief 文档树路径到 `elements` 数组索引的快速查找表。
    private let elementsByPath: [[Int]: Int]
    /// @brief 未进入渲染元素树但仍需参与 CSS 结构伪类与组合器匹配的省略元素表。
    private let omittedSelectorElements: [[Int]: Element]
    /// @brief 片段标识符（`id`/`xml:id`/`a[name]`）到 `elements` 索引的映射表。
    private let fragments: [String: Int]
    /// @brief 所有包含有效超链接的元素在 `elements` 中的索引列表（保持文档顺序）。
    private let linkIndices: [Int]
    /// @brief 因 `display: none` 或 `visibility: hidden` 被隐藏的 SVG 文本范围列表。
    private let hiddenSVGText: [Range<Int>]
    /// @brief 用于全文检索的可见正文段落范围列表（已剔除 SVG 描述与隐藏文本）。
    private let searchableBody: [Range<Int>]
    /// @brief 可选的 KF8/Kindle 片段源，用于基于源字节偏移解析锚点与定位。
    private let kindle: (any FragmentSource)?
    /// @brief 可选的 KF8 文本字节映射源，用于逻辑字符位置与重建字节间的转换。
    private let kindleText: (any ByteSource)?
    /// @brief 可选的 EPUB CFI 文本断言源码加载器。
    private let cfiSource: EPUBCFI.SourceText.Loader?

    /// @brief 章节关联的样式支持能力提供者类型。
    public let support: any ChapterStyleSupport.Type

    /**
     * @brief 由 `EBookChapterBuilder` 调用的内部构造器，构建章节并建立路径、片段、链接与注音索引。
     *
     * @param support 样式支持能力类型。
     * @param spineIndex 章节书脊索引。
     * @param packageSteps 包文档 CFI 路径前缀。
     * @param reference 章节源文档引用。
     * @param text 章节主体文本。
     * @param svgDefinitionText SVG 定义区文本。
     * @param elements 已解析元素数组。
     * @param omittedSelectorElements 供 CSS 选择器匹配使用的被省略元素映射。
     * @param formulas 数学公式列表。
     * @param stylesheets 样式表列表。
     * @param imagePage 纯图像页的主图引用。
     * @param viewport 视口声明字符串。
     * @param fixedMarkup 是否为固定版面标记。
     * @param fixedPageSize 固定版面尺寸。
     * @param hiddenSVGTextPaths 被隐藏的 SVG 文本元素路径集合。
     * @param kindle 可选 KF8 片段源。
     * @param kindleText 可选 KF8 字节映射源。
     * @param cfiSource 可选 EPUB CFI 文本断言加载器。
     */
    fileprivate init(support: any ChapterStyleSupport.Type, spineIndex: Int, packageSteps: [EPUBCFI.Step], reference: EBookReference,
                     text: EBookText, svgDefinitionText: EBookText, elements: [Element],
                     omittedSelectorElements: [[Int]: Element], formulas: [EBookFormula],
                     stylesheets: [Stylesheet], imagePage: EBookReference?, viewport: String?, fixedMarkup: Bool,
                     fixedPageSize: Size2D?, hiddenSVGTextPaths: Set<[Int]>,
                     kindle: (any FragmentSource)?, kindleText: (any ByteSource)?,
                     cfiSource: EPUBCFI.SourceText.Loader?) {
        self.support = support
        self.spineIndex = spineIndex
        self.packageSteps = packageSteps
        self.reference = reference
        self.text = text
        self.svgDefinitionText = svgDefinitionText
        self.formulas = formulas
        self.elements = elements
        self.omittedSelectorElements = omittedSelectorElements
        self.stylesheets = stylesheets
        self.imagePage = imagePage
        self.viewport = viewport
        self.fixedPageSize = fixedPageSize
        self.fixedMarkup = fixedMarkup
        self.kindle = kindle
        self.kindleText = kindleText
        self.cfiSource = cfiSource
        let hidden = Self.svgTextRanges(in: text, paths: hiddenSVGTextPaths)
        hiddenSVGText = hidden
        searchableBody = fixedMarkup ? Self.searchBodyRanges(in: text, elements: elements, hiddenSVGText: hidden) : text.paragraphs
        let elementsByPath = Dictionary(uniqueKeysWithValues: elements.enumerated().map { ($1.path, $0) })
        self.elementsByPath = elementsByPath
        var fragments: [String: Int] = [:]
        var linkIndices: [Int] = []
        let body = text.string as NSString
        var rubyPairings: [[Int]: RubyPairing] = [:]
        var readings: [RubyReading] = []
        for (index, element) in elements.enumerated() {
            if element.link != nil { linkIndices.append(index) }
            if let fragment = element.id ?? (element.name == "a" ? element.attributes["name"] : nil),
               fragments[fragment] == nil {
                fragments[fragment] = index
            }
            guard element.name == "rb" || element.name == "rt" else { continue }
            let parent = Array(element.path.dropLast())
            var path = element.path
            while !path.isEmpty {
                path.removeLast()
                if let index = elementsByPath[path], elements[index].name == "ruby" {
                    let ruby = elements[index]
                    var pairing = rubyPairings[path] ?? RubyPairing(start: ruby.range.lowerBound)
                    if element.name == "rb" {
                        if parent == path || (parent.dropLast().elementsEqual(path)
                            && elementsByPath[parent].map({ elements[$0].name }) == "rbc") {
                            pairing.explicitBases.append(element.range.clamped(to: ruby.range))
                        }
                    } else {
                        let span = max(1, element.attributes["rbspan"].flatMap(Int.init) ?? 1)
                        if let base = pairing.nextBase(endingAt: min(element.range.lowerBound, ruby.range.upperBound),
                                                       parent: parent, span: span, in: body),
                           !base.isEmpty, let reading = element.auxiliaryText, !reading.string.isEmpty,
                           !formulas.contains(where: { base.overlaps($0.range) }) {
                            readings.append(RubyReading(path: element.path, base: base, text: reading))
                        }
                    }
                    rubyPairings[path] = pairing
                    break
                }
            }
        }
        self.fragments = fragments
        self.linkIndices = linkIndices
        rubyReadings = readings
    }

    /**
     * @brief 计算固定版面章节中可用于全文搜索的正文范围列表。
     *
     * 剔除 SVG `<title>`/`<desc>`/`<metadata>` 描述文本及不可见的 SVG 文本范围。
     *
     * @param text 章节主体文本。
     * @param elements 章节元素列表。
     * @param hiddenSVGText 已隐藏的 SVG 文本范围列表。
     * @return 剔除不可见与描述内容后的可搜索正文 UTF-16 范围数组。
     */
    private static func searchBodyRanges(in text: EBookText, elements: [Element],
                                         hiddenSVGText: [Range<Int>]) -> [Range<Int>] {
        let descriptions = elements.compactMap { element -> Range<Int>? in
            guard element.namespace == EBookMarkup.svgNamespace, svgDescriptionElements.contains(element.name),
                  !element.range.isEmpty else { return nil }
            return element.range
        }
        return paragraphs(in: text, omitting: descriptions + hiddenSVGText)
    }

    /**
     * @brief 返回供朗读（TTS）使用的正文段落 UTF-16 范围列表。
     *
     * 自动跳过已隐藏的 SVG 文本范围，但保留辅助功能与定位所需的逻辑文本偏移。
     *
     * @return 可朗读段落的 UTF-16 范围数组。
     */
    public func narrationParagraphs() -> [Range<Int>] {
        Self.paragraphs(in: text, omitting: hiddenSVGText)
    }

    /**
     * @brief 将文本段落列表按需要剔除的范围进行切分，返回剩余的可见段落片段。
     *
     * @param text 章节主体文本。
     * @param rangesToOmit 需要从段落中排除的 UTF-16 范围集合。
     * @return 排除指定范围后按顺序排列的 UTF-16 范围数组。
     */
    private static func paragraphs(in text: EBookText, omitting rangesToOmit: [Range<Int>]) -> [Range<Int>] {
        guard !rangesToOmit.isEmpty else { return text.paragraphs }
        let excluded = rangesToOmit.sorted { $0.lowerBound < $1.lowerBound }

        // Keep the logical text and CFI offsets intact for accessibility and saved locations.
        // Split passages at unpainted text so a hit always maps back to a single range.
        var ranges: [Range<Int>] = []
        var next = 0
        for paragraph in text.paragraphs {
            var start = paragraph.lowerBound
            while next < excluded.count, excluded[next].lowerBound < paragraph.upperBound {
                let missing = excluded[next]
                if start < missing.lowerBound { ranges.append(start..<missing.lowerBound) }
                start = max(start, missing.upperBound)
                if start >= paragraph.upperBound { break }
                next += 1
            }
            if start < paragraph.upperBound { ranges.append(start..<paragraph.upperBound) }
        }
        return ranges
    }

    /**
     * @brief 提取属于指定 SVG 元素路径集合的纯文本分段 UTF-16 范围。
     *
     * @param text 章节主体文本。
     * @param paths 目标 SVG 元素的路径集合。
     * @return 对应文本片段的 UTF-16 范围列表。
     */
    private static func svgTextRanges(in text: EBookText, paths: Set<[Int]>) -> [Range<Int>] {
        guard !paths.isEmpty else { return [] }
        return text.plainTextRuns().compactMap { run in
            paths.contains(Array(run.path.dropLast())) ? run.range : nil
        }
    }

    /**
     * @brief 根据给定 CSS 样式计算章节中不可见的 SVG 文本范围。
     *
     * @param css 已编译的章节 CSS 样式解析器。
     * @return 因 `display: none` 或 `visibility: hidden`/`collapse` 而不应显示的 SVG 文本范围数组。
     * @throws CancellationError 当任务被取消时抛出。
     */
    public func hiddenSVGTextRanges(using css: EBookCSS) throws -> [Range<Int>] {
        guard elements.contains(where: {
            $0.namespace == EBookMarkup.svgNamespace && EBookMarkup.svgTextRoots.contains($0.name)
                && (!$0.range.isEmpty || $0.svgDefinitionRange != nil)
        }) else { return [] }
        return try Self.svgTextRanges(in: text, paths: fixedTextVisibility(using: css).hiddenSVG)
    }

    /**
     * @brief 遍历章节元素并依据 CSS 的 `display` 与 `visibility` 声明计算固定版面文本可见性分类。
     *
     * @param css 已编译的章节 CSS 样式解析器。
     * @return 元组 `(hiddenSVG, omittedSVG, omittedXHTML)`，分别表示视觉隐藏的 SVG 文本路径、
     *         因 `display: none` 被省略的 SVG 文本子元素路径以及被省略的 XHTML 元素路径。
     * @throws CancellationError 当任务被取消时抛出。
     */
    fileprivate func fixedTextVisibility(using css: EBookCSS) throws
        -> (hiddenSVG: Set<[Int]>, omittedSVG: Set<[Int]>, omittedXHTML: Set<[Int]>) {
        guard css.hasDisplayOrVisibilityStyles else { return ([], [], []) }
        var displayNone: Set<[Int]> = []
        var visibilityHidden: Set<[Int]> = []
        var hiddenText: Set<[Int]> = []
        var textElements: Set<[Int]> = []
        var omittedText: Set<[Int]> = []
        var omittedXHTML: Set<[Int]> = []
        for element in elements {
            try Task.checkCancellation()
            let parent = Array(element.path.dropLast())
            let svg = element.namespace == EBookMarkup.svgNamespace
            let style = svg ? css.svgDeclarations(for: element) : css.declarations(for: element)
            let display = style["display"] ?? (svg ? element.attributes["display"] : nil)
            let excluded = displayNone.contains(parent) || display?.lowercased() == "none"
            if excluded { displayNone.insert(element.path) }
            guard svg else {
                if excluded { omittedXHTML.insert(element.path) }
                continue
            }
            if textElements.contains(parent) {
                textElements.insert(element.path)
                if omittedText.contains(parent) || display?.lowercased() == "none" { omittedText.insert(element.path) }
            } else if EBookMarkup.svgTextRoots.contains(element.name) {
                textElements.insert(element.path)
            }
            let visibility = style["visibility"] ?? element.attributes["visibility"]
            let visible = Self.svgVisibility(visibility, inheriting: !visibilityHidden.contains(parent))
            if !visible { visibilityHidden.insert(element.path) }
            if (excluded || !visible), !element.range.isEmpty { hiddenText.insert(element.path) }
        }
        return (hiddenText, omittedText, omittedXHTML)
    }

    /**
     * @brief 返回供全文检索索引器使用的文本片段列表。
     *
     * 列表前半部分为可搜索正文段落，后半部分依次为所有注音（Ruby）读音文本。
     *
     * @return 按片段索引排列的字符串数组。
     */
    public func searchPassages() -> [String] {
        let body = text.string as NSString
        return searchableBody.map { body.substring(with: NSRange($0)) } + rubyReadings.map(\.text.string)
    }

    /**
     * @brief 将搜索片段内的命中位置校验并映射回章节正文范围或注音命中目标。
     *
     * @param passage 命中所在的片段索引（与 `searchPassages()` 返回顺序一致）。
     * @param hitRange 命中子串在对应片段中的 UTF-16 `NSRange`。
     * @param match 期望匹配的原始子串，用于二次校验防止索引过期错位。
     * @return 校验通过时返回对应的 `SearchTarget`；越界或内容不匹配时返回 `nil`。
     */
    public func searchTarget(passage: Int, range hitRange: NSRange, match: String) -> SearchTarget? {
        guard passage >= 0, hitRange.location >= 0, hitRange.length > 0 else { return nil }
        func verifiedRange(in content: String, passage: Range<Int>) -> Range<Int>? {
            guard hitRange.location <= passage.count, hitRange.length <= passage.count - hitRange.location else { return nil }
            let start = passage.lowerBound + hitRange.location
            let range = start..<start + hitRange.length
            return (content as NSString).substring(with: NSRange(range)) == match ? range : nil
        }
        if searchableBody.indices.contains(passage) {
            return verifiedRange(in: text.string, passage: searchableBody[passage]).map { .body(expandingFormulas(in: $0)) }
        }
        let index = passage - searchableBody.count
        guard rubyReadings.indices.contains(index) else { return nil }
        let reading = rubyReadings[index]
        guard let range = verifiedRange(in: reading.text.string, passage: 0..<reading.text.length) else { return nil }
        return .ruby(.init(path: reading.path, base: reading.base, range: range))
    }

    /**
     * @brief 按文档树路径查找已解析的渲染元素。
     *
     * @param path 元素的 CFI 偶数步骤路径。
     * @return 对应的 `Element`；若路径不存在或已被省略则返回 `nil`。
     */
    public func element(at path: [Int]) -> Element? {
        elementsByPath[path].map { elements[$0] }
    }

    /**
     * @brief 按文档树路径查找参与 CSS 选择器匹配的元素（含已省略的作者兄弟元素）。
     *
     * @param path 元素的 CFI 偶数步骤路径。
     * @return 匹配到的可见或被省略的 `Element`；路径不存在时返回 `nil`。
     */
    public func selectorElement(at path: [Int]) -> Element? {
        element(at: path) ?? omittedSelectorElements[path]
    }

    /**
     * @brief 按 HTML/XML 片段标识符（`id`、`xml:id` 或 `a[name]`）查找首个匹配元素。
     *
     * @param fragment 目标片段标识符字符串。
     * @return 对应的 `Element`；未找到时返回 `nil`。
     */
    public func element(withFragment fragment: String) -> Element? {
        fragments[fragment].map { elements[$0] }
    }

    /**
     * @brief 查询章节正文指定偏移与亲和方向处的超链接目标。
     *
     * @param offset 章节正文的 UTF-16 字符偏移。
     * @param affinity 位置亲和方向（`.before` 检查前一个字符，`.after` 检查当前字符）。
     * @return 命中最内层包裹超链接的 `Link`；无链接覆盖时返回 `nil`。
     */
    public func link(at offset: Int, affinity: TextAffinity) -> Link? {
        let character = affinity == .before ? offset - 1 : offset
        // Preserve document order so the last enclosing link still wins for nested markup.
        guard let index = linkIndices.last(where: { elements[$0].range.contains(character) }) else { return nil }
        return elements[index].link
    }

    /**
     * @brief 返回与指定正文 UTF-16 范围存在重叠的所有超链接元素。
     *
     * @param range 查询的正文 UTF-16 范围。
     * @return 按文档顺序排列的重叠超链接元素数组。
     */
    public func links(overlapping range: Range<Int>) -> [Element] {
        linkIndices.compactMap { elements[$0].range.overlaps(range) ? elements[$0] : nil }
    }

    /**
     * @brief 将给定正文范围向外扩展以完整包含任何与之重叠的原子数学公式。
     *
     * 若输入范围为空且落在某公式内部，则折叠到该公式的起始偏移处。
     *
     * @param range 原始正文 UTF-16 范围。
     * @return 不会截断公式边界的规范化 UTF-16 范围。
     */
    public func expandingFormulas(in range: Range<Int>) -> Range<Int> {
        if range.isEmpty {
            let offset = formulas.first { $0.range.contains(range.lowerBound) }?.range.lowerBound ?? range.lowerBound
            return offset..<offset
        }
        return formulas.reduce(range) { current, formula in
            guard range.overlaps(formula.range) else { return current }
            return min(current.lowerBound, formula.range.lowerBound)..<max(current.upperBound, formula.range.upperBound)
        }
    }

    /**
     * @brief 解析出版物内部目标引用在当前章节正文中的起始 UTF-16 偏移。
     *
     * 依次支持普通片段 ID、EPUB CFI 片段选择器以及 Kindle/KF8 字节偏移定位。
     *
     * @param target 目标出版物引用。
     * @return 解析得到的正文起始 UTF-16 偏移；无法定位时返回 `nil`。
     */
    public func offset(for target: EBookReference) -> Int? {
        if let fragment = target.fragment {
            return element(withFragment: fragment)?.range.lowerBound ?? logicalRange(for: fragment)?.lowerBound
        }
        guard let byte = target.sourceByte else { return 0 }
        guard let kindle, let markup = kindle.fragmentMarkup(from: byte) else { return nil }
        let raw = markup as NSString
        for match in Self.kindleMarker.matches(in: markup, range: NSRange(location: 0, length: raw.length)) {
            let attribute = raw.substring(with: match.range(at: 1)).lowercased()
            let quoted = match.range(at: 2)
            let value = raw.substring(with: quoted.location == NSNotFound ? match.range(at: 3) : quoted)
            if let element = elements.first(where: { element in
                attribute == "id" ? element.id == value : element.attributes[attribute] == value
            }) {
                return element.range.lowerBound
            }
        }
        return kindle.firstFragmentByte == byte ? 0 : nil
    }

    /**
     * @brief 解析目标引用对应的导航锚点元素（支持普通片段 ID 与指向元素的点状 EPUB CFI）。
     *
     * @param target 目标出版物引用。
     * @return 匹配到的文档元素；若无片段或无法唯一解析到元素则返回 `nil`。
     */
    public func navigationElement(for target: EBookReference) -> Element? {
        guard let fragment = target.fragment else { return nil }
        if let element = element(withFragment: fragment) { return element }
        guard let cfi = EPUBCFI(fragment), cfi.end == nil, cfi.start.offset == nil,
              cfi.matchesPackage(packageSteps), logicalOffset(of: cfi.start, affinity: .after) != nil else { return nil }
        return element(at: cfi.start.steps.map(\.index))
    }

    /// @brief 用于在 Kindle 片段源码中匹配 `id`/`name`/`aid` 锚点属性的正则表达式。
    private static let kindleMarker = try! NSRegularExpression(
        pattern: #"\s(id|name|aid)\s*=\s*(?:"([^"]*)"|'([^']*)')"#, options: .caseInsensitive)

    /**
     * @brief 将章节正文的 UTF-16 范围转换为可持久化的 KF8 源码定位范围。
     *
     * @param range 章节正文中的 UTF-16 范围。
     * @param spineID 当前章节所属的 KF8 书脊标识。
     * @return 对应的 `KF8SourceRange`；若非 KF8 章节或起止点无法无损往返映射则返回 `nil`。
     */
    public func sourceRange(for range: Range<Int>, spineID: String) -> KF8SourceRange? {
        guard let start = kf8SourcePoint(at: range.lowerBound, affinity: .after, spineID: spineID) else { return nil }
        let end = range.isEmpty ? nil : kf8SourcePoint(at: range.upperBound, affinity: .before, spineID: spineID)
        guard range.isEmpty || end != nil else { return nil }
        return KF8SourceRange(start: start, end: end)
    }

    /**
     * @brief 将已保存的 KF8 源码定位范围还原为章节正文的 UTF-16 范围。
     *
     * @param source KF8 源码定位范围（要求版本为 `1`）。
     * @param spineID 期望匹配的 KF8 书脊标识。
     * @return 对应的章节正文 UTF-16 范围；校验失败或反向映射无效时返回 `nil`。
     */
    public func logicalRange(for source: KF8SourceRange, spineID: String?) -> Range<Int>? {
        guard source.version == 1, let start = logicalPoint(for: source.start, affinity: .after, spineID: spineID) else { return nil }
        guard let end = source.end else { return start..<start }
        guard let finish = logicalPoint(for: end, affinity: .before, spineID: spineID), start < finish else { return nil }
        return start..<finish
    }

    /**
     * @brief 将章节正文的单个逻辑偏移转换为 KF8 源码点，并校验往返一致性。
     *
     * @param offset 章节正文的 UTF-16 字符偏移（须位于 Unicode 标量边界）。
     * @param affinity 字符边界的亲和方向。
     * @param spineID 当前章节的 KF8 书脊标识。
     * @return 通过往返验证的 `KF8SourcePoint`；无法转换时返回 `nil`。
     */
    public func kf8SourcePoint(at offset: Int, affinity: TextAffinity, spineID: String) -> KF8SourcePoint? {
        guard let kindle, kindle.spineID == spineID, let kindleText,
              text.isScalarBoundary(offset), let point = text.sourcePoint(at: offset, affinity: affinity),
              let byte = kindleText.byte(at: point, affinity: affinity),
              let source = kindle.source(at: byte, affinity: affinity),
              logicalPoint(for: source, affinity: affinity, spineID: spineID) == offset else { return nil }
        return source
    }

    /**
     * @brief 将 KF8 源码点还原为章节正文中的逻辑 UTF-16 偏移，并校验字节映射一致性。
     *
     * @param source 待解析的 KF8 源码点。
     * @param affinity 字符边界的亲和方向。
     * @param spineID 期望匹配的 KF8 书脊标识。
     * @return 对应的逻辑 UTF-16 偏移；书脊不匹配或映射校验失败时返回 `nil`。
     */
    public func logicalPoint(for source: KF8SourcePoint, affinity: TextAffinity, spineID: String?) -> Int? {
        guard let kindle, kindle.spineID == spineID, let kindleText,
              let byte = kindle.reconstructedByte(at: source, affinity: affinity),
              let point = kindleText.point(at: byte, affinity: affinity),
              let offset = text.logicalOffset(of: point, affinity: affinity), text.isScalarBoundary(offset),
              let boundary = text.sourcePoint(at: offset, affinity: affinity),
              kindleText.byte(at: boundary, affinity: affinity) == byte else { return nil }
        return offset
    }

    /**
     * @brief 为章节正文中的 UTF-16 范围生成 EPUB CFI 选择器字符串。
     *
     * 生成前会自动扩展范围以完整包裹任何重叠的数学公式。
     *
     * @param range 章节正文 UTF-16 范围（可为空范围以生成点状 CFI）。
     * @return 生成的 EPUB CFI 字符串；起止偏移不在标量边界或无法映射到源码点时返回 `nil`。
     */
    public func selector(for range: Range<Int>) -> String? {
        let range = expandingFormulas(in: range)
        guard text.isScalarBoundary(range.lowerBound), text.isScalarBoundary(range.upperBound),
              let lower = text.sourcePoint(at: range.lowerBound, affinity: .after) else { return nil }
        let start = endpoint(lower)
        if range.isEmpty { return EPUBCFI(package: packageSteps, start: start).selector }
        guard let upper = text.sourcePoint(at: range.upperBound, affinity: .before), lower != upper else { return nil }
        return EPUBCFI(package: packageSteps, start: start, end: endpoint(upper)).selector
    }

    /**
     * @brief 为章节正文的单个位置生成点状 EPUB CFI 选择器，并校验其可精确往返解析。
     *
     * @param offset 章节正文的 UTF-16 字符偏移。
     * @param affinity 字符边界亲和方向。
     * @return 通过往返验证的点状 EPUB CFI 字符串；失败时返回 `nil`。
     */
    public func pointSelector(at offset: Int, affinity: TextAffinity) -> String? {
        guard text.isScalarBoundary(offset), let point = text.sourcePoint(at: offset, affinity: affinity) else { return nil }
        let cfi = EPUBCFI(package: packageSteps, start: endpoint(point)).selector
        return logicalPoint(for: cfi, affinity: affinity) == offset ? cfi : nil
    }

    /**
     * @brief 将点状 EPUB CFI 选择器解析为当前章节正文中的逻辑 UTF-16 偏移。
     *
     * @param selector EPUB CFI 选择器字符串（不可包含结束端点）。
     * @param affinity 解析端点时的默认亲和方向。
     * @return 对应的正文 UTF-16 偏移；选择器非法、不属于本章节或无法定位时返回 `nil`。
     */
    public func logicalPoint(for selector: String, affinity: TextAffinity) -> Int? {
        guard let cfi = EPUBCFI(selector), cfi.end == nil, cfi.matchesPackage(packageSteps) else { return nil }
        return logicalOffset(of: cfi.start, affinity: affinity, source: assertionSource(for: cfi))
    }

    /**
     * @brief 将点状或范围 EPUB CFI 选择器解析为当前章节正文中的逻辑 UTF-16 范围。
     *
     * @param selector EPUB CFI 选择器字符串。
     * @return 解析得到的正文 UTF-16 范围（点状 CFI 返回空范围）；解析失败或起止倒置时返回 `nil`。
     */
    public func logicalRange(for selector: String) -> Range<Int>? {
        guard let cfi = EPUBCFI(selector), cfi.matchesPackage(packageSteps) else { return nil }
        let source = assertionSource(for: cfi)
        guard let start = logicalOffset(of: cfi.start, affinity: .after, source: source) else { return nil }
        guard let end = cfi.end else { return start..<start }
        guard let finish = logicalOffset(of: end, affinity: .before, source: source), start < finish else { return nil }
        return start..<finish
    }

    /**
     * @brief 当 EPUB CFI 包含文本位置断言时按需加载用于验证断言的源文本。
     *
     * @param cfi 已解析的 EPUB CFI 对象。
     * @return 包含断言且加载成功时返回 `EPUBCFI.SourceText`；否则返回 `nil`。
     */
    private func assertionSource(for cfi: EPUBCFI) -> EPUBCFI.SourceText? {
        guard cfi.start.textAssertion != nil || cfi.end?.textAssertion != nil else { return nil }
        return try? cfiSource?.source()
    }

    /**
     * @brief 将内部源码点转换为附带沿途元素 ID 断言的 EPUB CFI 端点。
     *
     * @param point 章节源码点。
     * @return 对应的 `EPUBCFI.Endpoint`。
     */
    private func endpoint(_ point: EBookPoint) -> EPUBCFI.Endpoint {
        var path: [Int] = []
        let steps = point.path.map { index in
            path.append(index)
            return EPUBCFI.Step(index: index, id: element(at: path)?.id)
        }
        return EPUBCFI.Endpoint(steps: steps, offset: point.offset)
    }

    /**
     * @brief 将单个 EPUB CFI 端点解析为章节正文的逻辑 UTF-16 偏移。
     *
     * @param endpoint 待解析的 CFI 端点。
     * @param affinity 端点未显式声明亲和方向时使用的回退方向。
     * @param source 可选的 CFI 文本断言源文本。
     * @return 校验通过且位于 Unicode 标量边界的正文偏移；失败时返回 `nil`。
     */
    private func logicalOffset(of endpoint: EPUBCFI.Endpoint, affinity: TextAffinity,
                               source: EPUBCFI.SourceText? = nil) -> Int? {
        var path: [Int] = []
        var matchesPath = true
        for step in endpoint.steps {
            path.append(step.index)
            if let id = step.id, element(at: path)?.id != id {
                matchesPath = false
                break
            }
        }
        let affinity = endpoint.affinity ?? affinity
        func translated(_ point: EBookPoint) -> Int? {
            guard let offset = text.logicalOffset(of: point, affinity: affinity), text.isScalarBoundary(offset) else { return nil }
            return offset
        }
        let point = EBookPoint(path: path, offset: endpoint.offset ?? 0)
        if let assertion = endpoint.textAssertion {
            return source?.resolve(assertion, at: matchesPath ? point : nil, affinity: affinity, logicalOffset: translated)
        }
        guard matchesPath else { return nil }
        if path.last?.isMultiple(of: 2) == true, endpoint.offset == nil {
            return element(at: path)?.range.lowerBound
        }
        return translated(point)
    }
}

/**
 * @brief 已解析章节的小容量线程安全 LRU 缓存。
 *
 * 分页计算和插图预读会在交互式加载器之外读取章节。每本已打开出版物维护一个小型工作集，
 * 且不在 I/O 或解析过程中持有锁。
 */
public final class EBookParsedChapters: Sendable {
    /**
     * @brief 创建一个空的已解析章节缓存。
     */
    public init() {}

    /// @brief 受自旋锁保护的按最近使用顺序排列的章节列表（末尾为最新）。
    private let entries = OSAllocatedUnfairLock(initialState: [EBookChapter]())

    /**
     * @brief 按书脊索引查询已缓存的章节，命中时将其更新为最近使用。
     *
     * @param index 目标章节的书脊零基索引。
     * @return 缓存命中的 `EBookChapter`；未命中时返回 `nil`。
     */
    public func chapter(at index: Int) -> EBookChapter? {
        entries.withLock { chapters in
            guard let position = chapters.firstIndex(where: { $0.spineIndex == index }) else { return nil }
            let chapter = chapters.remove(at: position)
            chapters.append(chapter)
            return chapter
        }
    }

    /**
     * @brief 将解析完成的章节插入缓存（容量上限为 4 章）。
     *
     * 为避免内存膨胀，源字节超过 512 KiB 或元素数量超过 4096 的大型章节不会被缓存。
     *
     * @param chapter 待缓存的章节对象。
     * @param sourceBytes 章节源文档的字节大小。
     */
    public func insert(_ chapter: EBookChapter, sourceBytes: Int) {
        // Skip very large documents and markup with unusually dense element trees.
        guard sourceBytes <= 512 * 1024, chapter.elements.count <= 4096 else { return }
        entries.withLock { chapters in
            guard !chapters.contains(where: { $0.spineIndex == chapter.spineIndex }) else { return }
            if chapters.count == 4 { chapters.removeFirst() }
            chapters.append(chapter)
        }
    }
}

/**
 * @brief 从标记语法树（XHTML / SVG / MathML）遍历构建 `EBookChapter` 的章节构建器。
 *
 * 负责提取正文、SVG 定义文本、样式表、视口声明、数学公式、超链接、图像引用，
 * 并在固定版面场景下依据 CSS 空白处理与可见性规则执行二次重扫以对齐文本范围。
 */
public struct EBookChapterBuilder {
    /// @brief 按系统首选语言规范化后的默认 SVG `systemLanguage` 匹配列表。
    public static let preferredSVGLanguages = Locale.preferredLanguages.map(normalizedLanguage)

    /**
     * @brief 用于统计同类型兄弟元素（`*-of-type` 伪类）的标签名与命名空间复合键。
     */
    private struct ElementType: Hashable {
        /// @brief 元素标签名。
        let name: String
        /// @brief 元素命名空间 URI。
        let namespace: String?

        /**
         * @brief 从标记节点提取元素类型键。
         *
         * @param node 标记树节点。
         */
        init(_ node: EBookMarkup.Node) {
            name = node.name
            namespace = node.namespace
        }
    }

    /**
     * @brief 遍历标记树时沿父子链向下传递的继承上下文。
     */
    private struct Context {
        /// @brief 当前生效的语言标签。
        var language: String?
        /// @brief 当前生效的文本方向（`dir`）。
        var direction: String?
        /// @brief 当前是否处于保留空白模式（如 `<pre>` 或 `white-space: pre*`）。
        var preservingWhitespace = false
        /// @brief 当前节点是否处于 SVG 命名空间子树内。
        var inSVG = false
        /// @brief 当前节点是否位于 SVG 文本根元素内。
        var inSVGText = false
        /// @brief 当前节点是否位于 SVG `<textPath>` 内。
        var inSVGTextPath = false
        /// @brief 当前节点是否位于 SVG 定义区（`<defs>`、`<symbol>`、渐变、遮罩等）内。
        var inSVGDefinitions = false
        /// @brief 当前节点是否处于 SVG 1.2 `<flowRoot>` 流动文本容器内。
        var inSVGFlow = false
        /// @brief 当前节点是否处于 `<flowRegion>` 区域定义内（不产出正文文本）。
        var inSVGFlowRegion = false
        /// @brief 当前章节是否按固定版面规则解析。
        var fixedMarkup = false
    }

    /// @brief 正在构建的章节源文档引用。
    public let reference: EBookReference
    /// @brief 将相对链接解析为出版物引用的闭包。
    private let resolveReference: (String) -> EBookReference?
    /// @brief 是否启用 Mobipocket 专属属性（如 `filepos` 与 `recindex`）。
    private let usesMobipocketAttributes: Bool
    /// @brief 用于评估 SVG `systemLanguage` 条件的首选语言标签列表。
    private let svgLanguages: [String]
    /// @brief 章节主体文本构建器。
    private var text = EBookTextBuilder()
    /// @brief SVG 定义区文本构建器。
    private var svgDefinitionText = EBookTextBuilder()
    /// @brief 已收集的章节元素列表。
    private var elements: [EBookChapter.Element] = []
    /// @brief 已解析的数学公式列表。
    private var formulas: [EBookFormula] = []
    /// @brief 从文档头、内联样式及 XML 序言收集的样式表列表。
    private var stylesheets: [EBookChapter.Stylesheet] = []
    /// @brief 被省略但仍需保留给 CSS 选择器匹配的兄弟元素映射表。
    private var omittedSelectorElements: [[Int]: EBookChapter.Element] = [:]
    /// @brief 从 `<meta name="viewport">` 提取的视口字符串。
    private var viewport: String?
    /// @brief 标记是否已读取到首个视口 `<meta>` 声明。
    private var hasViewport = false
    /// @brief 固定版面二次构建时按元素路径缓存的 CSS 空白处理模式。
    private var whitespaceModes: [[Int]: EBookTextBuilder.Whitespace] = [:]
    /// @brief 指示 XHTML 文本是否需要按 CSS `white-space` 规则构建。
    private var usesXHTMLWhitespace = false
    /// @brief 固定版面中被隐藏的 SVG 文本路径集合。
    private var hiddenSVGTextPaths: Set<[Int]> = []
    /// @brief 固定版面中因 `display: none` 省略的 SVG 文本路径集合。
    private var omittedSVGTextPaths: Set<[Int]> = []
    /// @brief 固定版面中因 `display: none` 省略的 XHTML 元素路径集合。
    private var omittedXHTMLTextPaths: Set<[Int]> = []
    /// @brief 用于探测固定版面 `<object>` 资源是否为图像的回调函数。
    private var objectImages: ((EBookReference) -> Bool)?
    /// @brief 样式支持能力类型。
    private let support: any ChapterStyleSupport.Type

    /**
     * @brief 初始化章节构建器。
     *
     * @param support 样式支持能力类型。
     * @param reference 当前章节对应的出版物文档引用。
     * @param usesMobipocketAttributes 是否解析 Mobipocket 传统 `filepos`/`recindex` 属性，默认为 `false`。
     * @param preferredSVGLanguages 匹配 SVG `systemLanguage` 使用的语言列表，默认使用系统首选语言。
     * @param resolveReference 可选的自定义相对链接解析器；为 `nil` 时基于 `reference.path` 解析。
     */
    public init(support: any ChapterStyleSupport.Type, reference: EBookReference, usesMobipocketAttributes: Bool = false,
         preferredSVGLanguages: [String] = EBookChapterBuilder.preferredSVGLanguages,
         resolveReference: ((String) -> EBookReference?)? = nil) {
        self.reference = reference
        self.support = support
        self.usesMobipocketAttributes = usesMobipocketAttributes
        self.svgLanguages = preferredSVGLanguages.map(Self.normalizedLanguage)
        self.resolveReference = resolveReference ?? { EBookReference(href: $0, from: reference.path) }
    }

    /**
     * @brief 读取并遍历章节标记树，填充构建器的文本、元素、公式与样式表状态。
     *
     * 当 `fixedMarkup` 为 `true` 且存在影响空白折叠或可见性的样式时，会先预览编译 CSS，
     * 再按解析后的 `white-space` 与 `display` 状态重新遍历标记树以保证源码范围精确。
     *
     * @param root 章节标记树根节点。
     * @param publicationLanguage 出版物级默认语言标签。
     * @param fixedMarkup 是否按固定版面规则解析，默认为 `false`。
     * @param stylesheetPublication 可选的出版物资源提供者，用于加载外部样式表及探测 `<object>` 图像。
     * @param fixedPageSize 可选的固定版面尺寸。
     * @param sharedStyles 需一并参与样式评估的出版物级共享样式表列表。
     * @throws CancellationError 或标记/公式解析过程中抛出的错误。
     */
    public mutating func read(_ root: EBookMarkup.Node, publicationLanguage: String?, fixedMarkup: Bool = false,
                       stylesheetPublication: (any ChapterResources)? = nil,
                       fixedPageSize: Size2D? = nil,
                       sharedStyles: [EBookChapter.Stylesheet] = []) throws {
        let prologStylesheets: [EBookChapter.Stylesheet] = root.name == "svg"
            ? root.prologStylesheets.compactMap { link in
                guard let target = resolveReference(link.href), target.fragment == nil else { return nil }
                return .resource(target, media: link.media)
            } : []
        stylesheets.append(contentsOf: prologStylesheets)
        text.tracksInlineWhitespace = fixedMarkup
        svgDefinitionText.tracksInlineWhitespace = fixedMarkup
        let context = Context(language: publicationLanguage, fixedMarkup: fixedMarkup)
        let objectImages = fixedMarkup ? stylesheetPublication.flatMap(support.objectImageProbe) : nil
        self.objectImages = objectImages
        try visit(root, path: [], inherited: context)
        let hasSVGText = fixedMarkup && elements.contains {
            $0.namespace == EBookMarkup.svgNamespace && EBookMarkup.svgTextRoots.contains($0.name)
        }
        let hasXHTML = elements.contains { $0.namespace != EBookMarkup.svgNamespace }
        guard hasSVGText || hasXHTML else { return }
        guard !stylesheets.isEmpty || !sharedStyles.isEmpty || elements.contains(where: { element in
            let inline = element.attributes["style"]
            if inline?.localizedCaseInsensitiveContains("white-space") == true
                || (hasXHTML && inline?.localizedCaseInsensitiveContains("display") == true) { return true }
            guard hasSVGText else { return false }
            // The containing XHTML may suppress an entire embedded SVG.
            return element.attributes["xml:space"] != nil || element.attributes["{http://www.w3.org/XML/1998/namespace}space"] != nil
                || element.attributes["white-space"] != nil || ["display", "visibility"].contains { property in
                    element.attributes[property] != nil || inline?.localizedCaseInsensitiveContains(property) == true
                }
        }) else { return }
        // Stylesheet selectors depend on the complete tree, including sheets following the text.
        // Rebuild source spans when author rules affect whitespace or suppress source content.
        var preview = self
        let chapter = preview.finish(spineIndex: 0, packageSteps: [], imagePage: nil, fixedMarkup: fixedMarkup,
                                     fixedPageSize: fixedPageSize, sharedStyles: sharedStyles)
        let css = if let stylesheetPublication { EBookCSS(chapter: chapter, publication: stylesheetPublication) }
                  else { EBookCSS(embeddedSVG: chapter) }
        let visibility: (hiddenSVG: Set<[Int]>, omittedSVG: Set<[Int]>, omittedXHTML: Set<[Int]>) =
            fixedMarkup ? try chapter.fixedTextVisibility(using: css) : ([], [], [])
        let resolvesXHTML = hasXHTML && css.hasWhitespaceStyles
        guard resolvesXHTML || hasSVGText || !visibility.omittedXHTML.isEmpty else { return }
        var modes: [[Int]: EBookTextBuilder.Whitespace] = [:]
        if resolvesXHTML || hasSVGText {
            for element in elements {
                try Task.checkCancellation()
                let svg = element.namespace == EBookMarkup.svgNamespace
                let declarations = svg ? css.svgDeclarations(for: element) : css.declarations(for: element)
                let xml = svg ? element.attributes["xml:space"] ?? element.attributes["{http://www.w3.org/XML/1998/namespace}space"] : nil
                let inherited = modes[Array(element.path.dropLast())] ?? .normal
                let fallback: EBookTextBuilder.Whitespace? = !svg && element.name == "pre" ? .preformatted : nil
                let mode = EBookTextBuilder.Whitespace.resolve(css: declarations["white-space"], xml: xml,
                                                                   inherited: inherited, fallback: fallback)
                if mode != .normal { modes[element.path] = mode }
            }
        }
        guard resolvesXHTML || !visibility.omittedSVG.isEmpty || !visibility.omittedXHTML.isEmpty || elements.contains(where: {
            $0.namespace == EBookMarkup.svgNamespace
                && (["tspan", "textpath", "a"].contains($0.name) || EBookMarkup.svgTextRoots.contains($0.name)
                    || EBookMarkup.svgFlowBlocks.contains($0.name) || EBookMarkup.svgFlowSpans.contains($0.name))
                && modes[$0.path] != nil
        }) else {
            hiddenSVGTextPaths = visibility.hiddenSVG
            return
        }
        self = .init(support: support, reference: reference, usesMobipocketAttributes: usesMobipocketAttributes,
                     preferredSVGLanguages: svgLanguages, resolveReference: resolveReference)
        stylesheets = prologStylesheets
        text.tracksInlineWhitespace = fixedMarkup || resolvesXHTML
        svgDefinitionText.tracksInlineWhitespace = fixedMarkup
        whitespaceModes = modes
        usesXHTMLWhitespace = resolvesXHTML
        hiddenSVGTextPaths = visibility.hiddenSVG
        omittedSVGTextPaths = visibility.omittedSVG
        omittedXHTMLTextPaths = visibility.omittedXHTML
        self.objectImages = objectImages
        try visit(root, path: [], inherited: context)
    }

    /**
     * @brief 结束构建并生成不可变的 `EBookChapter` 实例。
     *
     * @param spineIndex 章节在书脊中的零基索引。
     * @param packageSteps 章节对应的 OPF 包文档 CFI 路径步骤前缀。
     * @param imagePage 若为纯图像页，则为其主图像引用。
     * @param fixedMarkup 是否为固定版面标记，默认为 `false`。
     * @param fixedPageSize 可选的固定版面页面尺寸。
     * @param kindle 可选的 KF8 片段源。
     * @param kindleText 可选的 KF8 字节映射源。
     * @param sharedStyles 出版物级共享样式表列表，会置于章节样式表之前。
     * @param sharedViewport 当章节自身未声明视口时使用的共享视口字符串。
     * @param cfiSource 可选的 EPUB CFI 文本断言源文本加载器。
     * @return 构建完成的 `EBookChapter` 实例。
     */
    public mutating func finish(spineIndex: Int, packageSteps: [EPUBCFI.Step], imagePage: EBookReference?,
                         fixedMarkup: Bool = false, fixedPageSize: Size2D? = nil, kindle: (any FragmentSource)? = nil,
                         kindleText: (any ByteSource)? = nil, sharedStyles: [EBookChapter.Stylesheet] = [],
                         sharedViewport: String? = nil,
                         cfiSource: EPUBCFI.SourceText.Loader? = nil) -> EBookChapter {
        EBookChapter(support: support, spineIndex: spineIndex, packageSteps: packageSteps, reference: reference, text: text.finish(),
                          svgDefinitionText: svgDefinitionText.finish(), elements: elements,
                          omittedSelectorElements: omittedSelectorElements, formulas: formulas,
                          stylesheets: sharedStyles + stylesheets, imagePage: imagePage, viewport: viewport ?? sharedViewport, fixedMarkup: fixedMarkup,
                          fixedPageSize: fixedPageSize, hiddenSVGTextPaths: hiddenSVGTextPaths,
                          kindle: kindle, kindleText: kindleText, cfiSource: cfiSource)
    }

    /// @brief 标准块级 HTML 元素标签名集合。
    private static let blocks: Set<String> = [
        "address", "article", "aside", "blockquote", "caption", "dd", "div", "dl", "dt", "figcaption", "figure", "footer",
        "h1", "h2", "h3", "h4", "h5", "h6", "header", "hr", "li", "main", "nav", "ol", "p", "pre", "section",
        "table", "tbody", "td", "tfoot", "th", "thead", "tr", "ul"
    ]

    /**
     * @brief 判断指定小写标签名是否属于标准块级 HTML 元素。
     *
     * @param name 小写元素标签名。
     * @return 属于块级元素时返回 `true`。
     */
    fileprivate static func isBlock(_ name: String) -> Bool { blocks.contains(name) }

    /// @brief 解析章节正文时应完全忽略的非正文/交互控件元素标签集合。
    private static let ignored: Set<String> = [
        "applet", "audio", "base", "button", "embed", "form", "frame", "frameset", "iframe", "input",
        "noscript", "param", "rp", "script", "select", "template", "textarea", "video"
    ]

    /// @brief 静态渲染中需要跳过的 SMIL/SVG 动画元素标签集合。
    private static let svgAnimationElements: Set<String> = [
        "animate", "animatecolor", "animatemotion", "animatetransform", "discard", "set"
    ]
    /// @brief 在 SVG `<switch>` 分支选择中不视作图形内容的非图形子元素集合。
    private static let nonGraphicSVGChildren = svgAnimationElements.union(["defs", "desc", "metadata", "script", "style", "title", "view"])
    /// @brief 受支持的 SVG `requiredExtensions` 命名空间集合（XHTML 与 MathML）。
    private static let svgExtensions: Set<String> = ["http://www.w3.org/1999/xhtml", "http://www.w3.org/1998/Math/MathML"]

    /**
     * @brief 规范化语言标签（去除首尾空白、下划线转连字符并转为小写）。
     *
     * @param value 原始语言标签字符串。
     * @return 规范化后的 BCP 47 风格小写语言标签。
     */
    private static func normalizedLanguage(_ value: String) -> String {
        value.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: "_", with: "-").lowercased()
    }

    /**
     * @brief 评估 SVG 元素的条件处理属性（`requiredExtensions` 与 `systemLanguage`）。
     *
     * @param node 待评估的 SVG 节点。
     * @param supportsEmbeddedMarkup 当前上下文是否允许嵌入外部标记（如 `<defs>` 内部不允许）。
     * @return 满足条件时返回 `true`，否则返回 `false`。
     */
    private func matchesSVGConditions(_ node: EBookMarkup.Node, supportsEmbeddedMarkup: Bool) -> Bool {
        if let required = node.attributes["requiredExtensions"] ?? node.attributes["requiredextensions"] {
            let extensions = required.split(whereSeparator: \.isWhitespace)
            guard supportsEmbeddedMarkup, !extensions.isEmpty,
                  extensions.allSatisfy({ Self.svgExtensions.contains(String($0)) }) else { return false }
        }
        if let required = node.attributes["systemLanguage"] ?? node.attributes["systemlanguage"] {
            return required.split(separator: ",").contains { entry in
                let tag = Self.normalizedLanguage(String(entry))
                return !tag.isEmpty && svgLanguages.contains { $0 == tag || $0.hasPrefix(tag + "-") }
            }
        }
        return true
    }

    /**
     * @brief 从被条件跳过的 SVG 子树中仍旧提取 `<style>` 与 `<link>` 样式表声明。
     *
     * @param node 被跳过的 SVG 分支节点。
     * @throws CancellationError 当任务被取消时抛出。
     */
    private mutating func readBypassedSVGStyles(_ node: EBookMarkup.Node) throws {
        try Task.checkCancellation()
        let name = node.name.lowercased()
        guard !Self.ignored.contains(name) else { return }
        if Self.svgAnimationElements.contains(name),
           node.namespace == nil || node.namespace == EBookMarkup.svgNamespace { return }
        if name == "style" || name == "link" {
            readHeadContent(node)
        } else {
            for child in node.children { try readBypassedSVGStyles(child) }
        }
    }

    /**
     * @brief 将标记节点的属性拆分为普通渲染属性与仅供 CSS 选择器匹配的原始 URL 属性。
     *
     * 同时过滤掉以 `on` 开头的脚本事件属性。
     *
     * @param node 标记树节点。
     * @return 元组 `(attributes, urls)`。
     */
    private static func selectorAttributes(of node: EBookMarkup.Node)
        -> (attributes: [String: String], urls: [String: String]) {
        var attributes: [String: String] = [:]
        var urls: [String: String] = [:]
        for (key, value) in node.attributes {
            let local = key.split(whereSeparator: { $0 == ":" || $0 == "}" }).last?.lowercased() ?? key.lowercased()
            if EBookChapter.Element.urlAttributes.contains(local) {
                // Match authored URLs as strings without exposing them to the drawing attributes.
                urls[key] = value
            } else if !local.hasPrefix("on") {
                attributes[key] = value
            }
        }
        return (attributes, urls)
    }

    /**
     * @brief 递归遍历标记树节点，构建元素记录、正文/定义文本、公式、链接与图像引用。
     *
     * @param node 当前访问的标记树节点。
     * @param path 当前节点在文档树中的 EPUB CFI 偶数步骤路径。
     * @param inherited 从父节点继承的遍历上下文。
     * @param surroundingText 可选的前后文本源码点，用于为空体数学公式确定 CFI 边界。
     * @throws CancellationError 或文本/公式解析错误。
     */
    private mutating func visit(_ node: EBookMarkup.Node, path: [Int], inherited: Context,
                                surroundingText: (before: EBookPoint, after: EBookPoint)? = nil) throws {
        try Task.checkCancellation()
        let name = node.name.lowercased()
        if name == "head" {
            for child in node.children { readHeadContent(child) }
            return
        }
        if name == "style" || name == "link" || name == "meta" {
            readHeadContent(node)
            return
        }
        guard !Self.ignored.contains(name), node.attributes["hidden"] == nil else { return }

        let isSVG = node.namespace == EBookMarkup.svgNamespace || (node.namespace == nil && (name == "svg" || inherited.inSVG))
        // Draw the authored base state. The parent still counts animation elements for source CFIs.
        if isSVG, Self.svgAnimationElements.contains(name) { return }
        let embedsMarkup = name == "foreignobject"
        if embedsMarkup, !isSVG || !inherited.fixedMarkup || inherited.inSVGDefinitions { return }
        let evaluatesSVGConditions = isSVG && inherited.fixedMarkup
        let supportsEmbeddedMarkup = !inherited.inSVGDefinitions
        let includeSVGContent = !evaluatesSVGConditions || matchesSVGConditions(node, supportsEmbeddedMarkup: supportsEmbeddedMarkup)
        if !includeSVGContent {
            try readBypassedSVGStyles(node)
            // Keep an empty SVG page's root for dimensions and viewport resolution.
            if !path.isEmpty { return }
        }
        let switchesArtwork = evaluatesSVGConditions && name == "switch"
        let selectedBranch = switchesArtwork && includeSVGContent ? node.children.first { child in
            (child.namespace == nil || child.namespace == EBookMarkup.svgNamespace)
                && !Self.nonGraphicSVGChildren.contains(child.name.lowercased())
                && matchesSVGConditions(child, supportsEmbeddedMarkup: supportsEmbeddedMarkup)
        } : nil
        let svgText = isSVG && EBookMarkup.svgTextRoots.contains(name)
        if inherited.inSVGText, EBookChapter.svgDescriptionElements.contains(name) { return }
        var context = inherited
        context.inSVG = isSVG && !embedsMarkup
        context.inSVGFlow = isSVG && inherited.fixedMarkup && (inherited.inSVGFlow || name == "flowroot")
        context.inSVGFlowRegion = context.inSVGFlow && (inherited.inSVGFlowRegion || EBookMarkup.svgFlowRegions.contains(name))
        context.inSVGText = isSVG && (inherited.inSVGText || svgText)
        context.inSVGTextPath = context.inSVGText && (inherited.inSVGTextPath || name == "textpath")
        context.inSVGDefinitions = isSVG && (inherited.inSVGDefinitions || name == "defs" || name == "symbol" || name == "clippath" || name == "mask" || name == "filter" || name == "pattern" || name == "marker" || name == "view"
                                             || ["lineargradient", "radialgradient"].contains(name))
        context.language = node.attributes["xml:lang"] ?? node.attributes["lang"] ?? inherited.language
        context.direction = node.attributes["dir"] ?? inherited.direction
        context.preservingWhitespace = whitespaceMode(of: node, inherited: inherited.preservingWhitespace)
        let math = name == "math" && (node.namespace == nil || node.namespace == "http://www.w3.org/1998/Math/MathML")
        let formulaImage = name == "img" && node.attributes["role"]?.split(whereSeparator: \.isWhitespace).contains("math") == true
        let omitsText = omittedSVGTextPaths.contains(path)
        let omitsXHTML = omittedXHTMLTextPaths.contains(path)
        let flowBlock = !omitsText && context.inSVGFlow && !context.inSVGFlowRegion && EBookMarkup.svgFlowBlocks.contains(name)
        let block = !omitsXHTML && (Self.isBlock(name) || svgText || flowBlock || embedsMarkup
            || (math && node.attributes["display"] == "block"))
        if (svgText || flowBlock) && context.inSVGDefinitions { svgDefinitionText.finishParagraph() }
        if block && !context.inSVGDefinitions { text.finishParagraph() }
        let start = text.length
        let definitionStart = svgDefinitionText.length
        let elementIndex = elements.count
        let isAuxiliary = name == "rt" || name == "annotation" || name == "annotation-xml"
        var auxiliaryText: EBookText?
        if isAuxiliary && !omitsXHTML {
            var builder = EBookTextBuilder()
            try appendAuxiliary(node, path: path, to: &builder)
            auxiliaryText = builder.finish()
        }
        let selectors = Self.selectorAttributes(of: node)
        var attributes = selectors.attributes
        if isSVG, let href = node.attributes["href"] ?? node.attributes[Self.xlinkHref] ?? node.attributes["xlink:href"] {
            let local = EBookReference(href: href, from: reference.path)
            let textPath = name == "textpath" && local?.fragment != nil
            if textPath || name == "filter" || name == "feimage" || name == "pattern" || ["lineargradient", "radialgradient"].contains(name)
                || (name == "use" && local != nil) {
                attributes["href"] = href
            }
        }
        let artwork = name == "object" && !isSVG ? objectImage(for: node) : image(for: node)
        var childElementCount = 0
        var childTypeCounts: [ElementType: Int] = [:]
        for case .element(let child) in node.content {
            childElementCount += 1
            childTypeCounts[ElementType(child), default: 0] += 1
        }
        elements.append(.init(path: path, name: name, namespace: isSVG ? EBookMarkup.svgNamespace : node.namespace,
                              attributes: attributes,
                              language: context.language, direction: context.direction, link: link(for: node),
                              image: artwork, auxiliaryText: auxiliaryText, range: start..<start,
                              selectorURLAttributes: selectors.urls, childElementCount: childElementCount))
        guard includeSVGContent else { return }
        // The children address the case where the embedded artwork cannot be displayed.
        if name == "object", artwork != nil { return }
        if math || formulaImage {
            guard !omitsXHTML else { return }
            let formula = try readFormula(node, path: path, display: block, surroundingText: surroundingText)
            formulas.append(formula)
            elements[elementIndex].range = formula.range
            if block { text.finishParagraph() }
            return
        } else if name == "br" {
            if !omitsXHTML { text.breakLine() }
        } else if !isAuxiliary {
            var childIndex = 0
            var childTypeIndexes: [ElementType: Int] = [:]
            var previousChunkLength = 0
            let ignoresRubySpacing = name == "rbc" || name == "rtc"
                || (name == "ruby" && node.children.contains { $0.name.lowercased() == "rb" || $0.name.lowercased() == "rbc" })
            for item in node.content {
                switch item {
                case .element(let child):
                    childIndex += 1
                    let type = ElementType(child)
                    childTypeIndexes[type, default: 0] += 1
                    let typePosition = (index: childTypeIndexes[type] ?? 1, count: childTypeCounts[type] ?? 1)
                    let step = childIndex * 2
                    let childPath = path + [step]
                    let elementCount = elements.count
                    if switchesArtwork, child !== selectedBranch, child.name.lowercased() != "defs" {
                        try readBypassedSVGStyles(child)
                    } else {
                        let before = EBookPoint(path: path + [step - 1], offset: previousChunkLength)
                        let after = EBookPoint(path: path + [step + 1], offset: 0)
                        try visit(child, path: childPath, inherited: context, surroundingText: (before, after))
                    }
                    if elements.count == elementCount {
                        // An authored sibling can influence CSS even when it contributes no layout or text.
                        let selectors = Self.selectorAttributes(of: child)
                        omittedSelectorElements[childPath] = .init(path: childPath, name: child.name.lowercased(),
                            namespace: child.namespace, attributes: selectors.attributes,
                            language: child.attributes["xml:lang"] ?? child.attributes["lang"] ?? context.language, direction: nil,
                            link: nil, image: nil, auxiliaryText: nil, range: 0..<0, selectorURLAttributes: selectors.urls,
                            typePosition: typePosition)
                    } else {
                        elements[elementCount].typePosition = typePosition
                    }
                    previousChunkLength = 0
                case .text(let value):
                    // CFI counts only element siblings. Character data lies between two even steps.
                    previousChunkLength += value.utf16.count
                    // Skipped text still counts toward its authored CFI offsets.
                    guard !switchesArtwork, !context.inSVGFlowRegion, !omitsText, !omitsXHTML else { continue }
                    if ignoresRubySpacing, value.allSatisfy(\.isWhitespace) { continue }
                    if context.inSVGFlow, ["flowroot", "flowdiv"].contains(name), value.allSatisfy(\.isWhitespace) { continue }
                    let sourcePath = path + [childIndex * 2 + 1]
                    if context.inSVGText, context.fixedMarkup {
                        let mode = whitespaceModes[path] ?? .normal
                        if context.inSVGDefinitions {
                            try svgDefinitionText.appendSVG(value, at: sourcePath, mode: mode, onPath: context.inSVGTextPath)
                        } else {
                            try text.appendSVG(value, at: sourcePath, mode: mode, onPath: context.inSVGTextPath)
                        }
                    } else if !context.inSVGDefinitions, !isSVG, usesXHTMLWhitespace {
                        try text.appendFixedXHTML(value, at: sourcePath, mode: whitespaceModes[path] ?? .normal)
                    } else if !context.inSVGDefinitions {
                        try text.append(value, at: sourcePath, preservingWhitespace: context.preservingWhitespace)
                    } else if context.inSVGText {
                        try svgDefinitionText.append(value, at: sourcePath, preservingWhitespace: context.preservingWhitespace)
                    }
                }
            }
        }
        if context.inSVGFlow, !context.inSVGFlowRegion, !omitsText {
            if name == "flowline" {
                if context.inSVGDefinitions { svgDefinitionText.finishFlowLine() }
                else { text.finishFlowLine() }
            } else if name == "flowpara" {
                if context.inSVGDefinitions, definitionStart == svgDefinitionText.length {
                    svgDefinitionText.appendEmptyFlowParagraph()
                } else if !context.inSVGDefinitions, start == text.length {
                    text.appendEmptyFlowParagraph()
                }
            }
        }
        elements[elementIndex].range = text.contentRange(from: start)
        if context.inSVGDefinitions {
            let range = svgDefinitionText.contentRange(from: definitionStart)
            if !range.isEmpty || (context.inSVGFlow && name == "flowregionbreak") {
                elements[elementIndex].svgDefinitionRange = range
            }
            if svgText || flowBlock { svgDefinitionText.finishParagraph() }
        } else if block { text.finishParagraph() }
    }

    /// @brief XLink `href` 属性的克拉克（Clark）命名空间表示形式。
    private static let xlinkHref = "{http://www.w3.org/1999/xlink}href"

    /**
     * @brief 解析 MathML 或 `role="math"` 图像节点，生成 `EBookFormula` 并在正文中插入原子描述占位。
     *
     * @param node 公式标记节点。
     * @param path 该节点在文档树中的 CFI 路径。
     * @param display 是否以独立块级公式展示。
     * @param surroundingText 空节点情况下用于定位 CFI 起止边界的前后源码点。
     * @return 解析得到的 `EBookFormula`。
     * @throws MathML 表达式解析过程中抛出的错误。
     */
    private mutating func readFormula(_ node: EBookMarkup.Node, path: [Int], display: Bool,
                                     surroundingText: (before: EBookPoint, after: EBookPoint)?) throws -> EBookFormula {
        let expression = try EBookMathExpression.parse(node)
        let staticImage = node.firstDescendant { $0.name.lowercased() == "annotation-xml" }?
            .firstDescendant { ["img", "image"].contains($0.name.lowercased()) }
        let fallback = image(for: node) ?? node.attributes["altimg"].flatMap(resolveImage) ?? staticImage.flatMap(image(for:))
        let descriptions = [node.attributes["alttext"], node.attributes["alt"], node.attributes["aria-label"],
                            staticImage?.attributes["alt"], expression?.linearText]
        let description = descriptions.compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first { !$0.isEmpty && $0.utf16.count <= 16_384 } ?? support.formulaLabel
        let trailingLength: Int
        if case .text(let value) = node.content.last { trailingLength = value.utf16.count }
        else { trailingLength = 0 }
        // Generated descriptions have no source character offsets of their own.
        let first = EBookPoint(path: path + [1], offset: 0)
        let last = EBookPoint(path: path + [node.children.count * 2 + 1], offset: trailingLength)
        let boundaries = first == last ? surroundingText ?? (first, last) : (first, last)
        let range = text.appendAtomic(description, from: boundaries.0, to: boundaries.1)
        return EBookFormula(range: range, display: display, expression: expression, fallbackImage: fallback, description: description)
    }

    /**
     * @brief 根据节点内联 `white-space` 样式与标签名决定流式解析时的空白保留状态。
     *
     * @param node 当前标记节点。
     * @param inherited 父节点继承的空白保留标志。
     * @return 是否保留原始空白与换行。
     */
    private func whitespaceMode(of node: EBookMarkup.Node, inherited: Bool) -> Bool {
        let declaration = node.attributes["style"]?.split(separator: ";").last { entry in
            entry.split(separator: ":", maxSplits: 1).first?.trimmingCharacters(in: .whitespaces).lowercased() == "white-space"
        }
        let value = declaration?.split(separator: ":", maxSplits: 1).last?.trimmingCharacters(in: .whitespaces).lowercased()
        switch value {
        case "pre", "pre-wrap", "break-spaces": return true
        case "normal", "nowrap", "pre-line": return false
        default: return node.name.lowercased() == "pre" || inherited
        }
    }

    /**
     * @brief 递归收集辅助节点（如 `<rt>`、`<annotation>`）中的纯文本内容。
     *
     * @param node 辅助标记节点。
     * @param path 节点对应的 CFI 路径。
     * @param builder 目标文本构建器。
     * @throws CancellationError 或文本追加错误。
     */
    private func appendAuxiliary(_ node: EBookMarkup.Node, path: [Int], to builder: inout EBookTextBuilder) throws {
        try Task.checkCancellation()
        var childIndex = 0
        for item in node.content {
            switch item {
            case .element(let child):
                childIndex += 1
                if !Self.ignored.contains(child.name.lowercased()) {
                    try appendAuxiliary(child, path: path + [childIndex * 2], to: &builder)
                }
            case .text(let value):
                try builder.append(value, at: path + [childIndex * 2 + 1], preservingWhitespace: false)
            }
        }
    }

    /**
     * @brief 提取文档头或正文中的 `<style>`、`<link rel="stylesheet">` 与 `<meta name="viewport">` 元信息。
     *
     * @param node 头部元信息节点。
     */
    private mutating func readHeadContent(_ node: EBookMarkup.Node) {
        let attributes = node.attributes
        let media = attributes["media"]
        switch node.name.lowercased() {
        case "style":
            stylesheets.append(.embedded(node.rawText, media: media))
        case "link":
            if attributes["rel"]?.lowercased().split(whereSeparator: \.isWhitespace).contains("stylesheet") == true,
               let href = attributes["href"], let target = resolveReference(href) {
                stylesheets.append(.resource(target, media: media))
            }
        case "meta":
            if !hasViewport, attributes["name"]?.lowercased() == "viewport" {
                hasViewport = true
                viewport = attributes["content"]
            }
        default: break
        }
    }

    /**
     * @brief 从 `<a>` 节点解析电子书内部链接或外部 HTTP/HTTPS 网页链接。
     *
     * @param node 标记树节点。
     * @return 解析得到的 `EBookChapter.Link`；非链接或地址无效时返回 `nil`。
     */
    private func link(for node: EBookMarkup.Node) -> EBookChapter.Link? {
        guard node.name.lowercased() == "a" else { return nil }
        if usesMobipocketAttributes, let filepos = node.attributes["filepos"] {
            return resolveReference("filepos:\(filepos)").map(EBookChapter.Link.book)
        }
        guard let href = node.attributes["href"] ?? node.attributes[Self.xlinkHref] ?? node.attributes["xlink:href"],
              !href.isEmpty else { return nil }
        if let target = resolveReference(href) { return .book(target) }
        if let url = URL(string: href), ["https", "http"].contains(url.scheme?.lowercased() ?? ""), url.host?.isEmpty == false { return .web(url) }
        return nil
    }

    /**
     * @brief 识别固定版面 HTML 中承载有效图像资源的 `<object>` 元素。
     *
     * @param node `<object>` 标记节点。
     * @return 指向受支持图像资源的 `EBookReference`；非图像或自引用时返回 `nil`。
     */
    private func objectImage(for node: EBookMarkup.Node) -> EBookReference? {
        guard let objectImages, let source = node.attributes["data"], !source.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              let artwork = resolveImage(source), artwork.path != reference.path else { return nil }
        if let type = node.attributes["type"]?.split(separator: ";", maxSplits: 1).first?
            .trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
           !type.isEmpty, type != "application/octet-stream", !type.hasPrefix("image/") {
            return nil
        }
        return objectImages(artwork) ? artwork : nil
    }

    /**
     * @brief 从 `<img>` 或 SVG `<image>` 节点解析图像资源引用。
     *
     * @param node 标记树节点。
     * @return 解析得到的图像 `EBookReference`；非图像节点或路径缺失时返回 `nil`。
     */
    private func image(for node: EBookMarkup.Node) -> EBookReference? {
        let target: String?
        switch node.name.lowercased() {
        case "img":
            if usesMobipocketAttributes, let index = node.attributes["recindex"] {
                target = "recindex:\(index)"
            } else { target = node.attributes["src"] }
        case "image": target = node.attributes["href"] ?? node.attributes[Self.xlinkHref] ?? node.attributes["xlink:href"]
        default: return nil
        }
        guard let target, !target.isEmpty else { return nil }
        return resolveImage(target)
    }

    /**
     * @brief 解析图像目标地址，支持内联 `data:` URL 与出版物内部相对路径。
     *
     * @param target 原始图像地址字符串。
     * @return 对应的 `EBookReference`；解析失败时返回 `nil`。
     */
    private func resolveImage(_ target: String) -> EBookReference? {
        let target = target.trimmingCharacters(in: .whitespacesAndNewlines)
        if EBookReference.isDataURL(target) { return EBookReference(inlineImageURL: target) }
        return resolveReference(target)
    }
}
