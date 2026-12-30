/**
 * @file Markers.swift
 * @brief 实现 SVG 路径顶点切向角计算、`<marker>` 放置与 `context-fill`/`context-stroke` 画笔传递。
 */

import Foundation
import GraphicsCore

struct MarkerReference {
    let owner: SceneBuilder?
    let id: Int
}

/**
 * @brief 路径子段上的单个顶点及其入射/出射切向角信息。
 */
private struct Vertex {
    /// @brief 顶点在路径用户空间中的二维坐标。
    let point: Point2D
    /// @brief 进入该顶点的切向角（弧度）；无有效入向段时为 `nil`。
    var incoming: Double?
    /// @brief 离开该顶点的切向角（弧度）；无有效出向段时为 `nil`。
    var outgoing: Double?
    /// @brief 是否为圆弧细分产生的合成中间顶点（不放置标记）。
    var synthetic = false

    /// @brief 根据入向与出向切向角角平分线计算得到的自动朝向角（弧度）。
    var angle: Double {
        guard let a = incoming else { return outgoing ?? 0 }
        guard let b = outgoing else { return a }
        let turn = atan2(sin(b - a), cos(b - a))
        // Opposite tangents have two bisectors. Choose the same side of
        // the outgoing tangent regardless of the atan2 branch cut.
        if abs(abs(turn) - .pi) <= 4 * Double.pi.ulp { return b + .pi / 2 }
        return a + turn / 2
    }
}

// Stroke-width markers use the host pen's units. Only transform directions:
// the vertex and the reference point must still coincide in local space.
private struct MarkerPen {
    let toPen: Affine2D
    let toLocal: Affine2D
    let handedness: Double

    init(_ transform: Affine2D) throws {
        toPen = transform
        toLocal = try Geometry64.inverse(transform)
        let x = max(abs(transform.a), abs(transform.b))
        let y = max(abs(transform.c), abs(transform.d))
        handedness = (transform.a / x) * (transform.d / y) < (transform.b / x) * (transform.c / y) ? -1 : 1
    }

    func direction(_ angle: Double) -> Double {
        let c = cos(angle), s = sin(angle)
        return atan2(toPen.b * c + toPen.d * s, toPen.a * c + toPen.c * s)
    }
}

extension SceneBuilder {
    /**
     * @brief 遍历路径各子路径顶点并在起点、中点与终点放置对应的 SVG 标记。
     *
     * @param path 待放置标记的路径元素序列。
     * @param ignored 需跳过标记绘制的合成顶点索引集合（如圆弧拆分的内部段）。
     * @param ids 依次对应 `marker-start`、`marker-mid`、`marker-end` 的节点索引三元组。
     * @param width 宿主路径的描边宽度（用于 `markerUnits="strokeWidth"` 缩放）。
     * @param nonScaling 宿主描边是否在根视口中保持宽度。
     * @param context 宿主路径的解析画笔，用于供标记内部 `context-fill`/`context-stroke` 引用。
     * @param patterns 宿主路径使用的填充/描边图案节点映射。
     * @param user 当前用户坐标系的参考尺寸。
     * @param world 当前路径到输出空间的累计仿射变换。
     * @throws 当任务取消、标记属性非法或展开标记子树失败时抛出错误。
     */
    func drawMarkers(_ path: [PathElement2D], ignored: Set<Int>, ids: [MarkerReference?], width: Double,
                     nonScaling: Bool, context: Paint?, patterns: [String: PaintBinding], user: Size2D, world: Affine2D,
                     generatedShape: Bool) throws {
        let usesPen = nonScaling && ids.contains { id in
            guard let id else { return false }
            return (id.owner ?? self).document.nodes[id.id].attributes["markerUnits"] != "userSpaceOnUse"
        }
        let transform = try strokePen(world, nonScaling: usesPen)
        let pen = try transform == .identity ? nil : MarkerPen(transform)
        var vertices: [Vertex] = []
        var firstSubpath = true
        var closed = false
        func flush(finalSubpath: Bool = false) throws {
            guard !vertices.isEmpty else { return }
            var direction: Double?
            for i in vertices.indices.reversed() {
                direction = vertices[i].outgoing ?? direction
                vertices[i].outgoing = direction
            }
            // Only closepath joins the endpoint directions. Keep both
            // placements and their original start/mid/end roles.
            if closed {
                vertices[0].incoming = vertices.reversed().lazy.compactMap(\.incoming).first
                vertices[vertices.count - 1].outgoing = vertices[0].outgoing
            }
            direction = nil
            for i in vertices.indices {
                direction = vertices[i].incoming ?? direction
                vertices[i].incoming = direction
                let v = vertices[i]
                if v.synthetic { continue }
                let start = firstSubpath && i == 0
                let end = finalSubpath && i == vertices.count - 1
                if let id = ids[start ? 0 : end ? 2 : 1] {
                    try marker(id, at: v, start: start, width: width, pen: pen, context: context, patterns: patterns, user: user, world: world)
                }
                if start && end, let id = ids[2] {
                    try marker(id, at: v, start: false, width: width, pen: pen, context: context, patterns: patterns, user: user, world: world)
                }
            }
            firstSubpath = false
            vertices.removeAll(keepingCapacity: true)
        }
        for (i, element) in path.enumerated() {
            if i.isMultiple(of: 512) { try Task.checkCancellation() }
            if case .move(let p) = element {
                try flush()
                closed = false
                vertices.append(Vertex(point: p))
                continue
            }
            guard let start = vertices.last?.point, let first = vertices.first else { continue }
            let end: Point2D, controls: [Point2D]
            closed = false
            switch element {
            case .move: continue
            case .line(let p): end = p; controls = []
            case .quad(let c, let p): end = p; controls = [c]
            case .cubic(let a, let b, let p): end = p; controls = [a, b]
            case .close:
                closed = true
                // The last Bézier on a rounded basic shape already closes
                // its equivalent path. The bookkeeping close adds no vertex.
                if generatedShape && start == first.point { continue }
                end = first.point
                controls = []
            }
            if let q = (controls + [end]).first(where: { $0 != start }) {
                vertices[vertices.count - 1].outgoing = atan2(q.y - start.y, q.x - start.x)
            }
            let q = (controls.reversed() + [start]).first { $0 != end }
            vertices.append(Vertex(point: end, incoming: q.map { atan2(end.y - $0.y, end.x - $0.x) },
                                   synthetic: ignored.contains(i)))
        }
        try flush(finalSubpath: true)
    }

    /**
     * @brief 在单个顶点位置解析 `<marker>` 几何参数、展开其内容并发射放置变换命令。
     *
     * @param reference `<marker>` 元素在文档中的节点索引。
     * @param v 目标顶点及其切向角信息。
     * @param start 是否放置整条路径的起点标记（用于 `auto-start-reverse` 方向翻转）。
     * @param width 宿主路径的描边宽度。
     * @param pen 非缩放描边使用的视口方向和逆映射。
     * @param context 宿主路径的解析画笔。
     * @param patterns 宿主路径的图案映射。
     * @param user 当前用户坐标系的参考尺寸。
     * @param world 当前路径到输出空间的累计仿射变换。
     * @throws 当方向、长度或视口映射解析失败，或超出预算时抛出错误。
     */
    private func marker(_ reference: MarkerReference, at v: Vertex, start: Bool, width: Double, pen: MarkerPen?,
                        context: Paint?, patterns: [String: PaintBinding], user: Size2D, world: Affine2D) throws {
        if let owner = reference.owner {
            let child = try patternBuilder(from: owner)
            child.activeExternalDocuments.insert(document.source)
            try child.marker(MarkerReference(owner: nil, id: reference.id), at: v, start: start,
                             width: width, pen: pen, context: context, patterns: patterns, user: user, world: world)
            try adoptExternal(child)
            output.commands += child.output.commands
            return
        }
        let id = reference.id
        try gradients.charge()
        guard !ancestors.contains(id) else { return }
        let node = document.nodes[id], a = node.attributes
        let userSpace = a["markerUnits"] == "userSpaceOnUse"
        let scale = userSpace ? 1 : width
        let markerPen = userSpace ? nil : pen
        let w = try svgLength(a["markerWidth"], basis: user.width, viewport: user, fallback: 3)
        let h = try svgLength(a["markerHeight"], basis: user.height, viewport: user, fallback: 3)
        guard w > 0, h > 0, scale > 0 else { return }
        let box = try svgViewBox(a["viewBox"])
        if box?.size.isEmptyViewBox == true { return }
        var oriented = v
        if let markerPen {
            // Bisect the transformed tangents, not the local angles.
            oriented.incoming = v.incoming.map(markerPen.direction)
            oriented.outgoing = v.outgoing.map(markerPen.direction)
        }
        let angle: Double
        switch a["orient"] ?? "0" {
        case "auto": angle = oriented.angle
        case "auto-start-reverse": angle = oriented.angle + (start ? .pi : 0)
        case let value:
            let units = [("deg", Double.pi / 180), ("grad", .pi / 200), ("rad", 1.0), ("turn", 2 * .pi)]
            let unit = units.first { value.hasSuffix($0.0) } ?? ("", .pi / 180)
            guard let n = Double(value.dropLast(unit.0.count)), n.isFinite else { throw SVGError.invalidGeometry }
            angle = markerPen?.direction(n * unit.1) ?? (n * unit.1)
        }
        let size = Size2D(width: w, height: h)
        let basis = box?.size ?? size
        let map = try box.map { try svgMapping($0, size, a["preserveAspectRatio"]) } ?? .identity
        // With no viewBox, reference percentages use the referencing viewport,
        // while marker content still uses the marker's own viewport.
        let referenceBasis = box?.size ?? user
        let ref = try map.map(Point2D(
            svgReferenceLength(a["refX"], near: "left", far: "right", basis: referenceBasis.width, viewport: basis),
            svgReferenceLength(a["refY"], near: "top", far: "bottom", basis: referenceBasis.height, viewport: basis)
        ))
        let c = cos(angle) * scale, s = sin(angle) * scale
        let sign = markerPen?.handedness ?? 1
        var basisMap = Affine2D(a: c, b: s, c: -s * sign, d: c * sign, tx: 0, ty: 0)
        if let markerPen { basisMap = try Geometry64.compose(markerPen.toLocal, basisMap) }
        let local = Affine2D(a: basisMap.a, b: basisMap.b, c: basisMap.c, d: basisMap.d,
                             tx: v.point.x - basisMap.a * ref.x - basisMap.c * ref.y,
                             ty: v.point.y - basisMap.b * ref.x - basisMap.d * ref.y)
        let global = try Geometry64.compose(world, local)
        let k = key(a["id"] ?? node.key)
        let source = MarkerContext(paint: context, patterns: patterns, placement: local)
        let visible = try gradients.style(id).showsOverflow
        let area = Rect2D(origin: .zero, size: size)
        if !visible { try reserve(area, in: global) }
        let child = try expand(id, key: k, user: basis, mapping: map, placement: global,
                               target: visible ? nil : area, context: source)
        output.commands.append(.push(key("marker-placement"), local))
        output.commands += try visible ? child.commands : cropped(child.commands, to: area)
        output.commands.append(.pop)
    }
}

/**
 * @brief 标记展开期间保存的宿主绘制上下文，用于解析 `context-fill` 与 `context-stroke`。
 *
 * 标记场景使用局部坐标。渐变和图案逆向复合放置变换与内部变换，
 * 使画刷继续锚定在宿主图形的用户空间中。
 */
struct MarkerContext {
    /// @brief 宿主图形已解析的画笔（包含填充与描边）。
    let paint: Paint?
    /// @brief 宿主图形上使用的图案属性映射（键为 `"fill"` 或 `"stroke"`）。
    let patterns: [String: PaintBinding]
    /// @brief 从标记局部坐标到宿主图形用户空间的放置变换矩阵。
    let placement: Affine2D

    /**
     * @brief 解析标记内部图元引用的宿主上下文填充或描边画笔。
     *
     * @param fill 为 `true` 时取 `context-fill`，否则取 `context-stroke`。
     * @param world 标记内部图元相对于标记局部坐标系的累计仿射变换。
     * @return 变换至当前图元坐标空间的画笔；若宿主对应通道为空则返回 `nil`。
     * @throws 当变换求逆失败时抛出错误。
     */
    func brush(fill: Bool, world: Affine2D) throws -> Brush? {
        if case .tile? = patterns[fill ? "fill" : "stroke"] { throw SVGError.unsupported("context pattern") }
        let source = fill ? paint?.fill : paint?.stroke
        guard case let .gradient(g) = source else { return source }
        let inverse = try Geometry64.inverse(Geometry64.compose(placement, world))
        return try .gradient(g.relocated(inverse))
    }

    func pattern(_ channel: String) -> PatternTile? {
        guard case let .tile(tile)? = patterns[channel] else { return nil }
        return tile
    }
}
