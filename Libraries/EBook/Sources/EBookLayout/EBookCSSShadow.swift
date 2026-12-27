import struct GraphicsCore.RGBColor
import struct GraphicsCore.Size2D
import struct GraphicsCore.Rect2D
/**
 * @file EBookCSSShadow.swift
 * @brief 实现 CSS `box-shadow` 声明的解析、几何裁切计算与高斯模糊渲染。
 */

import EBookStyles
import CoreGraphics
import Foundation

/**
 * @brief 已解析的单个 CSS 盒阴影绘制项，支持外阴影与 `inset` 内阴影。
 */
struct EBookBoxShadow {
    /**
     * @brief 单条 `box-shadow` 声明的语法解析结果。
     */
    private struct Declaration {
        /// @brief 水平阴影偏移量。
        let offsetX: EBookCSSMeasurement
        /// @brief 垂直阴影偏移量。
        let offsetY: EBookCSSMeasurement
        /// @brief 可选的模糊半径（须为非负长度）。
        let blur: EBookCSSMeasurement?
        /// @brief 可选的扩展半径（可正可负）。
        let spread: EBookCSSMeasurement?
        /// @brief 显式声明的阴影颜色；缺省或为 `currentcolor` 时为 `nil`。
        let color: RGBColor?
        /// @brief 是否为 `inset` 内阴影。
        let inset: Bool

        /**
         * @brief 从单条逗号分隔的 `box-shadow` 子声明初始化。
         *
         * @param source 单个阴影条目的 CSS 子串。
         * @return 语法不合法时返回 `nil`。
         */
        init?(_ source: Substring) {
            var lengths: [String] = []
            var color: RGBColor?
            var hasColor = false
            var inset = false
            var finishedLengths = false
            for word in EBookCSS.words(in: source) {
                let token = String(word).lowercased()
                if token == "inset", !inset {
                    inset = true
                } else if !hasColor, token == "currentcolor" || EBookCSSColor.resolve(token) != nil {
                    color = token == "currentcolor" ? nil : EBookCSSColor.resolve(token)
                    hasColor = true
                } else {
                    guard !finishedLengths, !token.contains("%"), lengths.count < 4 else { return nil }
                    lengths.append(token)
                    continue
                }
                finishedLengths = !lengths.isEmpty
            }
            guard lengths.count >= 2,
                  let x = EBookCSSMeasurement(lengths[0], allowsViewportUnits: true),
                  let y = EBookCSSMeasurement(lengths[1], allowsViewportUnits: true) else { return nil }
            let blur = lengths.count > 2
                ? EBookCSSMeasurement(lengths[2], nonnegative: true, allowsViewportUnits: true) : nil
            let spread = lengths.count > 3
                ? EBookCSSMeasurement(lengths[3], allowsViewportUnits: true) : nil
            guard lengths.count <= 2 || blur != nil, lengths.count <= 3 || spread != nil else { return nil }
            self.offsetX = x
            self.offsetY = y
            self.blur = blur
            self.spread = spread
            self.color = color
            self.inset = inset
        }
    }

    /**
     * @brief 解析完整的 `box-shadow` 属性值列表（最多支持 32 层阴影）。
     *
     * @param source 原始 `box-shadow` 声明字符串。
     * @return 解析成功的声明数组；关键字为 `none` 或全局关键字时返回空数组；语法无效或超限时返回 `nil`。
     */
    private static func declarations(_ source: String) -> [Declaration]? {
        guard source.utf8.count <= 16_384 else { return nil }
        if ["none", "initial", "inherit", "unset", "revert", "revert-layer"].contains(source.lowercased()) { return [] }
        let values = EBookCSS.components(source[...], separatedBy: ",")
        guard (1...32).contains(values.count) else { return nil }
        let valid = values.compactMap(Declaration.init)
        return valid.count == values.count ? valid : nil
    }

    /**
     * @brief 校验 `box-shadow` 属性值是否受支持。
     *
     * @param value 待校验的 CSS 声明字符串。
     * @return 语法有效且受支持时返回 `true`。
     */
    static func supports(_ value: String) -> Bool { declarations(value) != nil }

    /// @brief 当前阴影是否为内阴影。
    let inset: Bool
    /// @brief 阴影裁切区域的包围盒，用于可见性剔除。
    let bounds: Rect2D
    /// @brief 待填充或模糊绘制的阴影主体路径。
    private let shape: BookPath
    /// @brief 绘制阴影前施加的裁切路径（外阴影排除边框盒内部，内阴影限制在内边距盒内部）。
    private let clip: BookPath
    /// @brief 最终解析得到的阴影颜色。
    private let color: RGBColor
    /// @brief 模糊高斯标准差（等于模糊半径的一半）。
    private let deviation: Double

    /**
     * @brief 按元素几何与排版上下文将 `box-shadow` 声明解析为可绘制阴影列表。
     *
     * 按 CSS 绘制顺序（声明靠后的阴影在下层）逆序输出。
     *
     * @param value `box-shadow` 属性值；为 `nil` 时返回空数组。
     * @param border 元素的边框盒矩形。
     * @param insets 元素的边框厚度内缩量，用于确定内边距盒。
     * @param corners 元素的圆角半径定义。
     * @param em 当前字体 `em` 基准尺寸。
     * @param viewport 页面视口尺寸，用于解析视口相对单位。
     * @param currentColor 元素当前的 `currentcolor`；缺省时回退为不透明黑色。
     * @return 按从底层到顶层排列的可绘制阴影实例数组。
     */
    static func resolve(_ value: String?, border: Rect2D, insets: EBookBoxInsets, corners: EBookBoxCorners,
                        em: Double, viewport: Size2D, currentColor: RGBColor?) -> [Self] {
        guard let value, !border.isEmpty, let declarations = declarations(value) else { return [] }
        let padding = corners.insetGeometry(insets, in: border)
        let defaultColor = currentColor ?? RGBColor(gray: 0, alpha: 1)
        func resolve(_ length: EBookCSSMeasurement?) -> Double {
            let value = length?.resolve(relative: 0, em: em, viewport: viewport) ?? 0
            return min(32_768, max(-32_768, value))
        }
        return declarations.reversed().compactMap { declaration in
            let color = declaration.color ?? defaultColor
            guard color.alpha > 0 else { return nil }
            let offset = Size2D(width: resolve(declaration.offsetX), height: resolve(declaration.offsetY))
            let spread = resolve(declaration.spread)
            let sigma = resolve(declaration.blur) / 2
            let halo = ceil(4 * sigma)
            let shape: BookPath
            let clip: BookPath
            if declaration.inset {
                guard !padding.rect.isEmpty else { return nil }
                let hole = padding.corners.spreadPath(by: -spread, in: padding.rect, offset: offset)
                let source = BookPath(rect: padding.rect.insetBy(dx: -halo, dy: -halo), transform: nil)
                shape = source.subtracting(hole)
                clip = padding.corners.path(in: padding.rect)
            } else {
                shape = corners.spreadPath(by: spread, in: border, offset: offset)
                guard !shape.isEmpty else { return nil }
                let extent = shape.boundingBoxOfPath.insetBy(dx: -halo, dy: -halo)
                clip = BookPath(rect: extent, transform: nil).subtracting(corners.path(in: border))
            }
            guard !shape.isEmpty, !clip.isEmpty else { return nil }
            return Self(inset: declaration.inset, bounds: clip.boundingBoxOfPath, shape: shape, clip: clip, color: color, deviation: sigma)
        }
    }

    /**
     * @brief 将当前阴影绘制到图形上下文中。
     *
     * 当 `deviation == 0` 时直接矢量填充，否则调用离屏高斯模糊滤镜渲染。
     *
     * @param context 目标 Core Graphics 上下文。
     * @param limit 可选的离屏模糊位图像素预算上限。
     */
    func draw(in context: CGContext, limit: Int?) {
        let visible = bounds.intersection(context.bookClip)
        guard !visible.isEmpty, !visible.isInfinite else { return }
        context.saveGState()
        defer { context.restoreGState() }
        context.addPath(clip)
        context.clip()
        if deviation == 0 {
            context.setFillColor(color)
            context.addPath(shape)
            context.fillPath()
        } else {
            let halo = ceil(4 * deviation)
            let region = visible.insetBy(dx: -halo, dy: -halo)
            EBookSVGFilters.drawBlurredShape(shape, color: color, deviation: deviation,
                                                 in: context, region: region, limit: limit)
        }
    }
}
