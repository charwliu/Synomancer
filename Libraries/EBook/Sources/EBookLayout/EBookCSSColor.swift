/**
 * @file EBookCSSColor.swift
 * @brief 将 CSS 颜色解析结果桥接为保留原始传递函数的 Core Graphics `CGColor`。
 */

@_spi(Values) import CSS
import CoreGraphics

/**
 * @brief 电子书排版层使用的 CSS 颜色解析与 Core Graphics 色彩空间转换命名空间。
 *
 * 将颜色传递给 Core Graphics 时保留源色彩空间的传递函数（如 sRGB、扩展 sRGB、线性 sRGB 与 Display P3）。
 */
enum EBookCSSColor {
    /// @brief 感知色彩空间中的解析颜色类型别名（用于渐变插值等运算）。
    typealias Perceptual = CSSColorParser.Perceptual

    /**
     * @brief 判断 CSS 颜色字符串是否为 `currentColor` 关键字。
     *
     * @param source 原始 CSS 颜色声明字符串。
     * @return 为 `currentColor`（忽略大小写）时返回 `true`，否则返回 `false`。
     */
    static func isCurrent(_ source: String?) -> Bool { CSSColorParser.isCurrent(source) }

    /**
     * @brief 将 CSS 颜色字符串解析为感知色彩空间表示。
     *
     * @param source 原始 CSS 颜色声明字符串。
     * @return 解析成功时返回 `Perceptual` 值；语法无效时返回 `nil`。
     */
    static func perceptual(_ source: String) -> Perceptual? { CSSColorParser.perceptual(source) }

    /**
     * @brief 将 CSS 颜色字符串解析并转换为对应的 `CGColor`。
     *
     * @param source 原始 CSS 颜色声明字符串。
     * @return 解析并构建成功时返回 `CGColor`；无效或无法创建色彩空间时返回 `nil`。
     */
    static func resolve(_ source: String?) -> CGColor? {
        CSSColorParser.resolve(source).flatMap(makeColor)
    }

    /**
     * @brief 根据解析出的通道分量与色彩空间构造 `CGColor`。
     *
     * @param channels `CSSColorParser` 解析生成的四通道颜色值与色彩空间元数据。
     * @return 对应色彩空间的 `CGColor`；若目标 `CGColorSpace` 创建失败则返回 `nil`。
     */
    static func makeColor(_ channels: CSSColorParser.Channels) -> CGColor? {
        let c = channels.rgba
        let name: CFString
        switch channels.space {
        case .sRGB: return CGColor(srgbRed: c.x, green: c.y, blue: c.z, alpha: c.w)
        case .extendedSRGB: name = CGColorSpace.extendedSRGB
        case .linearSRGB: name = CGColorSpace.extendedLinearSRGB
        case .displayP3: name = CGColorSpace.extendedDisplayP3
        case .linearP3: name = CGColorSpace.extendedLinearDisplayP3
        }
        guard let space = CGColorSpace(name: name) else { return nil }
        return CGColor(colorSpace: space, components: [c.x, c.y, c.z, c.w])
    }
}
