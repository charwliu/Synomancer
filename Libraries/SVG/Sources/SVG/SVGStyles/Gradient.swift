/**
 * @file Gradient.swift
 * @brief 定义 SVG 线性与径向渐变定义缓存、样式继承求解及画刷绑定逻辑。
 */

import Foundation
@_spi(Values) import CSS
import GraphicsCore

/**
 * @brief 保存已解析的 SVG 渐变定义数据，用于在绑定到具体图元包围盒时生成画刷。
 *
 * @note 仅共享定义层数据；百分比坐标与对象包围盒（`objectBoundingBox`）在每次绑定到具体路径时独立求值。
 */
private struct GradientDefinition {
    /// @brief 是否为线性渐变（`true` 表示 `linearGradient`，`false` 表示 `radialGradient`）。
    let linear: Bool
    let svg11: Bool
    /// @brief 合并继承链后的坐标词元，绑定到具体图元时再求值。
    let coordinates: [String: String]
    let usesUserSpace: Bool
    let spread: SpreadMode
    /// @brief 不可逆的渐变变换没有可绘制的画刷。
    let transform: Affine2D?
    let transformOrigin: String?
    /// @brief 按单调非递减偏移量整理的渐变色标列表。
    let stops: [ColorStop]
    /// @brief 渐变颜色插值所使用的色彩空间。
    let interpolation: ColorSpace

    /**
     * @brief 将渐变定义绑定到目标图元的包围盒与用户坐标系，生成可渲染的底层画刷。
     *
     * @param space 目标图元的包围盒与当前用户坐标系的视口。
     * @param reference 正在绑定的渐变引用。
     * @return 绑定后的渐变或纯色画刷；空色标与负外半径不产生画刷。
     * @throws SVGError 当变换不可逆、对象框退化、坐标或几何映射求值失败时抛出。
     */
    func bind(in space: EffectSpace, reference: String) throws -> Brush? {
        guard let last = stops.last else { return nil }
        guard let transform else { throw SVGError.missingResource(reference) }
        guard usesUserSpace || (space.bounds.size.width > 0 && space.bounds.size.height > 0)
        else { throw SVGError.missingResource(reference) }
        let (basis, map) = try space.units(usesUserSpace ? "userSpaceOnUse" : "objectBoundingBox")
        let reference = usesUserSpace ? space.viewport : Rect2D(origin: .zero, size: basis)
        let anchored = try svgApplyTransformOrigin(transform, transformOrigin, reference: reference, viewport: space.user)
        let toUser = usesUserSpace ? anchored : try Geometry64.compose(map, anchored)
        func length(_ key: String, _ base: Double, _ fallback: Double = 0) throws -> Double {
            try svgLength(coordinates[key], basis: base, viewport: space.user, fallback: fallback)
        }
        let geometry: GraphicsCore.Gradient.Geometry
        var resolvedStops = stops
        if linear {
            let start = try Point2D(length("x1", basis.width), length("y1", basis.height))
            let end = try Point2D(length("x2", basis.width, basis.width), length("y2", basis.height))
            guard start != end else { return .color(last.color) }
            if spread == .pad, stops.count > 1, stops[1].offset == 0 {
                // Pad uses the first stop before the line. At its start the last
                // coincident stop wins. Make the outside color explicit in the ramp.
                let extended = Point2D(start.x + (start.x - end.x), start.y + (start.y - end.y))
                geometry = .linear(start: extended, end: end)
                resolvedStops = [stops[0]] + (try stops.map {
                    try ColorStop(offset: 0.5 + 0.5 * $0.offset, color: $0.color)
                })
            } else {
                geometry = .linear(start: start, end: end)
            }
        } else {
            let center = try Point2D(length("cx", basis.width, basis.width / 2),
                                     length("cy", basis.height, basis.height / 2))
            var focus = try Point2D(length("fx", basis.width, center.x), length("fy", basis.height, center.y))
            let radius = try length("r", basis.diagonal, basis.diagonal / 2)
            // A negative focal radius uses the initial point focus. Only a
            // negative outer radius invalidates the radial paint.
            let fr = max(0, try length("fr", basis.diagonal))
            guard radius >= 0 else { return nil }
            guard radius > 0, stops.count > 1 else { return .color(last.color) }
            // Project the inherited SVG 1.1 point focus in gradient space, before
            // gradientTransform and the possibly nonuniform object box mapping.
            if svg11, fr == 0 {
                let dx = focus.x - center.x, dy = focus.y - center.y
                let distance = hypot(dx, dy)
                if distance > radius {
                    focus = Point2D(center.x + dx / distance * radius, center.y + dy / distance * radius)
                }
            }
            if focus == center, fr == radius {
                // Treat a constant RGBA ramp like a single stop. A varying
                // ramp sweeps no area, but still resolves the paint URL.
                if stops.allSatisfy({ $0.color == last.color }) { return .color(last.color) }
                return .color(try last.color.scaledAlpha(0))
            }
            if focus == center, fr > radius, spread == .pad {
                // Reversing a concentric shrinking ramp keeps both pad colors and
                // lets both backends draw it as an expanding ramp.
                geometry = .radial(center: center, radius: fr, focus: focus, focalRadius: radius)
                resolvedStops = try stops.reversed().map {
                    try ColorStop(offset: 1 - $0.offset, color: $0.color)
                }
            } else {
                // Padded gradients can shrink between distinct centers. Keep
                // both authored circles so the backends solve the same cone.
                let focalRadius = spread == .pad ? fr : min(fr, radius)
                geometry = .radial(center: center, radius: radius, focus: focus, focalRadius: focalRadius)
            }
        }
        guard stops.count > 1 else { return .color(last.color) }
        return .gradient(.init(geometry: geometry, stops: resolvedStops, interpolation: interpolation,
                               spread: spread, toUser: toUser))
    }
}

/**
 * @brief 负责解析并缓存 SVG 渐变绘制服务及其 DOM 祖先样式链的求解器。
 */
final class GradientResolver {
    /// @brief 所属 SVG 文档。
    private let document: SVGDocument
    /// @brief 用于计算渐变及其 `<stop>` 节点样式的 CSS 级联求解器。
    private let cascade: CSSCascade
    /// @brief 文档根部继承自外部宿主环境的 CSS 计算样式。
    let inherited: CSSComputedStyle?
    /// @brief 按节点索引缓存的计算样式表。
    private var styles: [Int: CSSComputedStyle] = [:]
    /// @brief 按渐变节点索引缓存的已解析渐变定义。
    private var definitions: [Int: GradientDefinition] = [:]
    var imported: [String: (owner: GradientResolver, reference: String)] = [:]

    /// @brief 剩余允许执行的节点与色标访问配额。
    private(set) var remaining: Int

    /**
     * @brief 创建面向指定 SVG 文档的渐变求解器。
     *
     * @param document 目标 SVG 文档。
     * @param cascade 已加载文档样式表的 CSS 级联求解器。
     * @param inherited 可选的外部继承样式。
     */
    init(document: SVGDocument, cascade: CSSCascade, inherited: CSSComputedStyle?) {
        self.document = document
        self.cascade = cascade
        self.inherited = inherited
        remaining = document.limits.visits
    }

    /**
     * @brief 扣减文档访问配额并检查任务取消状态。
     *
     * @param count 本次操作消耗的配额数量，默认为 `1`。
     * @throws CancellationError 当当前并发任务已取消时抛出。
     * @throws SVGError 当剩余配额不足时抛出 `SVGError.limitExceeded`。
     */
    func charge(_ count: Int = 1) throws {
        try Task.checkCancellation()
        guard count <= remaining else { throw SVGError.limitExceeded }
        remaining -= count
    }

    /**
     * @brief 计算并缓存指定 DOM 节点的 CSS 计算样式。
     *
     * @param id 目标元素在 `document.nodes` 中的索引。
     * @return 该节点的计算样式。
     * @throws SVGError 当访问超限或文档节点链无效时抛出。
     * @note 绘制服务始终沿自身 DOM 祖先链继承样式，而绝不从引用它的 `<use>` 元素继承。
     */
    func style(_ id: Int) throws -> CSSComputedStyle {
        var chain: [Int] = []
        var cursor: Int? = id
        while let index = cursor, styles[index] == nil {
            try charge()
            chain.append(index)
            cursor = document.nodes[index].parent
        }
        var parent = cursor.flatMap { styles[$0] } ?? inherited
        let tree = Tree(nodes: document.nodes)
        for index in chain.reversed() {
            parent = try cascade.svgStyle(for: index, in: tree, inheriting: parent)
            styles[index] = parent
        }
        guard let result = parent else { throw SVGError.invalidDocument }
        return result
    }

    /**
     * @brief 沿 `href` 引用链解析并缓存指定渐变节点的完整定义。
     *
     * @param id 起始渐变元素在 `document.nodes` 中的索引。
     * @return 合并属性、色标与插值色彩空间后的渐变定义。
     * @throws SVGError 当使用外部禁用资源、超限或无法计算样式时抛出。
     */
    private func definition(_ id: Int) throws -> GradientDefinition {
        if let cached = definitions[id] { return cached }
        var seen = Set<Int>()
        var attributes: [String: String] = [:]
        var stops: [ColorStop] = []
        let linear = document.nodes[id].name == "linearGradient"
        let coordinates = linear ? ["x1", "y1", "x2", "y2"] : ["cx", "cy", "fx", "fy", "r", "fr"]
        let common = ["gradientUnits", "gradientTransform", "spreadMethod"]
        let matchingKeys = common + coordinates
        var current = id
        while true {
            try charge()
            guard seen.insert(current).inserted else { break }
            guard seen.count <= document.limits.depth else { throw SVGError.limitExceeded }
            let node = document.nodes[current]
            let keys = node.name == document.nodes[id].name ? matchingKeys : common
            for key in keys where attributes[key] == nil {
                attributes[key] = node.paintServerAttribute(key)
            }
            if stops.isEmpty {
                for child in node.children {
                    try charge()
                    guard document.nodes[child].name == "stop" else { continue }
                    guard stops.count < 4096 else { throw SVGError.limitExceeded }
                    let css = try style(child)
                    let offset = css["offset"].flatMap { CSSNumeric.numberOrPercentage($0.tokens) } ?? 0
                    let color = try css.paintColor(css["stop-color"]?.tokens ?? "black")
                    stops.append(try ColorStop(offset: max(stops.last?.offset ?? 0, min(1, offset)),
                                               color: color.scaledAlpha(css.opacity("stop-opacity"))))
                }
            }
            guard let href = node.href?.trimmingCharacters(in: .whitespacesAndNewlines) else { break }
            if !href.hasPrefix("#") {
                // A bare invalid local ID supplies no template. External
                // fragment references still require an unsupported document.
                if !href.contains(where: { "/:#?.".contains($0) }) { break }
                throw SVGError.forbiddenResource
            }
            guard let target = document.ids[String(href.dropFirst())], isGradient(target), try validTemplate(target) else { break }
            current = target
        }
        let css = try style(id)
        let space: ColorSpace
        switch css["color-interpolation"]?.tokens.lowercased() ?? "srgb" {
        case "linearrgb": space = .linearSRGB
        case "auto", "srgb": space = .sRGB
        default: throw SVGError.unsupported("color-interpolation")
        }
        let spread: SpreadMode
        switch attributes.removeValue(forKey: "spreadMethod") {
        case "repeat": spread = .repeatPattern
        case "reflect": spread = .reflect
        default: spread = .pad
        }
        let usesUserSpace = attributes.removeValue(forKey: "gradientUnits") == "userSpaceOnUse"
        let transform = try svgPaintServerTransform(attributes.removeValue(forKey: "gradientTransform"))
        let result = GradientDefinition(linear: linear, svg11: document.nodes[0].svg11,
                                        coordinates: attributes, usesUserSpace: usesUserSpace,
                                        spread: spread, transform: transform, transformOrigin: css["transform-origin"]?.tokens,
                                        stops: stops, interpolation: space)
        definitions[id] = result
        return result
    }

    // A paint server inside text content is not an eligible template.
    // Ordinary definitions under defs or display:none remain accessible.
    func validTemplate(_ id: Int) throws -> Bool {
        var ancestor = document.nodes[id].parent
        while let index = ancestor {
            try charge()
            if document.nodes[index].name == "text" { return false }
            ancestor = document.nodes[index].parent
        }
        return true
    }

    private func isGradient(_ id: Int) -> Bool {
        let name = document.nodes[id].name
        return name == "linearGradient" || name == "radialGradient"
    }

    /**
     * @brief 解析文档内片段渐变引用并将其绑定到目标包围盒与用户坐标尺寸。
     *
     * @param reference 以 `#` 开头的渐变元素片段引用字符串。
     * @param space 目标图元的包围盒与当前用户坐标系的视口。
     * @return 解析并绑定后的画刷，若渐变为空或外半径为负则返回 `nil`。
     * @throws SVGError 当引用为外部资源、目标缺失、变换不可逆、对象框退化或渐变解析失败时抛出。
     */
    func resolve(_ reference: String, in space: EffectSpace) throws -> Brush? {
        let reference = reference.trimmingCharacters(in: .whitespacesAndNewlines)
        if let entry = imported[reference] {
            // Resolve lazily so an override never loads an unused definition.
            // Charge the same visits in the child before adoptExternal takes
            // the difference between the two remaining budgets.
            let before = entry.owner.remaining
            let result = Result { try entry.owner.resolve(entry.reference, in: space) }
            try charge(before - entry.owner.remaining)
            return try result.get()
        }
        guard reference.hasPrefix("#") else { throw SVGError.forbiddenResource }
        guard let id = document.ids[String(reference.dropFirst())] else { throw SVGError.missingResource(reference) }
        guard isGradient(id) else {
            // Patterns are resolved by the scene builder. A caller without
            // pattern support must distinguish them from invalid targets.
            if document.nodes[id].name == "pattern" { throw SVGError.unsupported("pattern") }
            throw SVGError.missingResource(reference)
        }
        return try definition(id).bind(in: space, reference: reference)
    }
}
