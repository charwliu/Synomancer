/**
 * @file EBookCSSBox.swift
 * @brief 实现 CSS 盒模型四边内缩量、圆角半径几何以及多样式边框解析与路径绘制。
 */

import EBookStyles
import CoreGraphics
import Foundation

/**
 * @brief 描述矩形四条边（上、右、下、左）的内缩或边距尺寸。
 */
struct EBookBoxInsets {
    /// @brief 顶部边内缩量。
    var top: CGFloat = 0
    /// @brief 右侧边内缩量。
    var right: CGFloat = 0
    /// @brief 底部边内缩量。
    var bottom: CGFloat = 0
    /// @brief 左侧边内缩量。
    var left: CGFloat = 0

    /**
     * @brief 将当前四边内缩量应用到给定矩形，宽高不小于 `0`。
     *
     * @param rect 原始外部矩形。
     * @return 内缩后的矩形。
     */
    func inset(_ rect: CGRect) -> CGRect {
        CGRect(x: rect.minX + left, y: rect.minY + top,
               width: max(0, rect.width - left - right), height: max(0, rect.height - top - bottom))
    }

    /**
     * @brief 按给定比例缩放四个方向的内缩量。
     *
     * @param factor 缩放系数。
     * @return 缩放后的内缩量实例。
     */
    func scaled(by factor: CGFloat) -> Self {
        Self(top: top * factor, right: right * factor, bottom: bottom * factor, left: left * factor)
    }
}

/**
 * @brief 表示 CSS 盒子的四个椭圆圆角半径（顺时针顺序：左上、右上、右下、左下）。
 *
 * 自动遵循 CSS Backgrounds 规范在相邻半径之和超过边长时执行等比缩放，
 * 并支持内缩圆角、阴影扩展圆角以及 `CGPath` 轮廓生成。
 */
struct EBookBoxCorners {
    /// @brief 四个角落对应的 `border-*-radius` 长写 CSS 属性名（顺时针排列）。
    private static let names = ["border-top-left-radius", "border-top-right-radius", "border-bottom-right-radius", "border-bottom-left-radius"]
    /// @brief 排版层需识别的所有圆角相关 CSS 属性集合（含简写与四角长写）。
    static let properties = Set(names + ["border-radius"])

    /// @brief 四个角经边界约束缩放后的水平半轴长度数组。
    private let horizontal: [CGFloat]
    /// @brief 四个角经边界约束缩放后的垂直半轴长度数组。
    private let vertical: [CGFloat]

    /**
     * @brief 根据四角水平/垂直半径与目标盒尺寸初始化圆角几何，并自动防止相邻圆角重叠。
     *
     * @param horizontal 四个角的水平半轴长度（左上、右上、右下、左下）。
     * @param vertical 四个角的垂直半轴长度（左上、右上、右下、左下）。
     * @param size 所属矩形的宽高尺寸。
     */
    init(horizontal: [CGFloat], vertical: [CGFloat], size: CGSize) {
        let sides = [(size.width, horizontal[0] + horizontal[1]), (size.width, horizontal[3] + horizontal[2]),
                     (size.height, vertical[0] + vertical[3]), (size.height, vertical[1] + vertical[2])]
        let factor = sides.reduce(CGFloat(1)) { $1.1 > 0 ? min($0, $1.0 / $1.1) : $0 }
        self.horizontal = horizontal.map { $0 * factor }
        self.vertical = vertical.map { $0 * factor }
    }

    /**
     * @brief 从元素的 CSS 样式字典解析四个角的圆角半径。
     *
     * @param style 元素的 CSS 属性字典。
     * @param size 目标参考盒尺寸（用于解析百分比半径）。
     * @param coordinates 长度与视口单位解析上下文。
     */
    init(style: [String: String], size: CGSize, coordinates: EBookClipCoordinates) {
        let radii = Self.names.map { name -> (CGFloat, CGFloat) in
            let values = EBookCSS.words(in: (style[name] ?? "")[...])
            let lengths = values.compactMap { EBookCSSMeasurement(String($0), nonnegative: true, allowsViewportUnits: true) }
            guard lengths.count == values.count, (1...2).contains(lengths.count) else { return (0, 0) }
            return (coordinates.length(lengths[0], relative: size.width), coordinates.length(lengths.last!, relative: size.height))
        }
        self.init(horizontal: radii.map { $0.0 }, vertical: radii.map { $0.1 }, size: size)
    }

    /// @brief 是否至少存在一个水平与垂直半轴均大于 `0` 的有效圆角。
    var isRounded: Bool { zip(horizontal, vertical).contains { $0.0 > 0 && $0.1 > 0 } }

    /**
     * @brief 按 CSS 四值简写规则将 1~4 个值展开为 `[top, right, bottom, left]`（或四角顺时针）数组。
     *
     * @param values 包含 1 至 4 个元素的输入数组。
     * @return 展开后的四元素数组。
     */
    static func expand<T>(_ values: [T]) -> [T] {
        let second = values.count > 1 ? values[1] : values[0]
        return [values[0], second, values.count > 2 ? values[2] : values[0], values.count > 3 ? values[3] : second]
    }

    /**
     * @brief 将 `border-radius` 简写值（支持可选的 `/` 区分水平与垂直半径）展开为四角长写声明字典。
     *
     * @param value `border-radius` 声明值字符串。
     * @return 展开后的四角长写属性映射；语法非法时返回空字典。
     */
    static func declarations(_ value: String) -> [String: String] {
        let normalized = value.lowercased()
        if normalized.contains("var(") || ["inherit", "initial", "unset", "revert", "revert-layer"].contains(normalized) {
            return Dictionary(uniqueKeysWithValues: names.map { ($0, value) })
        }
        let axes = EBookCSS.components(value[...], separatedBy: "/")
        guard (1...2).contains(axes.count) else { return [:] }
        func list(_ axis: Substring) -> [Substring]? {
            let values = EBookCSS.words(in: axis)
            guard (1...4).contains(values.count), values.allSatisfy({
                EBookCSSMeasurement(String($0), nonnegative: true, allowsViewportUnits: true) != nil
            }) else { return nil }
            return expand(values)
        }
        guard let horizontal = list(axes[0]), let vertical = list(axes.last!) else { return [:] }
        return Dictionary(uniqueKeysWithValues: names.indices.map { (names[$0], "\(horizontal[$0]) \(vertical[$0])") })
    }

    /**
     * @brief 计算矩形按指定边厚内缩后的圆角轮廓路径。
     *
     * @param insets 四边内缩量。
     * @param rect 原始外部矩形。
     * @return 内缩后的圆角矩形 `CGPath`。
     */
    func inset(_ insets: EBookBoxInsets, in rect: CGRect) -> CGPath {
        let inner = insetGeometry(insets, in: rect)
        return inner.corners.path(in: inner.rect)
    }

    /**
     * @brief 计算矩形按指定边厚内缩后的内部矩形与对应缩减后的圆角定义。
     *
     * @param insets 四边内缩量。
     * @param rect 原始外部矩形。
     * @return 元组 `(rect, corners)`，分别为内缩后的矩形与缩减半径后的圆角结构。
     */
    func insetGeometry(_ insets: EBookBoxInsets, in rect: CGRect) -> (rect: CGRect, corners: Self) {
        let inner = insets.inset(rect)
        let fromX = [insets.left, insets.right, insets.right, insets.left]
        let fromY = [insets.top, insets.top, insets.bottom, insets.bottom]
        let reduced = Self(horizontal: zip(horizontal, fromX).map { max(0, $0.0 - $0.1) },
                           vertical: zip(vertical, fromY).map { max(0, $0.0 - $0.1) }, size: inner.size)
        return (inner, reduced)
    }

    /**
     * @brief 按 CSS `box-shadow` 扩展距离规范生成扩展或收缩并平移后的圆角路径。
     *
     * 当外扩距离大于原圆角半径时，按规范使用三次多项式过渡以保持锐角与小圆角的平滑连续性。
     *
     * @param distance 阴影扩展距离（正值向外扩张，负值向内收缩）。
     * @param rect 参考基准矩形。
     * @param offset 路径平移偏移量。
     * @return 计算生成的阴影形状 `CGPath`。
     */
    func spreadPath(by distance: CGFloat, in rect: CGRect, offset: CGSize) -> CGPath {
        let spread = EBookBoxInsets(top: -distance, right: -distance, bottom: -distance, left: -distance)
        let bounds = spread.inset(rect).offsetBy(dx: offset.width, dy: offset.height)
        func adjusted(_ radius: CGFloat) -> CGFloat {
            if distance > 0, radius < distance {
                let ratio = radius / distance - 1
                return radius + distance * (1 + ratio * ratio * ratio)
            }
            return max(0, radius + distance)
        }
        return Self(horizontal: horizontal.map(adjusted), vertical: vertical.map(adjusted), size: bounds.size).path(in: bounds)
    }

    /**
     * @brief 按顺时针顺序返回矩形的四个顶点坐标（左上、右上、右下、左下）。
     *
     * @param rect 目标矩形。
     * @return 包含 4 个顶点坐标的数组。
     */
    static func vertices(of rect: CGRect) -> [CGPoint] {
        [CGPoint(x: rect.minX, y: rect.minY), CGPoint(x: rect.maxX, y: rect.minY),
         CGPoint(x: rect.maxX, y: rect.maxY), CGPoint(x: rect.minX, y: rect.maxY)]
    }

    /**
     * @brief 返回四个圆角椭圆在给定矩形中的圆心坐标（无圆角时退化为对应矩形顶点）。
     *
     * @param rect 目标矩形。
     * @return 顺时针排列的 4 个圆心坐标数组。
     */
    func centers(in rect: CGRect) -> [CGPoint] {
        Self.vertices(of: rect).enumerated().map { index, point in
            let x = horizontal[index], y = vertical[index]
            guard x > 0, y > 0 else { return point }
            return CGPoint(x: point.x + (index == 0 || index == 3 ? x : -x),
                           y: point.y + (index < 2 ? y : -y))
        }
    }

    /**
     * @brief 生成当前圆角配置在指定矩形内的闭合矢量轮廓路径。
     *
     * @param rect 目标矩形区域。
     * @return 对应的 `CGPath`；矩形为空时返回空路径，无圆角时返回普通矩形路径。
     */
    func path(in rect: CGRect) -> CGPath {
        guard !rect.isEmpty else { return CGMutablePath() }
        guard isRounded else { return CGPath(rect: rect, transform: nil) }
        let points = Self.vertices(of: rect)
        let centers = self.centers(in: rect)
        let path = CGMutablePath()
        let start = vertical[0] > 0 ? horizontal[0] : 0
        path.move(to: CGPoint(x: rect.minX + start, y: rect.minY))
        for (order, index) in [1, 2, 3, 0].enumerated() {
            let point = points[index]
            let x = horizontal[index], y = vertical[index]
            guard x > 0, y > 0 else { path.addLine(to: point); continue }
            let center = centers[index]
            let transform = CGAffineTransform(a: x, b: 0, c: 0, d: y, tx: center.x, ty: center.y)
            path.addRelativeArc(center: .zero, radius: 1, startAngle: CGFloat(order - 1) * .pi / 2,
                                delta: .pi / 2, transform: transform)
        }
        path.closeSubpath()
        return path
    }
}

/**
 * @brief 供 CSS 盒模型与表格网格共享的单边边框声明解析与绘制模型。
 */
struct EBookBoxBorder: Equatable {
    /**
     * @brief 边框所在的四个逻辑边方位。
     */
    enum Side: String, CaseIterable {
        /// @brief 上边框。
        case top
        /// @brief 右边框。
        case right
        /// @brief 下边框。
        case bottom
        /// @brief 左边框。
        case left
    }

    /**
     * @brief CSS 边框线型枚举，按表格折叠边框冲突解决优先级从低到高排列。
     */
    enum Style: String, CaseIterable {
        /// @brief 无边框。
        case none
        /// @brief 内嵌 3D 边框。
        case inset
        /// @brief 凹槽 3D 边框。
        case groove
        /// @brief 外凸 3D 边框。
        case outset
        /// @brief 凸脊 3D 边框。
        case ridge
        /// @brief 点线边框。
        case dotted
        /// @brief 虚线边框。
        case dashed
        /// @brief 实线边框。
        case solid
        /// @brief 双实线边框。
        case double
        /// @brief 强制隐藏边框（在表格折叠边框中具有最高优先级）。
        case hidden

        /// @brief 边框样式的冲突解决优先级索引（值越大优先级越高）。
        var priority: Int { Self.allCases.firstIndex(of: self)! }
    }

    /// @brief 解析后的边框宽度（单位：点）。
    let width: CGFloat
    /// @brief 边框线型。
    let style: Style
    /// @brief 边框颜色。
    let color: CGColor

    /// @brief 实际参与布局占位与绘制的可见宽度（`hidden` 线型返回 `0`）。
    var visibleWidth: CGFloat { style == .hidden ? 0 : width }

    /**
     * @brief 单边边框的三个组成属性类别。
     */
    private enum Component: String, CaseIterable {
        /// @brief 宽度分量（`-width`）。
        case width
        /// @brief 线型分量（`-style`）。
        case style
        /// @brief 颜色分量（`-color`）。
        case color
    }

    /// @brief 所有边框简写属性名到其对应长写属性列表的映射表。
    private static let shorthandKeys: [String: [String]] = {
        var values: [String: [String]] = [:]
        for component in Component.allCases {
            values["border-\(component.rawValue)"] = Side.allCases.map { key($0, component) }
        }
        for side in Side.allCases {
            values["border-\(side.rawValue)"] = Component.allCases.map { key(side, $0) }
        }
        values["border"] = Side.allCases.flatMap { side in Component.allCases.map { key(side, $0) } }
        return values
    }()

    /// @brief 所有边框相关的 CSS 属性名集合（含全部简写与长写属性）。
    static let properties = Set(shorthandKeys.keys).union(shorthandKeys.values.joined())

    /**
     * @brief 构造指定边与分量的标准边框长写属性名（如 `border-top-width`）。
     *
     * @param side 边框方位。
     * @param component 属性分量。
     * @return 长写 CSS 属性名。
     */
    private static func key(_ side: Side, _ component: Component) -> String {
        "border-\(side.rawValue)-\(component.rawValue)"
    }

    /**
     * @brief 判断给定属性名是否为边框简写属性（如 `border`、`border-top`、`border-width`）。
     *
     * @param property CSS 属性名。
     * @return 为边框简写属性时返回 `true`。
     */
    static func isShorthand(_ property: String) -> Bool { shorthandKeys[property] != nil }

    /**
     * @brief 将边框简写属性展开为对应的长写属性字典。
     *
     * @param property 边框简写属性名。
     * @param value 原始 CSS 声明值。
     * @return 展开后的长写键值映射；非边框简写返回 `nil`，语法不合法时返回空字典。
     */
    static func expand(_ property: String, value: String) -> [String: String]? {
        guard let keys = shorthandKeys[property] else { return nil }
        if value.lowercased().contains("var(") || ["inherit", "initial", "unset", "revert", "revert-layer"].contains(value.lowercased()) {
            return Dictionary(uniqueKeysWithValues: keys.map { ($0, value) })
        }
        let tokens = EBookCSS.words(in: value[...]).map { $0.lowercased() }
        func valid(_ token: String, as component: Component) -> Bool {
            switch component {
            case .width: return !token.hasSuffix("%") && width(token, em: 16) != nil
            case .style: return Style(rawValue: token) != nil
            case .color: return token == "currentcolor" || EBookCSSColor.resolve(token) != nil
            }
        }
        if let component = Component(rawValue: String(property.dropFirst("border-".count))) {
            guard (1...4).contains(tokens.count), tokens.allSatisfy({ valid($0, as: component) }) else { return [:] }
            let values = [tokens[0], tokens.count > 1 ? tokens[1] : tokens[0],
                          tokens.count > 2 ? tokens[2] : tokens[0], tokens.count > 3 ? tokens[3] : tokens[tokens.count > 1 ? 1 : 0]]
            return Dictionary(uniqueKeysWithValues: zip(keys, values))
        }
        var values: [Component: String] = [:]
        for token in tokens {
            guard let component = Component.allCases.first(where: { valid(token, as: $0) }),
                  values[component] == nil else { return [:] }
            values[component] = token
        }
        let sides = keys.count == 3 ? [String(property.dropFirst("border-".count))] : Side.allCases.map(\.rawValue)
        return Dictionary(uniqueKeysWithValues: sides.flatMap { side in
            [("border-\(side)-width", values[.width] ?? "medium"),
             ("border-\(side)-style", values[.style] ?? "none"),
             ("border-\(side)-color", values[.color] ?? "currentcolor")]
        })
    }

    /**
     * @brief 解析边框宽度关键字（`thin`/`medium`/`thick`）或非负长度值。
     *
     * @param token 边框宽度记号字符串。
     * @param em 当前字体 `em` 基准尺寸。
     * @return 解析得到的边框宽度（单位：点）；不支持百分比或负值，无效时返回 `nil`。
     */
    static func width(_ token: String, em: CGFloat) -> CGFloat? {
        switch token.lowercased() {
        case "thin": return 1
        case "medium": return 3
        case "thick": return 5
        default:
            return EBookFixedPage.length(token, em: em).flatMap { $0 >= 0 && !token.hasSuffix("%") ? $0 : nil }
        }
    }

    /**
     * @brief 从元素样式字典解析四条边的最终边框定义。
     *
     * @param style 元素的 CSS 属性字典。
     * @param fallback 缺省边框宽度（如 HTML `border` 属性回退值），默认为 `0`。
     * @param typography 按需延迟获取当前字号 `em` 与文本前景色 `color` 的闭包。
     * @return 有效边框的方位映射表；元素不可见或无边框时返回空字典。
     */
    static func resolve(_ style: [String: String], fallback: CGFloat = 0,
                        typography: () -> (em: CGFloat, color: CGColor?)) -> [Side: Self] {
        guard style["display"] != "none", style["visibility"] != "hidden" else { return [:] }
        var metrics: (em: CGFloat, color: CGColor?)?
        var result: [Side: Self] = [:]
        for side in Side.allCases {
            let authored = style[Self.key(side, .style)].flatMap { Style(rawValue: $0.lowercased()) }
            let lineStyle = authored ?? (fallback > 0 ? .solid : .none)
            guard lineStyle != .none else { continue }
            if metrics == nil { metrics = typography() }
            let width = style[Self.key(side, .width)].flatMap { Self.width($0, em: metrics?.em ?? 16) }
                ?? (authored == nil && fallback > 0 ? fallback : 3)
            guard width > 0 || lineStyle == .hidden else { continue }
            let color = EBookCSSColor.resolve(style[Self.key(side, .color)])
                ?? metrics?.color ?? CGColor(gray: 0, alpha: 1)
            result[side] = Self(width: width, style: lineStyle, color: color)
        }
        return result
    }

    /**
     * @brief 将四边边框定义汇总为对应的 `EBookBoxInsets` 内缩量。
     *
     * @param sides 各方位的已解析边框映射。
     * @return 包含四边可见宽度的内缩量结构。
     */
    static func insets(for sides: [Side: Self]) -> EBookBoxInsets {
        EBookBoxInsets(top: sides[.top]?.visibleWidth ?? 0, right: sides[.right]?.visibleWidth ?? 0,
                            bottom: sides[.bottom]?.visibleWidth ?? 0, left: sides[.left]?.visibleWidth ?? 0)
    }

    /**
     * @brief 对当前边框颜色执行提亮或变暗混色，用于渲染 `inset`/`outset`/`groove`/`ridge` 3D 样式。
     *
     * @param fraction 混色比例（正值向白色提亮，负值向黑色变暗）。
     * @return 调色后的 sRGB `CGColor`；色彩空间转换失败时返回原色。
     */
    func shade(_ fraction: CGFloat) -> CGColor {
        guard let rgb = color.converted(to: CGColorSpace(name: CGColorSpace.sRGB)!, intent: .defaultIntent, options: nil)?.components
        else { return color }
        func mix(_ value: CGFloat) -> CGFloat { fraction > 0 ? value + (1 - value) * fraction : value * (1 + fraction) }
        return CGColor(srgbRed: mix(rgb[0]), green: mix(rgb[1]), blue: mix(rgb[2]), alpha: color.alpha)
    }

    /**
     * @brief 为给定矩形与圆角配置生成按颜色合并后的边框填充路径列表。
     *
     * 支持实线、双线、3D 凹凸/槽脊以及虚线/点线样式，并将相邻同色边框片合并以减少接缝。
     *
     * @param sides 四条边已解析的边框定义。
     * @param rect 元素的边框盒矩形。
     * @param corners 元素的圆角定义。
     * @return 待依次填充的 `(path, color)` 绘制项数组。
     */
    static func paints(for sides: [Side: Self], in rect: CGRect, corners: EBookBoxCorners)
        -> [(path: CGPath, color: CGColor)] {
        guard !sides.isEmpty, !rect.isEmpty else { return [] }
        let insets = insets(for: sides)
        let outer = corners.path(in: rect)
        let padding = corners.insetGeometry(insets, in: rect)
        let inner = padding.corners.path(in: padding.rect)
        let borderRing = outer.subtracting(inner)
        guard !borderRing.isEmpty else { return [] }
        if let top = sides[.top], top.style == .solid, top.color.alpha > 0,
           Side.allCases.allSatisfy({ sides[$0] == top }) {
            return [(borderRing, top.color)]
        }
        let outside = EBookBoxCorners.vertices(of: rect)
        // Divide the entire curved ring. The padding rectangle's vertices can lie in the ring.
        let inside = padding.corners.centers(in: padding.rect)
        func edge(at fraction: CGFloat) -> CGPath { corners.inset(insets.scaled(by: fraction), in: rect) }
        let pieces = Side.allCases.enumerated().flatMap { index, side -> [(path: CGPath, color: CGColor)] in
            guard let border = sides[side], border.visibleWidth > 0, border.color.alpha > 0 else { return [] }
            let next = (index + 1) % outside.count
            let region = CGMutablePath()
            region.addLines(between: [outside[index], outside[next], inside[next], inside[index]])
            region.closeSubpath()
            func part(_ lower: CGFloat, _ upper: CGFloat) -> CGPath {
                let start = lower == 0 ? outer : edge(at: lower)
                let end = upper == 1 ? inner : edge(at: upper)
                return start.subtracting(end).intersection(region)
            }
            let darkSide = side == .top || side == .left
            switch border.style {
            case .none, .hidden: return []
            case .solid: return [(borderRing.intersection(region), border.color)]
            case .double: return [(part(0, 1.0 / 3), border.color), (part(2.0 / 3, 1), border.color)]
            case .inset, .outset:
                let dark = (border.style == .inset) == darkSide
                return [(borderRing.intersection(region), border.shade(dark ? -0.28 : 0.28))]
            case .groove, .ridge:
                let dark = (border.style == .groove) == darkSide
                return [(part(0, 0.5), border.shade(dark ? -0.28 : 0.28)),
                        (part(0.5, 1), border.shade(dark ? 0.28 : -0.28))]
            case .dotted, .dashed:
                let dotted = border.style == .dotted
                let width = border.width
                let dashes = dotted ? [width * 0.01, 2 * width] : [3 * width, 2 * width]
                guard 2 * (rect.width + rect.height) / (dashes[0] + dashes[1]) <= 1024 else {
                    return [(borderRing.intersection(region), border.color)]
                }
                let dashed = edge(at: 0.5).copy(dashingWithPhase: 0, lengths: dashes)
                let outline = dashed.copy(strokingWithWidth: width, lineCap: dotted ? .round : .butt,
                                          lineJoin: .miter, miterLimit: 2)
                return [(outline.intersection(borderRing).intersection(region), border.color)]
            }
        }
        var paints: [(path: CGPath, color: CGColor)] = []
        for piece in pieces where !piece.path.isEmpty {
            if let index = paints.firstIndex(where: { $0.color == piece.color }) {
                paints[index].path = paints[index].path.union(piece.path)
            } else {
                paints.append(piece)
            }
        }
        return paints
    }
}
