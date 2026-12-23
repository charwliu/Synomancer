/**
 * @file CoreTextFonts.swift
 * @brief 定义基于 CoreText 的字体注册表、字形提取器协议及公共工厂入口。
 */

import CoreText
import GraphicsCore

/**
 * @brief 基于 CoreText 的字体注册表协议，扩展 `FontProvider` 以支持原生 `CTFont` 标识与字形提取。
 */
public protocol CoreTextFontRegistry: FontProvider {
    /**
     * @brief 为给定的原生 `CTFont` 分配或查询所属注册表作用域内的 `FontID`。
     *
     * @param actualFont 实际的 CoreText 字体实例。
     * @return 对应于该字体的唯一 `FontID`。
     * @throws 字号或字体度量无效时抛出 `FontError.invalidResource`，变换矩阵含非有限值时抛出 `GraphicsValueError.nonFinite`。
     */
    func identify(_ actualFont: CTFont) throws -> FontID

    /**
     * @brief 创建一个绑定到当前字体注册表的字形提取器。
     *
     * @return 可用于文本塑形与 `CTLine` 字形提取的 `CoreTextGlyphExtractor` 实例。
     */
    func makeExtractor() -> any CoreTextGlyphExtractor
}

/**
 * @brief CoreText 文本塑形与字形提取协议。
 */
public protocol CoreTextGlyphExtractor {
    /**
     * @brief 从已排版的 `CTLine` 中提取字形运行、字形簇及光标位置快照。
     *
     * @param line 待提取的 CoreText 文本行对象。
     * @param lineToUser 从 CoreText 行坐标系映射到用户坐标系的二维仿射变换。
     * @param source 源文本索引映射表，用于将 UTF-16 索引转换至目标索引单位。
     * @param unit 输出文本范围所使用的索引单位。
     * @return 包含完整字形布局与冻结字体集合的 `TextSnapshot`。
     * @throws 当索引越界、缺失字形、变换非法或任务被取消时抛出相应错误。
     */
    func extract(_ line: CTLine, lineToUser: Affine2D, source: TextIndexMap,
        unit: TextIndexUnit) throws -> TextSnapshot

    /**
     * @brief 按指定字体请求对输入文本范围执行 CoreText 塑形并生成文本快照。
     *
     * @param input 待塑形的文本范围。
     * @param request 包含字体族、字号、样式、特性与书写方向的字体请求。
     * @return 塑形后的 `TextSnapshot`。
     * @throws 当字体解析失败、缺失字形、索引无效或任务被取消时抛出相应错误。
     */
    func shape(_ input: TextRange, request: FontRequest) throws -> TextSnapshot
}

/**
 * @brief CoreText 字体子系统的公共工厂命名空间。
 */
public enum CoreTextFonts {
    /**
     * @brief 创建一个新的独立 CoreText 字体注册表实例。
     *
     * @return 拥有独立作用域令牌的 `CoreTextFontRegistry` 实例。
     */
    public static func makeRegistry() -> any CoreTextFontRegistry { Registry() }
}
