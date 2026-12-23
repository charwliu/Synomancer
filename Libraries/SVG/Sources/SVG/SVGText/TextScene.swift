/**
 * @file TextScene.swift
 * @brief 实现 SVG `<text>` 与 `<textPath>` 的文本布局调度、装饰绘制、裁剪轮廓、命中区域及无障碍标签生成。
 */

import Foundation
import CSS
import GraphicsCore

extension SceneBuilder {
    /**
     * @brief 解析 `<textPath>` 元素引用的目标 `<path>` 几何度量及其起始弧长偏移。
     *
     * @param id `<textPath>` 元素在 `document.nodes` 中的索引。
     * @return 由变换后路径弧长度量器与 `startOffset` 长度值组成的二元组。
     * @throws SVGError 当引用为外部资源、目标缺失、循环引用、属性不受支持、路径段数超限或路径长度为零时抛出。
     */
    private func textPath(_ id: Int) throws -> (PathMeasure, Double) {
        let node = document.nodes[id]
        guard let ref = node.href, ref.hasPrefix("#") else { throw SVGError.forbiddenResource }
        guard let target = document.ids[String(ref.dropFirst())] else { throw SVGError.missingResource(ref) }
        guard target != id else { throw SVGError.cyclicReference }
        guard document.nodes[target].name == "path", let path = document.nodes[target].geometry,
              (node.attributes["method"] ?? "align") == "align",
              (node.attributes["side"] ?? "left") == "left" else { throw SVGError.unsupported("textPath") }
        guard path.count <= segments else { throw SVGError.limitExceeded }
        segments -= path.count
        let transform = try svgTransform(gradients.style(target)["transform"]?.tokens)
        let measure = try PathMeasure(path.map { $0.mapped(transform) }, tolerance: 0.05)
        guard measure.length > 0 else { throw SVGError.invalidGeometry }
        let offset = try svgLength(node.attributes["startOffset"], basis: measure.length, viewport: viewport.size)
        return (measure, offset)
    }

    /**
     * @brief 收集、塑形并绘制指定 `<text>` 节点子树，向场景输出字形、装饰线、命中区域及无障碍文本标签。
     *
     * @param id `<text>` 元素在 `document.nodes` 中的索引。
     * @param root 当前渲染实例对应的 DOM 子树根节点索引。
     * @param style `<text>` 元素的 CSS 计算样式。
     * @param user 当前视口的用户坐标尺寸。
     * @param world 当前 `<text>` 元素到世界空间的仿射变换。
     * @param instance 当前场景实例标识，用于命中记录与无障碍标签归属。
     * @param link 从外层 `<a>` 元素继承的超链接地址（如有）。
     * @return 所有可见文本片段合并后的用户空间包围盒；若无可见文本则返回 `nil`。
     * @throws SVGError 当缺少文本提供器、片段边界切分字素簇、样式/路径/锚点不受支持或资源超限时抛出。
     */
    func drawText(_ id: Int, root: Int, style: CSSComputedStyle, user: Size2D, world: Affine2D,
                  instance: SVGInstance, link: String?) throws -> Rect2D? {
        let content = TextContent(self, root: root, user: user)
        let base = try FontRequest(descriptor: .init(families: ["serif"]), size: 16, style: .normal,
                                   language: nil, script: nil, features: FontFeatures([:]), orientation: .horizontal)
        try content.collect(id, style: style, parent: base, path: nil, link: link, preserve: false)
        guard !content.parts.isEmpty else { return nil }
        try gradients.charge(content.positions.count)
        guard let text else { throw SVGError.unsupported("text provider") }
        let map = TextIndexMap(content.value)
        // Never let a span/style or absolute positioning boundary split the
        // grapheme that Core Text will shape and expose to selection.
        for part in content.parts.dropFirst() {
            let i = part.range.lowerBound
            let edge = try map.range(i..<i, in: .unicodeScalar)
            guard try map.caret(at: edge, affinity: .upstream) == edge else {
                throw SVGError.unsupported("split text grapheme")
            }
        }
        var cursor = Point2D.zero
        var line: (PathMeasure, Double)?
        var pathID: Int?
        var bounds: Rect2D?
        // A change of style does not end an anchored chunk. Shape each styled
        // fragment once, and share its advance with the positioning pass.
        var prepared: [Int: TextSnapshot] = [:]
        var anchorShift: [Int: Double] = [:]
        if let shaper = text as? any SVGTextShaper {
            var first = 0
            while first < content.parts.count {
                let start = content.parts[first]
                var end = first + 1
                while end < content.parts.count {
                    let next = content.parts[end]
                    let p = content.positions[next.range.lowerBound]
                    if next.pathID != start.pathID || p.x != nil || p.y != nil { break }
                    end += 1
                }
                let anchor = start.style["text-anchor"]?.tokens ?? "start"
                if end > first + 1 && (anchor == "middle" || anchor == "end") {
                    var advance = 0.0
                    for index in first..<end {
                        let item = content.parts[index]
                        let input = try map.range(item.range, in: .unicodeScalar)
                        let snapshot = try shaper.shape(input, font: item.font)
                        prepared[index] = snapshot
                        for run in snapshot.runs {
                            advance += run.glyphs.reduce(0.0) { $0 + $1.advance.x }
                        }
                        advance += content.positions[item.range].reduce(0.0) { $0 + ($1.dx ?? 0) }
                    }
                    advance -= content.positions[start.range.lowerBound].dx ?? 0
                    anchorShift[first] = anchor == "end" ? advance : advance / 2
                }
                first = end
            }
        }
        for (index, part) in content.parts.enumerated() {
            try Task.checkCancellation()
            if part.pathID != pathID {
                pathID = part.pathID
                line = try pathID.map(textPath)
                cursor = .zero
            }
            let input = try map.range(part.range, in: .unicodeScalar)
            let placements = try part.range.map { i -> SVGTextPlacement in
                let p = content.positions[i]
                let first = i == part.range.lowerBound
                let point = try map.range(i..<i, in: input.unit)
                let x = first ? (p.x ?? cursor.x) - (anchorShift[index] ?? 0) : p.x
                return SVGTextPlacement(point: point, x: x,
                                        y: p.y ?? (first ? cursor.y : nil), dx: p.dx, dy: p.dy, radians: p.radians)
            }
            let anchor: SVGTextAnchor
            switch part.style["text-anchor"]?.tokens ?? "start" {
            case "start": anchor = .start
            case "middle": anchor = .middle
            case "end": anchor = .end
            default: throw SVGError.unsupported("text-anchor")
            }
            let request = SVGTextRequest(font: part.font, input: input, style: part.style, positions: placements,
                                         baseline: cursor.y, anchor: prepared[index] == nil ? anchor : .start,
                                         path: line?.0, startOffset: line?.1 ?? 0)
            let layout = try prepared.removeValue(forKey: index).map { try request.positioned($0) }
                ?? text.layout(request)
            guard layout.geometry.mapping.coverage == input else { throw SVGError.invalidGeometry }
            if let next = layout.next { cursor = next }
            else if let last = layout.geometry.mapping.carets.last(where: { $0.point.bounds.lowerBound == part.range.upperBound }) {
                cursor = last.position
            }
            guard !layout.text.runs.isEmpty, (part.style["visibility"]?.tokens ?? "visible") == "visible" else { continue }
            try fonts.retain(layout.text)
            let path = try outlines(layout.text)
            guard !path.isEmpty else { continue }
            let measure = try PathMeasure(path, tolerance: 0.05)
            bounds = try bounds.map { try $0.union(measure.bounds) } ?? measure.bounds
            let inverse = try Geometry64.inverse(world)
            let hit = SVGHit(instance: instance, link: part.link, text: nil)
            if output.clipping {
                let paint = try Paint(fill: .color(white()))
                output.commands.append(.path(path, paint: paint, nonScalingStroke: false))
                output.regions.append(Region(inverse: inverse, measure: measure, rule: .nonZero, hit: hit))
                continue
            }
            guard let paint = try part.style.svgPaint(user, bounds: measure.bounds, resolver: gradients, patterns: [:],
                                                      context: output.context, world: world) else { continue }
            let groupIndex = try part.node == id ? nil : reserveGroup(part.style)
            let start = output.regions.count
            let decorations = try part.style.decorations()
            let foreground = try decorations.isEmpty ? [] :
                drawDecorations(decorations, text: layout.text, style: part.style, user: user)
            output.commands.append(.glyphs(layout, paint: paint))
            output.commands.append(contentsOf: foreground)
            if part.style["pointer-events"]?.tokens != "none" {
                output.regions.append(Region(inverse: inverse, measure: measure, rule: paint.rule, hit: hit,
                                             text: layout.geometry))
            }
            if let index = groupIndex {
                try finishGroup(index, style: part.style, bounds: measure.bounds, user: user, world: world, start: start)
                output.commands.append(.endGroup)
            }
        }
        if let bounds {
            output.labels.append(.init(instance: instance, label: document.nodes[id].attributes["aria-label"] ?? content.value,
                                       role: "text", bounds: try world.enclosing(bounds)))
        }
        return bounds
    }
}
