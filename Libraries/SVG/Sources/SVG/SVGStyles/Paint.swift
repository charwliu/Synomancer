/**
 * @file SVGStyles/Paint.swift
 * @brief 将 CSS 计算样式中的颜色、渐变绘制服务、描边与绘制顺序解析为 SVG 渲染画笔。
 */

import Foundation
@_spi(Rendering) import GraphicsCore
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
     * @note 静态 SVG 视口没有滚动容器，`auto` 与 `visible` 均允许溢出。
     */
    var showsOverflow: Bool {
        func allowsOverflow(_ axis: String) -> Bool {
            let value = self[axis]?.tokens.lowercased()
            return value == "visible" || value == "auto"
        }
        return allowsOverflow("overflow-x") && allowsOverflow("overflow-y")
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
        let fallback = CSSSyntax.svgColorFallback(token)
        switch CSSComputedStyle(values: ["fill": (fallback, "")]).color("fill") {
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
     * @param space 目标图元的包围盒与当前用户坐标系的视口。
     * @param resolver 文档渐变绘制服务求解器。
     * @return 解析得到的画刷；当值为 `none` 或回退为空时返回 `nil`。
     * @throws SVGError 当引用解析失败、语法不受支持或资源受限时抛出。
     */
    func resolvePaint(_ token: String, in space: EffectSpace,
                      resolver: GradientResolver) throws -> Brush? {
        if token.lowercased() == "none" { return nil }
        if let address = CSSSyntax.address(token[...], quoted: false) {
            do { return try resolver.resolve(address.url, in: space) }
            catch SVGError.missingResource { return try paintFallback(address.rest).map(Brush.color) }
        }
        if token.lowercased().contains("gradient(") {
            let css = CSSComputedStyle(values: ["background-image": (token, "")])
            let layers = try css.background().layers
            guard layers.count == 1, case .gradient(let gradient) = layers[0].image else {
                throw SVGError.unsupported(token)
            }
            guard space.bounds.size.width > 0, space.bounds.size.height > 0 else { return nil }
            let context = try CSSLengthContext(basis: nil, em: 16, rem: 16, ex: 0, ch: 0, viewport: space.user)
            return try gradient.brush(in: space.bounds, context: context, current: paintColor("currentColor"))
        }
        return try .color(paintColor(token))
    }

    func paintFallback(_ raw: Substring) throws -> ColorValue? {
        let token = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return try token.isEmpty || token.lowercased() == "none" ? nil : paintColor(token)
    }

    func paintBrush(_ key: String, in space: EffectSpace, resolver: GradientResolver,
                    pattern: PaintBinding? = nil, context: MarkerContext?, world: Affine2D) throws -> Brush? {
        let token = paintToken(key) ?? (key == "fill" ? "black" : "none")
        let keyword = token.lowercased()
        let source: Brush?
        if case .tile? = pattern { return .color(try paintColor("white")) }
        if case .brush(let brush)? = pattern {
            source = brush
        } else if keyword == "context-fill" || keyword == "context-stroke" {
            source = try context?.brush(fill: keyword == "context-fill", world: world)
        } else { source = try resolvePaint(token, in: space, resolver: resolver) }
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
     * @param space 目标图元的包围盒与当前用户坐标系的视口。
     * @param resolver 文档渐变绘制服务求解器。
     * @param patterns 已为 `fill` 或 `stroke` 单独绑定的图案节点索引映射表。
     * @param context 可选的标记上下文，用于解析 `context-fill` 与 `context-stroke`。
     * @param world 当前图元到世界空间的仿射变换。
     * @return 解析完成的 `Paint` 对象；若填充与描边均不可见则返回 `nil`。
     * @throws SVGError 当颜色、渐变、描边参数、虚线数量限制或填充规则无效时抛出。
     */
    func svgPaint(in space: EffectSpace, resolver: GradientResolver,
                  patterns: [String: PaintBinding], context: MarkerContext?, world: Affine2D,
                  dashFontContext: @escaping (String, Set<String>, Double) throws -> CSSLengthContext) throws -> Paint? {
        let user = space.user
        let fill = try paintBrush("fill", in: space, resolver: resolver,
                                  pattern: patterns["fill"], context: context, world: world)
        var stroke = try paintBrush("stroke", in: space, resolver: resolver,
                                    pattern: patterns["stroke"], context: context, world: world)
        let style = try stroke == nil ? nil : svgStrokeStyle(user: user, dashFontContext: dashFontContext)
        if style == nil { stroke = nil }
        guard fill != nil || stroke != nil else { return nil }
        let rule: FillRule = paintToken("fill-rule")?.lowercased() == "evenodd" ? .evenOdd : .nonZero
        return try Paint(fill: fill, rule: rule, stroke: stroke, style: style)
    }

    // The stroke box includes the full undashed outline. Resolve its pen without
    // binding paints or resolving font-dependent dash lengths a second time.
    func svgStrokeStyle(user: Size2D, dashFontContext: ((String, Set<String>, Double) throws -> CSSLengthContext)? = nil) throws -> StrokeStyle? {
        let width = try svgLength(self["stroke-width"]?.tokens, basis: user.diagonal, viewport: user, fallback: 1)
        guard width > 0 else { return nil }
        let caps: [String: LineCap] = ["butt": .butt, "round": .round, "square": .square]
        let joins: [String: LineJoin] = ["round": .round, "bevel": .bevel]
        let cap = paintToken("stroke-linecap").flatMap { caps[$0.lowercased()] } ?? .butt
        let joinToken = paintToken("stroke-linejoin")?.lowercased()
        let join = joinToken.flatMap { joins[$0] } ?? .miter
        let miter = paintToken("stroke-miterlimit").flatMap(Double.init) ?? 4
        let outlineJoin: StrokeOutlineJoin? = switch joinToken {
        case "arcs": .arcs
        case "miter-clip": .miterClip(limit: miter)
        default: nil
        }
        var dash: [Double] = []
        var phase = 0.0
        if let dashFontContext {
            func dashLength(_ token: String?, property: String) throws -> Double {
                try svgLength(token, basis: user.diagonal, viewport: user) { units, basis in
                    try dashFontContext(property, units, basis)
                }
            }
            if let raw = self["stroke-dasharray"]?.tokens, let tokens = CSSSyntax.svgDashValues(raw) {
                guard tokens.count <= 4096 else { throw SVGError.limitExceeded }
                dash = try tokens.map { try dashLength(String($0), property: "stroke-dasharray") }
                if dash.contains(where: { $0 < 0 }) || dash.allSatisfy({ $0 == 0 }) { dash = [] }
            }
            phase = try dashLength(self["stroke-dashoffset"]?.tokens, property: "stroke-dashoffset")
        }
        return try StrokeStyle(width: width, outlineJoin: outlineJoin, join: join, startCap: cap, endCap: cap,
                               miterLimit: max(1, miter), dash: dash, phase: phase)
    }

    private func paintToken(_ key: String) -> String? {
        self[key]?.tokens.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

extension GraphicsCore.Gradient {
    func relocated(_ transform: Affine2D) throws -> Self {
        try .init(geometry: geometry, stops: stops, interpolation: interpolation,
                  spread: spread, toUser: Geometry64.compose(transform, toUser))
    }
}

extension CSSCascade {
    // SVG 1.1 inherits a computed paint color. Later CSS resolves currentColor
    // at use time, so preserve the keyword in unversioned and SVG 2 documents.
    func svgStyle(for id: Int, in tree: Tree, inheriting parent: CSSComputedStyle?) throws -> CSSComputedStyle {
        let computed = try style(for: id, in: tree, inheriting: parent)
        guard tree.nodes[0].attributes["version"] == "1.1" else { return computed }
        var replacements = [String: String]()
        for key in ["fill", "stroke"] {
            guard let token = computed[key]?.tokens else { continue }
            let prefix: String
            if CSSColorParser.isCurrent(token) {
                prefix = ""
            } else if let url = CSSSyntax.address(token[...], quoted: false),
                      CSSColorParser.isCurrent(String(url.rest)) {
                prefix = String(token[..<url.rest.startIndex]) + " "
            } else { continue }
            if case .value = computed.color("color"), let color = computed["color"] {
                replacements[key] = prefix + color.tokens
            } else {
                replacements[key] = prefix + "black"
            }
        }
        return replacements.isEmpty ? computed : computed.replacingTokens(replacements)
    }
}
