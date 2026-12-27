/**
 * @file KF8ReflowPublication.swift
 * @brief 将重组后的 KF8 出版物适配为与 EPUB 统一的 `ChapterResources` 排版、资源与导航接口。
 */

import EBookStyles
import PublicationCore
import KindleCore
import Foundation
import GraphicsCore

/**
 * @brief KF8 出版物的统一章节与资源适配器。
 *
 * 通过与 EPUB 相同的布局与文本模型暴露重组后的 KF8 内容，
 * 负责书脊构建、固定版式跨页属性解析、样式/字体/嵌入资源转发、章节解析与目录树构建。
 */
public struct KF8ReflowPublication: ChapterResources {
    /// @brief 章节样式支持实现类型，供 `EBookChapterBuilder` 解析样式时使用。
    private let support: any ChapterStyleSupport.Type
    /// @brief 底层 KF8 出版物结构实例。
    private let book: KF8Publication
    /// @brief 指示当前 KF8 书籍是否为固定版式（Fixed-Layout）。
    private let fixedLayout: Bool
    /// @brief 固定版式声明的原始页面分辨率；流式书籍为 `nil`。
    private let originalResolution: Size2D?
    /// @brief 供阅读器消费的有序书脊条目列表。
    public let spine: [ChapterModel.SpineItem]
    /// @brief 出版物声明的语言标识符；未声明时为 `nil`。
    public var language: String? { book.language }
    /// @brief 出版物声明的阅读方向；未声明时为 `nil`。
    public var readingDirection: String? { book.readingDirection }
    /// @brief 版式声明字符串（固定版式返回 `"pre-paginated"`，否则为 `nil`）。
    public var layout: String? { fixedLayout ? "pre-paginated" : nil }
    /// @brief 指示当前出版物是否支持固定版式双页跨页展示。
    public var supportsFixedSpreads: Bool { fixedLayout }

    /**
     * @brief 从 `KindleFile` 与章节样式支持类型初始化 KF8 适配器并构建书脊。
     *
     * @param source 已打开的 KF8 `KindleFile` 容器实例。
     * @param support 章节样式构建支持类型。
     * @throws KindleFailure 当底层 `KF8Publication` 解析失败时抛出错误。
     * @throws CancellationError 当任务被取消时抛出取消错误。
     */
    public init(file source: KindleFile, support: any ChapterStyleSupport.Type) throws {
        self.support = support
        let book = try KF8Publication(file: source)
        self.book = book
        fixedLayout = source.isFixedLayout
        originalResolution = source.isFixedLayout ? source.originalResolution : nil
        let properties = source.isFixedLayout ? Self.spreadProperties(from: source, sectionCount: book.sections.count) : [:]
        try Task.checkCancellation()
        let hasLinearSections = book.sections.contains(where: \.isLinear)
        spine = book.sections.enumerated().map { index, section in
            .kindle(index: index, id: book.spineID(of: section),
                    mediaType: "application/xhtml+xml", isLinear: section.isLinear || !hasLinearSections,
                    properties: properties[index] ?? [])
        }
    }

    /**
     * @brief 返回指定书脊条目对应的内容资源描述。
     *
     * @param item 目标书脊条目。
     * @return 该书脊条目的内容资源。
     */
    public func contentResource(for item: ChapterModel.SpineItem) -> ChapterModel.Resource? { item.resource }

    /**
     * @brief 读取指定引用指向的 KF8 嵌入资源或流数据。
     *
     * @param reference 目标资源引用。
     * @param limit 允许读取的最大字节数。
     * @return 资源原始字节数据；不存在时返回 `nil`。
     * @throws KindleFailure 当资源读取失败或超限时抛出错误。
     */
    public func resourceData(for reference: EBookReference, limit: Int) throws -> Data? {
        try book.resource(for: reference.path, limit: limit)
    }

    /**
     * @brief 读取并解码指定引用指向的嵌入字体数据。
     *
     * @param reference 字体资源引用。
     * @param limit 解码后字体允许的最大字节数。
     * @return 解码后的字体字节数据；非有效字体资源时返回 `nil`。
     * @throws KindleFailure 当字体记录损坏或超限时抛出错误。
     */
    public func resourceFontData(for reference: EBookReference, limit: Int) throws -> Data? {
        try book.fontData(for: reference.path, limit: limit)
    }

    /**
     * @brief 将样式表或字体引用路径解析为规范化的 `EBookReference`。
     *
     * @param href 样式或标记中出现的资源引用字符串。
     * @param source 发起引用的源路径（KF8 内部地址全局有效，不依赖相对源路径）。
     * @return 规范化后的 `EBookReference`；无法识别时返回 `nil`。
     */
    public func styleResource(_ href: String, from source: String) -> EBookReference? {
        KF8Publication.styleResource(href)
    }

    /**
     * @brief 读取并解码指定引用对应的 CSS 样式表文本。
     *
     * @param reference 样式表资源引用。
     * @param limit 允许读取的最大字节数。
     * @return 解码后的 CSS 文本；不存在时返回 `nil`。
     * @throws KindleFailure 当读取失败或超限时抛出错误。
     */
    public func stylesheet(for reference: EBookReference, limit: Int) throws -> String? {
        try book.stylesheet(for: reference.path, limit: limit)
    }

    /**
     * @brief 解析指定书脊索引处的 KF8 章节为完整的 `EBookChapter`，并附带字节级文本源映射。
     *
     * @param index 目标章节在 `spine` 中的零基索引。
     * @return 解析完成的 `EBookChapter` 实例。
     * @throws KindleFailure 当索引无效、章节标记损坏或超限时抛出错误。
     * @throws CancellationError 当任务被取消时抛出取消错误。
     */
    public func parsedChapter(at index: Int) throws -> EBookChapter {
        guard spine.indices.contains(index), let reference = spine[index].resource.reference else {
            throw KindleFailure.damagedKindleBook
        }
        let raw = try book.chapter(at: index)
        var builder = EBookChapterBuilder(support: support, reference: reference) { href in
            if let location = book.location(for: href) { return Self.reference(to: location) }
            if let resource = KF8Publication.styleResource(href) { return resource }
            return EBookReference(href: href, from: reference.path)
        }
        let markup = try raw.markup()
        let textSource = try KF8TextSource.read(bodyIn: markup, bytes: raw.bytes, encoding: raw.encoding)
        try builder.read(markup, publicationLanguage: language, fixedMarkup: fixedLayout, stylesheetPublication: self)
        return builder.finish(spineIndex: index, packageSteps: spine[index].cfiSteps, imagePage: nil,
                              fixedMarkup: fixedLayout, fixedPageSize: originalResolution,
                              kindle: raw, kindleText: textSource)
    }

    /**
     * @brief 将 KF8 平铺目录大纲重建为层级化的 `ChapterModel.Navigation` 目录树。
     *
     * @return 包含顶层及嵌套目录项的导航结构。
     * @throws KindleFailure 当目录嵌套深度达到安全上限（96 层）时抛出资源限制错误。
     * @throws CancellationError 当任务被取消时抛出取消错误。
     */
    public func parsedNavigation() throws -> ChapterModel.Navigation {
        typealias Item = ChapterModel.NavigationItem
        let ids = Set(book.outline.map(\.id))
        let grouped = Dictionary(grouping: book.outline) { item in item.parent.flatMap { ids.contains($0) ? $0 : nil } }
        func children(of parent: Int?, depth: Int) throws -> [Item] {
            try Task.checkCancellation()
            guard let entries = grouped[parent] else { return [] }
            guard depth < 96 else { throw KindleFailure.publicationResourceLimit }
            return try entries.map { entry in
                Item(title: entry.title, target: entry.location.map(Self.reference(to:)),
                     children: try children(of: entry.id, depth: depth + 1))
            }
        }
        return try .init(contents: children(of: nil, depth: 0))
    }

    /**
     * @brief 将 KF8 重组位置转换为带 `sourceByte` 定位信息的 `EBookReference`。
     *
     * @param location KF8 章节及字节位置。
     * @return 对应的统一电子书引用。
     */
    private static func reference(to location: KF8Publication.Location) -> EBookReference {
        EBookReference(path: String(location.section), sourceByte: location.byte)
    }

    /**
     * @brief 从固定版式书籍的 `RESC` 记录中提取各骨架章节的书脊属性集合（如跨页位置）。
     *
     * @param file 底层 Kindle 文件读取器。
     * @param sectionCount 当前出版物的骨架章节总数。
     * @return 章节索引到属性标记集合的映射；无 `RESC` 记录或解析失败时返回空字典。
     */
    private static func spreadProperties(from file: KindleFile, sectionCount: Int) -> [Int: Set<String>] {
        guard let record = try? file.fixedLayoutSpineRecord() else { return [:] }
        var xml = file.encoding.decode(Data(record.dropFirst(16))).replacingOccurrences(of: "\0", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        // RESC usually holds the package contents without the outer package tag.
        if xml.hasPrefix("<?xml"), let declaration = xml.range(of: "?>") {
            xml = xml[declaration.upperBound...].trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if !xml.hasPrefix("<package") {
            xml = "<package>" + xml + (xml.hasSuffix("</package>") ? "" : "</package>")
        }
        guard let package = try? EBookMarkup.read(Data(xml.utf8)),
              let spine = package.firstDescendant(where: { $0.name == "spine" }) else { return [:] }
        var result: [Int: Set<String>] = [:]
        for item in spine.children where item.name == "itemref" {
            guard let identifier = item.attributes["skelid"], let index = Int(identifier),
                  (0..<sectionCount).contains(index), result[index] == nil else { continue }
            result[index] = Set(item.attributes["properties"]?.split(whereSeparator: \.isWhitespace).map(String.init) ?? [])
        }
        return result
    }
}
