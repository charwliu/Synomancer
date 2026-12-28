/**
 * @file LayoutPublication.swift
 * @brief 定义排版层使用的出版物资源限额与出版物数据访问协议。
 */

import PublicationCore
import EBookStyles
import Foundation

/**
 * @brief 排版阶段加载外部或内联资源时使用的字节上限配置。
 */
public enum LayoutResourceLimit {
    /// @brief 单次资源读取允许的最大字节数（48 MiB）。
    public static let bytes = 48 * 1024 * 1024
}

/**
 * @brief 供排版与章节解析共享同一套资源访问策略的出版物协议。
 *
 * 继承自 `ChapterResources`，提供书脊目录、语言与阅读方向元数据、
 * 图像/字体字节读取以及章节加载接口。
 */
public protocol LayoutPublication: ChapterResources {
    /// @brief 出版物的书脊章节条目列表。
    var spine: [ChapterModel.SpineItem] { get }
    /// @brief 出版物主语言标识（BCP 47）；未声明时为 `nil`。
    var language: String? { get }
    /// @brief 出版物声明的阅读方向（如 `"ltr"`、`"rtl"`）；未声明时为 `nil`。
    var readingDirection: String? { get }
    /// @brief 出版物声明的封面文档与图像引用。
    var coverReferences: [EBookReference] { get }

    /**
     * @brief 判断指定资源引用是否指向 SVG 图像。
     *
     * @param reference 待检测的电子书资源引用。
     * @return 若资源为 SVG 图像则返回 `true`，否则返回 `false`。
     */
    func isSVGImage(_ reference: EBookReference) -> Bool

    /**
     * @brief 读取指定资源引用的原始字节数据。
     *
     * @param reference 目标资源引用。
     * @param limit 允许读取的最大字节数上限。
     * @return 资源字节数据；资源不存在时返回 `nil`。
     * @throws 读取失败或超过大小限制时抛出错误。
     */
    func data(for reference: EBookReference, limit: Int) throws -> Data?

    /**
     * @brief 读取指定字体资源引用的字节数据。
     *
     * @param reference 目标字体资源引用。
     * @param limit 允许读取的最大字节数上限。
     * @return 字体字节数据；字体不存在或不可用时返回 `nil`。
     * @throws 读取失败或超过大小限制时抛出错误。
     */
    func fontData(for reference: EBookReference, limit: Int) throws -> Data?

    /**
     * @brief 按书脊索引解析并返回对应的章节模型。
     *
     * @param index 章节在 `spine` 中的零基索引。
     * @return 解析完成的章节模型。
     * @throws 章节加载或解析失败时抛出错误。
     */
    func chapter(at index: Int) throws -> EBookChapter

    /// @brief 该出版物对应的章节样式支持类型。
    var chapterStyles: any ChapterStyleSupport.Type { get }

    /**
     * @brief 检测兼容旧版整页图片章节中的页面图像元素索引路径。
     *
     * @param chapter 待检测的章节模型。
     * @param css 已解析的章节样式表。
     * @return 匹配到旧版整页图像时返回其元素路径索引；否则返回 `nil`。
     */
    func legacyPageImage(in chapter: EBookChapter, css: EBookCSS) -> [Int]?
}

public extension LayoutPublication {
    var coverReferences: [EBookReference] { [] }

    /**
     * @brief 默认实现：不启用旧版整页图像检测，恒返回 `nil`。
     *
     * @param chapter 待检测的章节模型。
     * @param css 已解析的章节样式表。
     * @return 恒返回 `nil`。
     */
    func legacyPageImage(in chapter: EBookChapter, css: EBookCSS) -> [Int]? { nil }

    /**
     * @brief 读取图像资源的字节数据，优先返回内联图像数据。
     *
     * @param reference 目标图像资源引用。
     * @param limit 允许读取的最大字节数，默认为 `LayoutResourceLimit.bytes`。
     * @return 图像原始字节数据；未找到时返回 `nil`。
     * @throws 内联图像超出 `limit` 时抛出 `PublicationReadError.resourceLimit`，或透传 `data(for:limit:)` 的错误。
     */
    func imageData(for reference: EBookReference, limit: Int = LayoutResourceLimit.bytes) throws -> Data? {
        guard let image = reference.inlineImage else { return try data(for: reference, limit: limit) }
        guard image.bytes.count <= limit else { throw PublicationReadError.resourceLimit }
        return image.bytes
    }
}

/**
 * @brief 支持跨章节流式排版的出版物协议。
 *
 * 仅在支持跨章节组合排版时提供按打开会话维护的章节起始信息与已解码图像缓存。
 */
public protocol ChapterFlowPublication: LayoutPublication {
    /// @brief 跨章节共享的章节起始位置缓存。
    var chapterOpenings: EBookChapterOpenings { get }
    /// @brief 跨章节共享的已解码图像缓存。
    var decodedImages: EBookDecodedImages { get }
}
