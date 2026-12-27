import Foundation
import struct GraphicsCore.RGBColor
/**
 * @file EBookCSSColor.swift
 * @brief 将 CSS 颜色解析结果桥接为保留原始传递函数的 GraphicsCore `RGBColor`。
 */

@_spi(Values) import CSS

/**
 * @brief 电子书排版层使用的 CSS 颜色解析与 GraphicsCore 色彩空间转换命名空间。
 *
 * 将颜色传递给 GraphicsCore 时保留源色彩空间的传递函数（如 sRGB、扩展 sRGB、线性 sRGB 与 Display P3）。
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
     * @brief 将 CSS 颜色字符串解析并转换为对应的 `RGBColor`。
     *
     * @param source 原始 CSS 颜色声明字符串。
     * @return 解析并构建成功时返回 `RGBColor`；无效或通道值无效时返回 `nil`。
     */
    static func resolve(_ source: String?) -> RGBColor? {
        CSSColorParser.resolve(source).flatMap(makeColor)
    }

    /**
     * @brief 根据解析出的通道分量与色彩空间构造 `RGBColor`。
     *
     * @param channels `CSSColorParser` 解析生成的四通道颜色值与色彩空间元数据。
     * @return 对应色彩空间的 `RGBColor`；若目标 `RGBColor.Space` 创建失败则返回 `nil`。
     */
    static func makeColor(_ channels: CSSColorParser.Channels) -> RGBColor? {
        let space: RGBColor.Space = switch channels.space {
        case .sRGB: .sRGB
        case .extendedSRGB: .extendedSRGB
        case .linearSRGB: .linearSRGB
        case .displayP3: .displayP3
        case .linearP3: .linearP3
        }
        return RGBColor(channels.rgba, in: space)
    }
}

extension RGBColor {
    // Reader's original monochrome palette used a 1.8 transfer curve.
    // Preserve its luminance when expressing these swatches in sRGB.
    init(grayGamma18 gray: Double, alpha: Double) {
        let linear = pow(gray, 1.8)
        self.init(gray: linear <= 0.0031308 ? 12.92 * linear : 1.055 * pow(linear, 1 / 2.4) - 0.055, alpha: alpha)
    }
}
