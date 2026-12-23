/**
 * @file MOBI6Publication.swift
 * @brief 实现独立 Mobipocket（MOBI6）电子书的分节、锚点注入、资源读取、章节解析与目录提取。
 */

import EBookStyles
import PublicationCore
import KindleCore
import Foundation

/**
 * @brief Mobipocket（MOBI6）出版物的 `ChapterResources` 实现。
 *
 * 将独立 MOBI6 电子书解压后的全文字节流按分页标签拆分为书脊章节，
 * 解析并重写全书范围的 `filepos` 内部链接与 `recindex` 媒体资源引用，
 * 并针对固定版式书籍将首页样式表、视口与 `<body>` 样式属性向下继承到后续分页。
 */
public struct MOBI6Publication: ChapterResources {
    /// @brief 章节样式构建支持类型。
    private let support: any ChapterStyleSupport.Type

    /**
     * @brief 按分页符切分出的单个 MOBI6 章节字节范围与归属锚点集合。
     */
    private struct Section: Sendable {
        /// @brief 该节逻辑起始字节偏移（包含引导分页符起点，用于锚点归属与稳定书脊 ID）。
        let start: Int
        /// @brief 去除分隔分页符后的实际章节内容字节范围。
        let content: Range<Int>
        /// @brief 需要注入到本节标记中的 `filepos` 锚点列表。
        var anchors: [MOBI6Markup.Anchor] = []
    }

    /**
     * @brief 固定版式 MOBI6 从首节提取并供后续各页继承的文档级样式与视口配置。
     */
    private struct DocumentStyle: Sendable {
        /// @brief 首节 `<body>` 元素上需要继承的样式与排版属性字典。
        var body: [String: String] = [:]
        /// @brief 首节 `<head>` 中解析得到的共享样式表列表。
        var stylesheets: [EBookChapter.Stylesheet] = []
        /// @brief 首节 `<head>` 中声明的共享视口元信息；未声明时为 `nil`。
        var viewport: String?
    }

    /// @brief 底层 Kindle 文件读取器。
    private let file: KindleFile
    /// @brief 解压并拼接后的整本 MOBI6 原始字节流（用于按需切分章节与解析 `filepos`）。
    private let bytes: Data
    /// @brief 按分页顺序划分的全部章节范围与锚点表。
    private let sections: [Section]
    /// @brief `filepos` 原始字符串到目标章节锚点 `EBookReference` 的查找表。
    private let targets: [String: EBookReference]
    /// @brief 由 `<reference type="toc">` 解析出的目录入口引用；未声明时为 `nil`。
    private let contents: EBookReference?
    /// @brief 固定版式书籍从第 0 节提取的共享文档样式；流式书籍为 `nil`。
    private let documentStyle: DocumentStyle?
    /// @brief 供阅读器消费的有序书脊条目列表。
    public let spine: [ChapterModel.SpineItem]
    /// @brief 固定版式下有效可见页面的章节索引区间（流式书籍覆盖全部分节）。
    public let fixedPageSections: Range<Int>
    /// @brief 出版物声明的语言标识符；未声明时为 `nil`。
    public var language: String? { file.language }
    /// @brief 出版物声明的阅读方向；未声明时为 `nil`。
    public var readingDirection: String? { file.readingDirection }
    /// @brief 版式声明字符串（固定版式返回 `"pre-paginated"`，否则为 `nil`）。
    public var layout: String? { file.isFixedLayout ? "pre-paginated" : nil }
    /// @brief 指示当前出版物是否支持固定版式双页跨页展示。
    public var supportsFixedSpreads: Bool { file.isFixedLayout }

    /**
     * @brief 从非 KF8 的 `KindleFile` 解压全文、索引分页与 `filepos` 锚点并构建 MOBI6 出版物模型。
     *
     * @param file 已打开的 MOBI6 `KindleFile` 容器（不可为 KF8 模式）。
     * @param support 章节样式构建支持类型。
     * @throws KindleFailure 当文件为 KF8、正文解压损坏、或分页/锚点超出资源上限时抛出错误。
     * @throws CancellationError 当任务被取消时抛出取消错误。
     */
    public init(file: KindleFile, support: any ChapterStyleSupport.Type) throws {
        self.support = support
        guard !file.usesKF8 else { throw KindleFailure.damagedKindleBook }
        self.file = file
        // The Kindle container already limits standalone MOBI text to 48 MiB.
        // Keep the decompressed bytes to resolve document-wide filepos addresses.
        var bytes = Data()
        try file.readTextRecords { _, record in bytes.append(record) }
        self.bytes = bytes
        let index = try MOBI6Markup.index(bytes, encoding: file.encoding, fixed: file.isFixedLayout)
        var sections: [Section] = []
        var start = 0
        var body = 0
        for delimiter in index.breaks {
            sections.append(Section(start: start, content: body..<delimiter.lowerBound))
            start = delimiter.lowerBound
            body = delimiter.upperBound
        }
        sections.append(Section(start: start, content: body..<bytes.count))
        var targets: [String: EBookReference] = [:]
        var section = 0
        for anchor in index.anchors {
            while section + 1 < sections.count, sections[section + 1].start <= anchor.byte { section += 1 }
            sections[section].anchors.append(anchor)
            targets[anchor.filepos] = EBookReference(path: String(section), fragment: anchor.id)
        }
        self.sections = sections
        self.targets = targets
        contents = index.contents.flatMap { targets[$0] }
        let firstPage = index.readableSections.firstIndex(of: true)
        let lastPage = index.readableSections.lastIndex(of: true)
        let fixedPages: Range<Int>
        if file.isFixedLayout, let firstPage, let lastPage {
            fixedPages = firstPage..<(lastPage + 1)
        } else {
            fixedPages = sections.indices
        }
        fixedPageSections = fixedPages
        spine = sections.enumerated().map { position, section in
            // Match the spine IDs saved by existing MOBI6 readers.
            .kindle(index: position, id: "mobi6:1:\(section.start)", mediaType: "text/html",
                    isLinear: file.isFixedLayout ? fixedPages.contains(position) : index.readableSections[position])
        }
        if file.isFixedLayout {
            let first = Section(start: sections[0].start, content: sections[0].content)
            let root = try Self.readMarkup(bytes, section: first, encoding: file.encoding)
            var style = DocumentStyle(body: Self.bodyStyle(root.child("body")?.attributes ?? [:]))
            if let head = root.child("head") {
                var builder = EBookChapterBuilder(support: support, reference: .init(path: "0"))
                try builder.read(head, publicationLanguage: file.language)
                let parsed = builder.finish(spineIndex: 0, packageSteps: [], imagePage: nil)
                style.stylesheets = parsed.stylesheets
                style.viewport = parsed.viewport
            }
            documentStyle = style
        } else { documentStyle = nil }
    }

    /**
     * @brief 返回指定书脊条目对应的内容资源描述。
     *
     * @param item 目标书脊条目。
     * @return 该书脊条目的内容资源。
     */
    public func contentResource(for item: ChapterModel.SpineItem) -> ChapterModel.Resource? { item.resource }

    /**
     * @brief 按 `recindex:<1基十进制编号>` 读取 MOBI6 资源区中的图像或外部资源字节数据。
     *
     * @param reference 目标资源引用。
     * @param limit 允许读取的最大字节数。
     * @return 对应资源记录的原始字节数据；路径不是合法 `recindex:` 引用时返回 `nil`。
     * @throws KindleFailure 当资源记录索引越界或大小超限时抛出错误。
     */
    public func resourceData(for reference: EBookReference, limit: Int) throws -> Data? {
        guard reference.path.hasPrefix("recindex:"),
              let number = MOBI6Markup.decimal(String(reference.path.dropFirst("recindex:".count))), number > 0 else {
            return nil
        }
        return try file.resource(at: number - 1, limit: limit)
    }

    /**
     * @brief 将样式中引用的 `recindex:` 或相对路径解析为规范化的 `EBookReference`。
     *
     * @param href 样式或标记中的原始引用字符串。
     * @param source 发起引用的源章节路径。
     * @return 解析得到的资源引用；无法解析时返回 `nil`。
     */
    public func styleResource(_ href: String, from source: String) -> EBookReference? {
        if href.hasPrefix("recindex:"),
           let number = MOBI6Markup.decimal(String(href.dropFirst("recindex:".count))), number > 0 {
            return EBookReference(path: href)
        }
        return EBookReference(href: href, from: source)
    }

    /**
     * @brief 读取指定引用指向的样式表资源并按 UTF-8 解码为 CSS 文本。
     *
     * @param reference 样式表资源引用。
     * @param limit 允许读取的最大字节数。
     * @return 解码后的 CSS 文本；资源不存在或非有效 UTF-8 时返回 `nil`。
     * @throws KindleFailure 当读取失败或超限时抛出错误。
     */
    public func stylesheet(for reference: EBookReference, limit: Int) throws -> String? {
        try resourceData(for: reference, limit: limit).flatMap { String(data: $0, encoding: .utf8) }
    }

    /**
     * @brief 解析指定书脊索引处的 MOBI6 章节为完整的 `EBookChapter`。
     *
     * 自动解析 `filepos:` 内部跳转与 `recindex:` 媒体引用，并在固定版式后续分页上继承首节的样式与视口配置。
     *
     * @param index 目标章节在 `spine` 中的零基索引。
     * @return 解析完成的 `EBookChapter` 实例。
     * @throws KindleFailure 当索引越界、标记解析失败或超限时抛出错误。
     * @throws CancellationError 当任务被取消时抛出取消错误。
     */
    public func parsedChapter(at index: Int) throws -> EBookChapter {
        guard spine.indices.contains(index), let reference = spine[index].resource.reference else {
            throw KindleFailure.damagedKindleBook
        }
        var builder = EBookChapterBuilder(support: support, reference: reference, usesMobipocketAttributes: true) { href in
            if href.lowercased().hasPrefix("filepos:") { return targets[String(href.dropFirst("filepos:".count))] }
            if href.hasPrefix("recindex:") { return EBookReference(path: href) }
            return EBookReference(href: href, from: reference.path)
        }
        let inherited = index == 0 ? nil : documentStyle
        let root = try markup(at: index)
        try builder.read(inherited.map { Self.inheritingBody($0.body, in: root) } ?? root, publicationLanguage: language,
                         fixedMarkup: file.isFixedLayout, stylesheetPublication: self, sharedStyles: inherited?.stylesheets ?? [])
        let chapter = builder.finish(spineIndex: index, packageSteps: spine[index].cfiSteps, imagePage: nil,
                                     fixedMarkup: file.isFixedLayout, fixedPageSize: file.originalResolution,
                                     sharedStyles: inherited?.stylesheets ?? [], sharedViewport: inherited?.viewport)
        return chapter
    }

    /**
     * @brief 从 `<body>` 属性字典中筛选适合向下继承的样式、类名、方向与语言属性。
     *
     * @param attributes 原始 `<body>` 元素的全部属性键值对。
     * @return 仅包含可继承属性的子字典。
     */
    private static func bodyStyle(_ attributes: [String: String]) -> [String: String] {
        attributes.filter { ["style", "class", "dir", "lang", "xml:lang", "align"].contains($0.key) }
    }

    /**
     * @brief 将首节继承的 `<body>` 属性合并到目标分页文档的 `<body>` 节点上。
     *
     * 对 `style` 与 `class` 执行追加拼接（局部属性优先覆盖同名声明），其余属性以局部值优先。
     *
     * @param inherited 需要继承的全局 `<body>` 属性字典。
     * @param root 目标分页的文档根节点。
     * @return 合并继承属性后的新文档根节点；若无继承属性或缺少 `<body>` 则原样返回 `root`。
     */
    private static func inheritingBody(_ inherited: [String: String], in root: EBookMarkup.Node) -> EBookMarkup.Node {
        guard !inherited.isEmpty, root.name == "html", let body = root.child("body") else { return root }
        var attributes = inherited.merging(body.attributes) { _, local in local }
        if let globalStyle = inherited["style"], let localStyle = body.attributes["style"] {
            attributes["style"] = globalStyle + ";" + localStyle
        }
        if let globalClasses = inherited["class"], let localClasses = body.attributes["class"] {
            attributes["class"] = globalClasses + " " + localClasses
        }
        let replacement = EBookMarkup.Node(body.name, namespace: body.namespace, attributes: attributes)
        replacement.content = body.content
        let page = EBookMarkup.Node(root.name, namespace: root.namespace, attributes: root.attributes)
        page.content = root.content.map { item in
            if case .element(let node) = item, node === body { return .element(replacement) }
            return item
        }
        return page
    }

    /**
     * @brief 从 `<reference type="toc">` 指向的目录章节锚点之后提取全部 `filepos` 链接，并按缩进深度构建目录树。
     *
     * @return 提取得到的层级化 `ChapterModel.Navigation`；未声明有效目录锚点时返回空导航。
     * @throws KindleFailure 当目录所在章节解析失败或超限时抛出错误。
     * @throws CancellationError 当任务被取消时抛出取消错误。
     */
    public func parsedNavigation() throws -> ChapterModel.Navigation {
        guard let contents, let section = Int(contents.path), let anchor = contents.fragment else { return .init() }
        let root = try markup(at: section)
        var entries: [ChapterModel.NavigationItem] = []
        var parents: [Int?] = []
        var stack: [(indent: Int, index: Int)] = []
        var reachedContents = false
        func collect(_ node: EBookMarkup.Node, indent: Int) throws {
            try Task.checkCancellation()
            if node.attributes["id"] == anchor { reachedContents = true }
            if reachedContents, node.name == "a", let title = node.label, let id = MOBI6Markup.filepos(node.attributes),
               let target = targets[id] {
                while let last = stack.last, last.indent >= indent { stack.removeLast() }
                parents.append(stack.last?.index)
                stack.append((indent, entries.count))
                entries.append(.init(title: title, target: target, children: []))
            }
            let nextIndent = indent + (node.name == "blockquote" ? 2 : ["ol", "ul", "p"].contains(node.name) ? 1 : 0)
            for child in node.children { try collect(child, indent: nextIndent) }
        }
        try collect(root, indent: 0)
        let children = Dictionary(grouping: entries.indices, by: { parents[$0] })
        func items(parent: Int?) -> [ChapterModel.NavigationItem] {
            (children[parent] ?? []).map { index in
                let entry = entries[index]
                return .init(title: entry.title, target: entry.target, children: items(parent: index))
            }
        }
        return .init(contents: items(parent: nil))
    }

    /**
     * @brief 读取并解析指定索引章节注入锚点后的 HTML DOM 树。
     *
     * @param index 目标章节索引。
     * @return 解析得到的文档根节点。
     * @throws KindleFailure 当章节大小超限或解析超过资源上限时抛出错误。
     * @throws CancellationError 当任务被取消时抛出取消错误。
     */
    private func markup(at index: Int) throws -> EBookMarkup.Node {
        try Self.readMarkup(bytes, section: sections[index], encoding: file.encoding)
    }

    /**
     * @brief 在原始字节切片的指定位置注入 `<a id="filepos..."></a>` 锚点标签，并解码解析为 HTML DOM 树。
     *
     * @param bytes 整本 MOBI6 解压后的原始字节流。
     * @param section 当前目标章节的字节范围与锚点列表。
     * @param encoding 章节字符编码。
     * @return 解析得到的 HTML 根节点；若首尾分页导致无有效正文的空节，则返回空 `<html>` 节点。
     * @throws KindleFailure 当注入锚点后的字节长度或 DOM 节点数超出资源上限时抛出错误。
     * @throws CancellationError 当任务被取消时抛出取消错误。
     */
    private static func readMarkup(_ bytes: Data, section: Section, encoding: KindleFile.Encoding) throws -> EBookMarkup.Node {
        try Task.checkCancellation()
        var raw = Data()
        var start = section.content.lowerBound
        for anchor in section.anchors {
            let byte = max(start, anchor.byte)
            raw.append(bytes[start..<byte])
            raw.append(contentsOf: "<a id=\"\(anchor.id)\"></a>".utf8)
            start = byte
        }
        raw.append(bytes[start..<section.content.upperBound])
        guard raw.count <= 48 * 1024 * 1024 else { throw KindleFailure.publicationResourceLimit }
        let decoded = encoding.decode(raw)
        do {
            return try EBookMarkup.readChapter(Data(decoded.utf8), mediaType: "text/html")
        } catch PublicationReadError.invalidPackage {
            // A leading or trailing page delimiter can leave a section with no body.
            return EBookMarkup.Node("html", namespace: nil, attributes: [:])
        } catch PublicationReadError.resourceLimit {
            throw KindleFailure.publicationResourceLimit
        }
    }
}
