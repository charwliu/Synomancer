/**
 * @file Patterns.swift
 * @brief 实现 SVG 路径绘制顺序调度（填充、描边、标记）与 `<pattern>` 平铺绘制。
 */

import Foundation
import GraphicsCore
@_spi(Parsing) import CSS

extension SceneBuilder {
    func filterPaint(_ name: String, style: CSSComputedStyle, space: EffectSpace,
                     region: Rect2D, world: Affine2D) throws -> [SVGCommand] {
        guard segments >= 5 else { throw SVGError.limitExceeded }
        segments -= 5
        let path = region.outline
        if let token = style[name]?.tokens, let url = CSSSyntax.address(token[...], quoted: false),
           url.url.hasPrefix("#"), let id = document.ids[String(url.url.dropFirst())],
           document.nodes[id].name == "pattern" {
            let saved = output
            defer { output = saved }
            output = Output(target: region, toScene: try Geometry64.compose(saved.toScene, world))
            let paint = try Paint(fill: .color(white()))
            try pattern(id, path: path, paint: paint, fixed: false, opacity: style.opacity(name + "-opacity"),
                        space: space, world: .identity, paintArea: region)
            return output.commands
        }
        guard let brush = try style.paintBrush(name, user: space.user, bounds: space.bounds,
            resolver: gradients, context: output.context, world: world) else { return [] }
        return [.path(path, paint: try Paint(fill: brush), nonScalingStroke: false)]
    }

    /**
     * @brief 按样式的 `paint-order`、图案引用与标记属性向命令流发射路径绘制命令。
     *
     * @param path 图形的二维路径命令序列。
     * @param style 图形元素的计算样式。
     * @param user 当前用户坐标系的参考尺寸。
     * @param measure 路径的预计算几何度量（含包围盒）。
     * @param world 当前图形到输出空间的累计仿射变换。
     * @param node 对应的 SVG DOM 节点。
     * @return 若存在有效填充则返回其填充规则（供命中测试使用）；否则返回 `nil`。
     * @throws 当画笔、图案、标记解析或表面预算检查失败时抛出错误。
     */
    func draw(_ path: [PathElement2D], style: CSSComputedStyle, user: Size2D,
              measure: PathMeasure, world: Affine2D, node: Element, shared: PathStyle?) throws -> FillRule? {
        if output.clipping {
            let rule: FillRule = style["clip-rule"]?.tokens == "evenodd" ? .evenOdd : .nonZero
            let paint = try Paint(fill: .color(white()), rule: rule)
            output.commands.append(.path(path, paint: paint, nonScalingStroke: false))
            return rule
        }
        let fixed = style["vector-effect"]?.tokens == "non-scaling-stroke"
        if let paint = shared?.simplePaint {
            output.commands.append(.path(path, paint: paint, nonScalingStroke: fixed))
            return paint.fill == nil ? nil : paint.rule
        }
        var patterns: [String: Int] = [:]
        for name in ["fill", "stroke"] {
            if let token = style[name]?.tokens, let url = CSSSyntax.address(token[...], quoted: false),
               url.url.hasPrefix("#"), let id = document.ids[String(url.url.dropFirst())],
               document.nodes[id].name == "pattern" { patterns[name] = id }
        }
        let paint = try style.svgPaint(user, bounds: measure.bounds, resolver: gradients,
                                       patterns: patterns, context: output.context, world: world)
        let order = try style.paintOrder()
        let markers = try ["marker-start", "marker-mid", "marker-end"].map { try reference(style[$0]?.tokens, "marker") }
        let marked = markers.contains { $0 != nil } && ["path", "polyline", "polygon", "line"].contains(node.name)
        if patterns.isEmpty && !marked && order == ["fill", "stroke", "markers"] {
            if let paint {
                output.commands.append(.path(path, paint: paint, nonScalingStroke: fixed))
                // Gradients, URL fallbacks and context paints depend on geometry,
                // marker placement or resource accounting. Resolve them per path.
                if let shared, ["fill", "stroke"].allSatisfy({ key in
                    guard let token = style[key]?.tokens else { return true }
                    return token == "none" || token.hasPrefix("#") || token.hasPrefix("rgb(")
                }) { shared.simplePaint = paint }
            }
        } else {
            for part in order {
                if part == "markers" {
                    if marked {
                        let width = try svgLength(style["stroke-width"]?.tokens, basis: user.diagonal, viewport: user, fallback: 1)
                        try drawMarkers(path, ignored: node.arcInteriors, ids: markers, width: width,
                                        context: paint, patterns: patterns, user: user, world: world)
                    }
                    continue
                }
                let stroke = part == "stroke"
                guard let paint, (stroke ? paint.stroke : paint.fill) != nil else { continue }
                let single = try stroke ? Paint(fill: nil, stroke: paint.stroke, style: paint.style)
                                        : Paint(fill: paint.fill, rule: paint.rule)
                if let id = patterns[part] {
                    try pattern(id, path: path, paint: single, fixed: fixed, opacity: style.opacity(part + "-opacity"),
                                space: EffectSpace(bounds: measure.bounds, user: user), world: world)
                } else {
                    output.commands.append(.path(path, paint: single, nonScalingStroke: stroke && fixed))
                }
            }
        }
        return paint?.fill == nil ? nil : paint?.rule
    }

    /**
     * @brief 解析 `<pattern>` 继承链、展开图案单元格内容并发射图案填充或描边遮罩命令。
     *
     * @param id `<pattern>` 元素在文档中的起始节点索引。
     * @param path 被图案填充或描边的目标路径。
     * @param paint 仅包含填充或仅包含描边通道的单通道画笔。
     * @param fixed 是否启用 `non-scaling-stroke`。
     * @param opacity 对应通道的局部不透明度（`fill-opacity` 或 `stroke-opacity`）。
     * @param space 目标图形的效果坐标空间。
     * @param world 目标图形到输出空间的累计仿射变换。
     * @throws 当存在循环引用、深度或预算超限、非法资源/变换或单元格几何无效时抛出错误。
     */
    private func pattern(_ id: Int, path: [PathElement2D], paint: Paint, fixed: Bool, opacity: Double,
                         space: EffectSpace, world: Affine2D, paintArea: Rect2D? = nil) throws {
        var current = id, seen = Set<Int>(), content: Int?
        var a: [String: String] = [:]
        while true {
            try gradients.charge()
            guard seen.insert(current).inserted else { throw SVGError.cyclicReference }
            guard seen.count <= document.limits.depth else { throw SVGError.limitExceeded }
            let node = document.nodes[current]
            guard node.name == "pattern" else { throw SVGError.unsupported(node.name) }
            for name in ["patternUnits", "patternTransform", "patternContentUnits", "viewBox",
                         "preserveAspectRatio", "x", "y", "width", "height"] where a[name] == nil {
                a[name] = node.attributes[name]
            }
            if content == nil {
                for child in node.children {
                    try gradients.charge()
                    if !["title", "desc", "metadata", "style", "defs"].contains(document.nodes[child].name) {
                        content = current
                        break
                    }
                }
            }
            guard let href = node.href else { break }
            guard href.hasPrefix("#") else { throw SVGError.forbiddenResource }
            guard let next = document.ids[String(href.dropFirst())] else { throw SVGError.missingResource(href) }
            current = next
        }
        let (units, base) = try space.units(a["patternUnits"] ?? "objectBoundingBox")
        let tileSpace = EffectSpace(bounds: space.bounds, user: units)
        let tile = try tileSpace.rect(a, "patternUnits", tile: true)
        guard let content else { return }
        let toUser = try Geometry64.compose(base, svgTransform(a["patternTransform"]))
        _ = try Geometry64.inverse(toUser)
        let placement = try Geometry64.compose(world, toUser)
        try reserve(tile, in: placement)
        let size: Size2D, mapping: Affine2D
        if let box = try svgViewBox(a["viewBox"]) {
            size = box.size
            mapping = try Geometry64.compose(.init(translationX: tile.origin.x, y: tile.origin.y),
                                              svgMapping(box, tile.size, a["preserveAspectRatio"]))
        } else {
            let contentSpace = try space.units(a["patternContentUnits"])
            size = contentSpace.size
            mapping = try Geometry64.compose(Geometry64.inverse(base), contentSpace.map)
        }
        let k = key(document.nodes[id].attributes["id"] ?? "pattern")
        table[k] = try expand(content, key: k, user: size, mapping: mapping,
                              placement: placement, target: tile).commands
        var mask: SVGInstance?
        var area = paintArea ?? space.bounds
        if paint.stroke != nil {
            let stroke = key("pattern-stroke")
            table[stroke] = [.path(path, paint: paint, nonScalingStroke: fixed)]
            mask = stroke
            area = try Geometry64.inverse(world).enclosing(output.target)
        }
        let grouped = mask != nil || opacity < 1
        if grouped {
            try reserve(area, in: world, copies: mask == nil ? 1 : 2)
            output.commands.append(.beginGroup(.init(opacity: opacity, clip: nil, mask: mask,
                                                       maskMode: .alpha, filters: [], region: area)))
        }
        output.commands.append(.pattern(mask == nil ? path : area.outline, rule: paint.rule,
                                        content: k, tile: tile, toUser: toUser))
        if grouped { output.commands.append(.endGroup) }
    }
}
