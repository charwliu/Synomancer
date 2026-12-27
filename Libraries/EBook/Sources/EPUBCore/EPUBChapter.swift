/**
 * @file EPUBChapter.swift
 * @brief 提供从 EPUB 归档中解析单个书脊章节（位图页、SVG 或 XHTML/HTML）的扩展方法。
 */

import Foundation
import GraphicsCore
import EBookStyles
import PublicationCore

extension EPUBArchive {
    /**
     * @brief 从当前 EPUB 归档中读取并解析指定书脊章节，生成可用于排版的 `EBookChapter`。
     *
     * 对非 SVG 图像直接构造纯图像章节；对 SVG 校验根节点名称与命名空间；对标记文档则应用样式表并绑定按需重新加载原始标记的 CFI 源文本加载器，最后可选写入章节解析缓存。
     *
     * @param index 章节在书脊中的零基索引。
     * @param resource 章节对应的资源描述（含归档引用与媒体类型）。
     * @param steps 指向该书脊项的 EPUB 包级 CFI 步骤序列。
     * @param language 出版物声明的默认语言标签，可为 `nil`。
     * @param fixed 是否按固定版式标记解析。
     * @param fixedPageSize 固定版式声明的页面尺寸，可为 `nil`。
     * @param publication 用于解析外部样式表与其他附属资源的章节资源提供者。
     * @param support 章节样式计算支持类型。
     * @param cache 可选的已解析章节缓存；非空时在解析完成后插入结果，默认为 `nil`。
     * @return 解析完成的 `EBookChapter` 实例。
     * @throws `PublicationReadError.invalidPackage` 当章节引用缺失、资源不存在或 SVG 根节点不合法时抛出。
     * @throws 归档读取、标记解析或任务取消错误。
     */
    public func parseChapter(at index: Int, resource: ChapterModel.Resource, steps: [EPUBCFI.Step],
                             language: String?, fixed: Bool, fixedPageSize: Size2D?,
                             publication: any ChapterResources, support: any ChapterStyleSupport.Type,
                             cache: EBookParsedChapters? = nil) throws -> EBookChapter {
        try Task.checkCancellation()
        guard let reference = resource.reference, let data = try data(for: reference.path) else {
            throw PublicationReadError.invalidPackage
        }
        var builder = EBookChapterBuilder(support: support, reference: reference)
        let mediaType = resource.mediaType
        if mediaType.hasPrefix("image/"), mediaType != "image/svg+xml" {
            return builder.finish(spineIndex: index, packageSteps: steps, imagePage: reference)
        }
        let root = try EBookMarkup.readChapter(data, mediaType: mediaType)
        if mediaType == "image/svg+xml",
           root.name != "svg" || (root.namespace != nil && root.namespace != EBookMarkup.svgNamespace) {
            throw PublicationReadError.invalidPackage
        }
        try builder.read(root, publicationLanguage: language, fixedMarkup: fixed,
                         stylesheetPublication: publication, fixedPageSize: fixedPageSize)
        // Capture only the archive so the cache never retains its owning publication.
        let source = EPUBCFI.SourceText.Loader {
            guard let bytes = try self.data(for: reference.path) else { throw PublicationReadError.invalidPackage }
            return try EPUBCFI.SourceText(EBookMarkup.readChapter(bytes, mediaType: mediaType))
        }
        let chapter = builder.finish(spineIndex: index, packageSteps: steps, imagePage: nil,
                                     fixedMarkup: fixed, fixedPageSize: fixedPageSize, cfiSource: source)
        try Task.checkCancellation()
        cache?.insert(chapter, sourceBytes: data.count)
        return chapter
    }
}
