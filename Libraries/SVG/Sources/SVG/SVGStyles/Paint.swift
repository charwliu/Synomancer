/**
 * @file SVGStyles/Paint.swift
 * @brief 将 CSS 计算样式中的颜色、渐变绘制服务、描边与绘制顺序解析为 SVG 渲染画笔。
 */

import Foundation
import GraphicsCore
@_spi(Parsing) @_spi(Values) import CSS

extension ColorValue {
    /**
     * @brief 按给定因子缩放颜色的 Alpha 通道并返回新的颜色值。
     *
     * @param factor 应用于 Alpha 通道的透明度缩放系数。
     * @return 缩放透明度后的同色彩空间颜色值。
     * @throws Error 当底层 `ColorValue` 构造校验失败时抛出。
     */
    func scaledAlpha(_ factor: Double) throws -> ColorValue {
        var value = channels
        value.w *= factor
        return try ColorValue(value, in: space)
    }
}

extension CSSComputedStyle {
    /**
     * @brief 指示该元素在水平与垂直方向上是否均允许内容溢出显示。
     *
     * @note `CSSCascade` 会在 SVG 布局前将 `overflow` 简写展开为 `overflow-x` 与 `overflow-y`。
     */
    var showsOverflow: Bool {
        self["overflow-x"]?.tokens.lowercased() == "visible" && self["overflow-y"]?.tokens.lowercased() == "visible"
    }

    /**
     * @brief 解析指定透明度或偏移属性并将其裁剪到 `[0, 1]` 区间。
     *
     * @param key CSS 属性名（如 `opacity`、`fill-opacity`、`stroke-opacity`、`stop-opacity` 或 `offset`）。
     * @return 规范化后的 `[0, 1]` 浮点值；属性未声明时返回 `1`。
     * @throws SVGError 当属性值不是有效数字或百分比时抛出 `SVGError.unsupported`。
     */
    func opacity(_ key: String) throws -> Double {
        guard let value = self[key]?.tokens else { return 1 }
        guard let alpha = CSSNumeric.numberOrPercentage(value) else { throw SVGError.unsupported(key) }
        return min(1, max(0, alpha))
    }

    /**
     * @brief 将单个 SVG 颜色词法（含 `currentColor`）解析为具体颜色值。
     *
     * @param token 待解析的颜色属性词法字符串。
     * @return 解析得到的颜色值；当 `currentColor` 且未继承有效 `color` 时回退为不透明黑色。
     * @throws SVGError 当颜色语法不受支持时抛出 `SVGError.unsupported`。
     */
    func paintColor(_ token: String) throws -> ColorValue {
        switch CSSComputedStyle(values: ["fill": (token, "")]).color("fill") {
        case .value(let value): return value
        case .currentColor:
            if case .value(let value) = color("color") { return value }
            return try ColorValue(.init(0, 0, 0, 1), in: .sRGB)
        case nil: throw SVGError.unsupported(token)
        }
    }

    /**
     * @brief 解析 `fill` 或 `stroke` 词法对应的绘制服务（`none`、`url(...)` 渐变、CSS 渐变函数或纯色）。
     *
     * @param token 原始绘制属性词法文本。
     * @param user 当前视口的用户坐标尺寸。
     * @param bounds 目标图元包围盒。
     * @param resolver 文档渐变绘制服务求解器。
     * @return 解析得到的画刷；当值为 `none` 或回退为空时返回 `nil`。
     * @throws SVGError 当引用解析失败、语法不受支持或资源受限时抛出。
     */
    private func server(_ token: String, user: Size2D, bounds: Rect2D,
                        resolver: GradientResolver) throws -> Brush? {
        if token.lowercased() == "none" { return nil }
        if let address = CSSSyntax.address(token[...], quoted: false) {
            do { return try resolver.resolve(address.url, bounds: bounds, user: user) }
            catch SVGError.missingResource { return try paintFallback(address.rest) }
        }
        if token.lowercased().contains("gradient(") {
            let css = CSSComputedStyle(values: ["background-image": (token, "")])
            let layers = try css.background().layers
            guard layers.count == 1, case .gradient(let gradient) = layers[0].image else {
                throw SVGError.unsupported(token)
            }
            guard bounds.size.width > 0, bounds.size.height > 0 else { return nil }
            let context = try CSSLengthContext(basis: nil, em: 16, rem: 16, ex: 0, ch: 0, viewport: user)
            return try gradient.brush(in: bounds, context: context, current: paintColor("currentColor"))
        }
        return try .color(paintColor(token))
    }

    private func paintFallback(_ raw: Substring) throws -> Brush? {
        let token = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return try token.isEmpty || token.lowercased() == "none" ? nil : .color(paintColor(token))
    }

    func paintBrush(_ key: String, user: Size2D, bounds: Rect2D, resolver: GradientResolver,
                    pattern: PatternPaint? = nil, context: MarkerContext?, world: Affine2D) throws -> Brush? {
        let token = self[key]?.tokens ?? (key == "fill" ? "black" : "none")
        let source: Brush?
        if case .tile? = pattern { return .color(try paintColor("white")) }
        if case .unpainted? = pattern { return nil }
        if case .fallback? = pattern, let address = CSSSyntax.address(token[...], quoted: false) {
            source = try paintFallback(address.rest)
        } else if token == "context-fill" || token == "context-stroke" {
            source = try context?.brush(fill: token == "context-fill", world: world)
        } else { source = try server(token, user: user, bounds: bounds, resolver: resolver) }
        guard let brush = source else { return nil }
        let alpha = try opacity(key + "-opacity")
        switch brush {
        case .color(let value): return try .color(value.scaledAlpha(alpha))
        case let .gradient(g):
            try resolver.charge(g.stops.count)
            guard alpha != 1 else { return brush }
            let adjusted = try g.stops.map { try ColorStop(offset: $0.offset, color: $0.color.scaledAlpha(alpha)) }
            return .gradient(.init(geometry: g.geometry, stops: adjusted, interpolation: g.interpolation,
                                   spread: g.spread, toUser: g.toUser))
        default: throw SVGError.unsupported(token)
        }
    }

    /**
     * @brief 根据当前计算样式组装用于图元或文本渲染的完整 `Paint`（填充、描边、线型与填充规则）。
     *
     * @param user 当前视口的用户坐标尺寸。
     * @param bounds 目标图元在用户空间中的包围盒。
     * @param resolver 文档渐变绘制服务求解器。
     * @param patterns 已为 `fill` 或 `stroke` 单独绑定的图案节点索引映射表。
     * @param context 可选的标记上下文，用于解析 `context-fill` 与 `context-stroke`。
     * @param world 当前图元到世界空间的仿射变换。
     * @return 解析完成的 `Paint` 对象；若填充与描边均不可见则返回 `nil`。
     * @throws SVGError 当颜色、渐变、描边参数、虚线数量限制或填充规则无效时抛出。
     */
    func svgPaint(_ user: Size2D, bounds: Rect2D, resolver: GradientResolver,
                  patterns: [String: PatternPaint], context: MarkerContext?, world: Affine2D) throws -> Paint? {
        let fill = try paintBrush("fill", user: user, bounds: bounds, resolver: resolver,
                                  pattern: patterns["fill"], context: context, world: world)
        var stroke = try paintBrush("stroke", user: user, bounds: bounds, resolver: resolver,
                                    pattern: patterns["stroke"], context: context, world: world)
        var style: StrokeStyle?
        if stroke != nil {
            func distance(_ token: String?) throws -> Double {
                try svgLength(token, basis: user.diagonal, viewport: user)
            }
            let width = try distance(self["stroke-width"]?.tokens ?? "1")
            guard width >= 0 else { throw SVGError.invalidGeometry }
            if width == 0 { stroke = nil }
            else {
                let caps: [String: LineCap] = ["butt": .butt, "round": .round, "square": .square]
                let joins: [String: LineJoin] = ["miter": .miter, "round": .round, "bevel": .bevel]
                guard let cap = caps[self["stroke-linecap"]?.tokens ?? "butt"],
                      let join = joins[self["stroke-linejoin"]?.tokens ?? "miter"],
                      let miter = Double(self["stroke-miterlimit"]?.tokens ?? "4") else { throw SVGError.unsupported("stroke") }
                var dash: [Double] = []
                if let raw = self["stroke-dasharray"]?.tokens, raw != "none" {
                    let tokens = raw.split(whereSeparator: { $0.isWhitespace || $0 == "," })
                    guard tokens.count <= 4096 else { throw SVGError.limitExceeded }
                    dash = try tokens.map { try distance(String($0)) }
                    if dash.allSatisfy({ $0 == 0 }) { dash = [] }
                }
                style = try StrokeStyle(width: width, join: join, startCap: cap, endCap: cap,
                    miterLimit: miter, dash: dash, phase: distance(self["stroke-dashoffset"]?.tokens))
            }
        }
        guard fill != nil || stroke != nil else { return nil }
        let rule = self["fill-rule"]?.tokens ?? "nonzero"
        guard rule == "evenodd" || rule == "nonzero" else { throw SVGError.unsupported(rule) }
        return try Paint(fill: fill, rule: rule == "evenodd" ? .evenOdd : .nonZero, stroke: stroke, style: style)
    }
}

extension CSSComputedStyle {
    /**
     * @brief 解析 `paint-order` 属性并补全未显式列出的标准绘制阶段顺序。
     *
     * @return 由 `"fill"`、`"stroke"`、`"markers"` 组成的完整绘制顺序数组。
     * @throws SVGError 当属性值包含未知项、重复项或数量不合法时抛出 `SVGError.unsupported`。
     */
    func paintOrder() throws -> [String] {
        let standard = ["fill", "stroke", "markers"]
        guard let order = self["paint-order"]?.tokens, order != "normal" else { return standard }
        let items = order.split(whereSeparator: \.isWhitespace)
        guard !items.isEmpty, items.count <= 3, Set(items).count == items.count,
              items.allSatisfy({ ["fill", "stroke", "markers"].contains($0) }) else {
            throw SVGError.unsupported("paint-order")
        }
        return items.map(String.init) + standard.filter { !items.contains(Substring($0)) }
    }
}
