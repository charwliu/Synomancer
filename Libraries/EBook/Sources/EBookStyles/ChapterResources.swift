/**
 * @file ChapterResources.swift
 * @brief 定义章节解析所需的外部样式资源访问、KF8/字节位置映射以及宿主图形样式能力协议。
 */

import Foundation
import GraphicsCore
import PublicationCore

/**
 * @brief 为章节解析提供外部样式表解析与读取能力的出版物资源协议。
 */
public protocol ChapterResources: Sendable {
    /// @brief 可选的跨章节共享外部 CSS 规则缓存；默认实现返回 `nil`。
    var externalStyleCache: EBookCSS.RuleCache? { get }

    /**
     * @brief 将样式链接相对于来源文档路径解析为规范化的资源引用。
     *
     * @param href 样式表链接字符串（如 `<link href>` 或 `@import` 目标）。
     * @param source 发起引用的当前文档或样式表路径。
     * @return 解析成功的资源引用；路径非法或无法解析时返回 `nil`。
     */
    func styleResource(_ href: String, from source: String) -> EBookReference?

    /**
     * @brief 读取指定资源引用对应的样式表文本内容。
     *
     * @param reference 目标样式表资源引用。
     * @param limit 允许读取的最大字节数上限。
     * @return 样式表文本字符串；资源不存在时返回 `nil`。
     * @throws 当底层存储读取失败或超出格式限制时抛出错误。
     */
    func stylesheet(for reference: EBookReference, limit: Int) throws -> String?
}

public extension ChapterResources {
    /// @brief 默认不提供外部 CSS 规则缓存，返回 `nil`。
    var externalStyleCache: EBookCSS.RuleCache? { nil }
}

/**
 * @brief 为 KF8 片段重组文本提供源码片段提取与双向字节定位转换的协议。
 */
public protocol FragmentSource: Sendable {
    /// @brief 当前章节对应的书脊唯一标识。
    var spineID: String { get }
    /// @brief 章节内首个片段在重组字节流中的起始字节偏移；无片段时为 `nil`。
    var firstFragmentByte: Int? { get }

    /**
     * @brief 从重组文本流的指定字节偏移处提取对应的原始片段标记字符串。
     *
     * @param offset 重组字节流中的起始偏移。
     * @return 对应的片段标记文本；无匹配片段时返回 `nil`。
     */
    func fragmentMarkup(from offset: Int) -> String?

    /**
     * @brief 将重组字节流中的位置映射回 KF8 原始文本流与骨架/片段定位点。
     *
     * @param byte 重组字节流中的字节偏移。
     * @param affinity 边界归属亲和方向（前向或后向）。
     * @return 对应的 `KF8SourcePoint`；无法映射时返回 `nil`。
     */
    func source(at byte: Int, affinity: TextAffinity) -> KF8SourcePoint?

    /**
     * @brief 将 KF8 原始源码定位点反映射回重组字节流中的字节偏移。
     *
     * @param point KF8 原始源码定位点。
     * @param affinity 边界归属亲和方向。
     * @return 对应的重组流字节偏移；无法映射时返回 `nil`。
     */
    func reconstructedByte(at point: KF8SourcePoint, affinity: TextAffinity) -> Int?
}

/**
 * @brief 提供文档结构定位点（`EBookPoint`）与源码字节偏移之间双向转换的协议。
 */
public protocol ByteSource: Sendable {
    /**
     * @brief 将文档结构定位点转换为源码字节偏移。
     *
     * @param point 文档 DOM 路径与字符偏移组成的定位点。
     * @param affinity 边界归属亲和方向。
     * @return 对应的源码字节偏移；无法映射时返回 `nil`。
     */
    func byte(at point: EBookPoint, affinity: TextAffinity) -> Int?

    /**
     * @brief 将源码字节偏移转换为文档结构定位点。
     *
     * @param byte 源码字节偏移。
     * @param affinity 边界归属亲和方向。
     * @return 对应的 `EBookPoint`；无法映射时返回 `nil`。
     */
    func point(at byte: Int, affinity: TextAffinity) -> EBookPoint?
}

/**
 * @brief 描述宿主渲染端支持的图形与扩展 CSS 能力集合的协议。
 *
 * 章节解析阶段在整个章节生命周期内保留宿主支持的图形样式词汇表，
 * 用以过滤、校验与展开扩展属性、视口尺寸及嵌入对象探针。
 */
public protocol ChapterStyleSupport: Sendable {
    /// @brief 当数学公式缺少可读替代文本时使用的默认公式占位标签。
    static var formulaLabel: String { get }
    /// @brief 除基础排版属性外，宿主额外保留并识别的 CSS 属性名集合。
    static var additionalProperties: Set<String> { get }

    /**
     * @brief 推导固定版式章节或嵌入 SVG 的固有视口尺寸。
     *
     * @param chapter 当前章节模型。
     * @param embeddedSVG 指示目标是否为嵌入的 SVG 片段而非整页固定版式文档。
     * @return 解析得到的逻辑视口尺寸；未声明有效视口时返回 `nil`。
     */
    static func viewport(_ chapter: EBookChapter, embeddedSVG: Bool) -> Size2D?

    /**
     * @brief 为 `<object>` 等外部嵌入资源构造判断其是否为图像的探针闭包。
     *
     * @param publication 当前出版物的章节资源提供方。
     * @return 接收 `EBookReference` 并返回是否为图像资源的闭包；不支持探测时返回 `nil`。
     */
    static func objectImageProbe(_ publication: any ChapterResources) -> ((EBookReference) -> Bool)?

    /**
     * @brief 检查 CSS 路径或形状尺寸表达式是否受宿主支持。
     *
     * @param value CSS 属性值字符串。
     * @return 支持返回 `true`，否则返回 `false`。
     */
    static func supportsPathSize(_ value: String) -> Bool

    /**
     * @brief 检查 CSS 矢量路径表达式是否受宿主支持。
     *
     * @param value CSS 属性值字符串。
     * @return 支持返回 `true`，否则返回 `false`。
     */
    static func supportsPath(_ value: String) -> Bool

    /**
     * @brief 检查 SVG/CSS `paint-order` 绘制顺序声明是否受宿主支持。
     *
     * @param value CSS `paint-order` 属性值。
     * @return 支持返回 `true`，否则返回 `false`。
     */
    static func supportsPaintOrder(_ value: String) -> Bool

    /**
     * @brief 检查 CSS `pointer-events` 值是否受宿主支持。
     *
     * @param value CSS `pointer-events` 属性值。
     * @return 支持返回 `true`，否则返回 `false`。
     */
    static func supportsPointerEvents(_ value: String) -> Bool

    /**
     * @brief 检查对象适配或定位属性（如 `object-fit`、`object-position`）的值是否受支持。
     *
     * @param value CSS 属性值字符串。
     * @param property 对应的 CSS 属性名。
     * @return 支持返回 `true`，否则返回 `false`。
     */
    static func supportsObjectPlacement(_ value: String, property: String) -> Bool

    /**
     * @brief 检查阴影声明（如 `box-shadow` 或 `text-shadow`）是否受宿主支持。
     *
     * @param value CSS 阴影属性值。
     * @return 支持返回 `true`，否则返回 `false`。
     */
    static func supportsShadow(_ value: String) -> Bool

    /**
     * @brief 检查指定背景相关 CSS 属性与值组合是否受宿主支持。
     *
     * @param property 背景相关 CSS 属性名。
     * @param value 对应的 CSS 属性值。
     * @return 支持返回 `true`，否则返回 `false`。
     */
    static func supportsBackground(_ property: String, _ value: String) -> Bool

    /**
     * @brief 检查图像采样或渲染模式属性（如 `image-rendering`）是否受宿主支持。
     *
     * @param value CSS 属性值字符串。
     * @return 支持返回 `true`，否则返回 `false`。
     */
    static func supportsSampling(_ value: String) -> Bool

    /**
     * @brief 校验并规范化 CSS 裁切属性值（如 `clip` / `clip-path`）。
     *
     * @param value 原始 CSS 裁切属性值。
     * @return 规范化后的受支持裁切值；不支持或非法时返回 `nil`。
     */
    static func clipValue(_ value: String) -> String?

    /**
     * @brief 判断指定 CSS 属性名是否需要交由宿主展开的简写属性。
     *
     * @param property 小写 CSS 属性名。
     * @return 若为宿主负责展开的简写属性则返回 `true`。
     */
    static func isShorthand(_ property: String) -> Bool

    /**
     * @brief 判断指定 CSS 属性名是否属于 Flexbox 布局属性。
     *
     * @param property 小写 CSS 属性名。
     * @return 若属于 Flex 属性则返回 `true`。
     */
    static func isFlexProperty(_ property: String) -> Bool

    /**
     * @brief 将受支持的简写 CSS 属性展开为长属性键值映射。
     *
     * @param property 简写属性名。
     * @param value 简写属性原始值。
     * @param pending 是否处于待定/回退声明解析阶段。
     * @return 展开后的属性名到属性值的字典；无法展开时返回空字典。
     */
    static func expand(_ property: String, value: String, pending: Bool) -> [String: String]
}
