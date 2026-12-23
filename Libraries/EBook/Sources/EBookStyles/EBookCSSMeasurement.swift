/**
 * @file EBookCSSMeasurement.swift
 * @brief 封装基于共享 `CSSNumeric` 的 CSS 度量值解析与视口/字体单位求值接口。
 */

@_spi(Values) import CSS
import Foundation

/**
 * @brief 面向电子书样式与排版层的 CSS 数值表达式封装。
 *
 * 在由底层 `CSS` 包统一维护表达式解析的同时，保持既有阅读器的标量与视口尺寸求值 API。
 */
public struct EBookCSSMeasurement {
    /**
     * @brief 支持解析的 CSS 数值维度类型。
     */
    public enum Dimension {
        /// @brief 长度维度（如 `px`、`em`、`rem`、`vw`、`vh` 等）。
        case length
        /// @brief 角度维度（如 `deg`、`rad`、`grad`、`turn`）。
        case angle
        /// @brief 无单位纯数值。
        case number
        /// @brief 百分比数值。
        case percentage
    }

    /// @brief 底层 `CSS` 包解析生成的数值表达式。
    private let expression: CSSNumeric

    /**
     * @brief 按指定维度和约束解析 CSS 数值或 `calc()` 表达式。
     *
     * @param source 原始 CSS 数值字符串。
     * @param dimension 期望解析的数值维度，默认为 `.length`。
     * @param nonnegative 是否限制结果必须为非负数，默认为 `false`。
     * @param allowsViewportUnits 是否允许使用视口相对单位（如 `vw`、`vh`），默认为 `false`。
     */
    public init?(_ source: String, dimension: Dimension = .length, nonnegative: Bool = false,
                 allowsViewportUnits: Bool = false) {
        let kind: CSSNumeric.Dimension = switch dimension {
        case .length: .length
        case .angle: .angle
        case .number: .number
        case .percentage: .percentage
        }
        guard let expression = CSSNumeric(source, dimension: kind, nonnegative: nonnegative,
                                          allowsViewportUnits: allowsViewportUnits, allowsFontMetrics: false)
        else { return nil }
        self.expression = expression
    }

    /**
     * @brief 解析无单位数字或百分比并换算为归一化标量（`100%` 对应 `1.0`）。
     *
     * @param source 原始 CSS 数值或百分比字符串。
     * @param nonnegative 是否拒绝负值，默认为 `false`。
     * @return 解析得到的 `CGFloat` 标量；语法非法或违反非负约束时返回 `nil`。
     */
    public static func numberOrPercentage(_ source: String, nonnegative: Bool = false) -> CGFloat? {
        CSSNumeric.numberOrPercentage(source, nonnegative: nonnegative).map { CGFloat($0) }
    }

    /**
     * @brief 根据参考基数、字号和视口尺寸求解 CSS 数值表达式。
     *
     * @param relative 百分比计算所依赖的参考基数。
     * @param em 当前元素字号（对应 `1em`）。
     * @param rem 根元素字号（对应 `1rem`），默认为 `16`。
     * @param viewport 可选视口逻辑尺寸，用于求值 `vw`/`vh` 等单位。
     * @return 长度按逻辑单位返回，角度以弧度返回，百分比按 `relative` 换算，纯数值保持无单位。
     */
    public func resolve(relative: CGFloat, em: CGFloat, rem: CGFloat = 16, viewport: CGSize? = nil) -> CGFloat {
        expression.resolve(relative: relative, em: em, rem: rem,
                           viewport: viewport.map { .init(width: $0.width, height: $0.height) })
    }
}
