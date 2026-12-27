import struct GraphicsCore.Point2D
import struct GraphicsCore.Size2D
import struct GraphicsCore.Rect2D
import struct GraphicsCore.Affine2D
/**
 * @file EBookSVGMarkers.swift
 * @brief 解析 SVG `<marker>` 定义并记录原始路径顶点与切线朝向，用于计算标记的摆放变换。
 */

import PublicationCore
import EBookStyles
import Foundation

/**
 * @brief SVG 路径标记（`<marker>`）解析与定位工具。
 *
 * 负责解析 `<marker>` 定义、展开 `marker` 简写呈现属性，并计算路径各顶点处的
 * 标记尺寸、参考原点及仿射变换，同时不将标记内容纳入阅读顺序目标。
 */
struct EBookSVGMarkers {
    /// @brief SVG 资源解析作用域类型别名。
    typealias Scope = EBookSVGResources.Scope
    /// @brief 章节 DOM 元素类型别名。
    typealias Element = EBookChapter.Element
    /// @brief 三个独立标记属性名列表（起点、中间顶点、终点）。
    static let properties = ["marker-start", "marker-mid", "marker-end"]

    /**
     * @brief 将 SVG 呈现属性中的 `marker` 简写展开为缺失的 `marker-start`/`marker-mid`/`marker-end`。
     *
     * @param attributes 元素原始呈现属性字典。
     * @return 展开后的属性字典；若不含 `marker` 简写则原样返回。
     */
    static func presentationAttributes(_ attributes: [String: String]) -> [String: String] {
        guard let marker = attributes["marker"] else { return attributes }
        var resolved = attributes
        for property in properties where resolved[property] == nil { resolved[property] = marker }
        return resolved
    }

    /**
     * @brief 已解析的单个 `<marker>` 元素定义及其计算样式。
     */
    struct Definition {
        /// @brief 指向该 `<marker>` 的资源引用。
        let reference: EBookReference
        /// @brief `<marker>` 所属文档的作用域。
        let scope: Scope
        /// @brief `<marker>` 对应的章节元素节点。
        let element: Element
        /// @brief 合并呈现属性与 CSS 声明后的样式字典。
        let style: [String: String]

        /**
         * @brief 计算标记视口尺寸（`markerWidth` × `markerHeight`，默认均为 `3`）。
         *
         * @param viewport 百分比换算所相对的父级 SVG 视口尺寸。
         * @return 宽高均为正数时的标记尺寸；若无效或非正则返回 `nil`。
         */
        func size(in viewport: Size2D) -> Size2D? {
            let width = EBookFixedPage.length(style["markerWidth"] ?? style["markerwidth"] ?? "3", relative: viewport.width)
            let height = EBookFixedPage.length(style["markerHeight"] ?? style["markerheight"] ?? "3", relative: viewport.height)
            guard let width, let height, width > 0, height > 0 else { return nil }
            return Size2D(width: width, height: height)
        }

        /**
         * @brief 解析标记在自身参考框内的锚点坐标（`refX`、`refY`）。
         *
         * 支持 `left`/`right`/`top`/`bottom`/`center` 关键字及长度/百分比值。
         *
         * @param box 标记自身的视口或 `viewBox` 参考矩形。
         * @return 锚点坐标；属性无法解析时返回 `nil`。
         */
        func origin(in box: Rect2D) -> Point2D? {
            func coordinate(_ value: String, origin: Double, extent: Double, start: String, end: String) -> Double? {
                switch value {
                case start: return origin
                case "center": return origin + extent / 2
                case end: return origin + extent
                default:
                    return EBookFixedPage.length(value, relative: extent).map {
                        $0 + (value.hasSuffix("%") ? origin : 0)
                    }
                }
            }
            guard let x = coordinate(style["refX"] ?? style["refx"] ?? "0", origin: box.minX, extent: box.width,
                                     start: "left", end: "right"),
                  let y = coordinate(style["refY"] ?? style["refy"] ?? "0", origin: box.minY, extent: box.height,
                                     start: "top", end: "bottom") else { return nil }
            return Point2D(x: x, y: y)
        }

        /**
         * @brief 计算标记在指定路径顶点处的最终仿射变换。
         *
         * 根据 `markerUnits`（`strokeWidth` / `userSpaceOnUse`）、`orient`（固定角度、`auto` 或
         * `auto-start-reverse`）以及 `vector-effect="non-scaling-stroke"` 生成变换矩阵。
         *
         * @param vertex 目标路径顶点及其切线角、属性位置。
         * @param strokeWidth 宿主路径的描边宽度。
         * @param host 宿主路径到绘制坐标系的仿射变换。
         * @param nonScalingStroke 宿主路径是否启用了非缩放描边。
         * @return 标记绘制所需的仿射变换；单位、角度无效或缩放非正时返回 `nil`。
         */
        func transform(for vertex: Vertex, strokeWidth: Double, into host: Affine2D,
                       nonScalingStroke: Bool) -> Affine2D? {
            let units = style["markerUnits"] ?? style["markerunits"] ?? "strokeWidth"
            let scale: Double
            switch units {
            case "strokeWidth": scale = strokeWidth
            case "userSpaceOnUse": scale = 1
            default: return nil
            }
            let orientation = style["orient"] ?? "0"
            let angle: Double
            switch orientation {
            case "auto": angle = vertex.angle
            case "auto-start-reverse": angle = vertex.angle + (vertex.property == "marker-start" ? .pi : 0)
            default:
                guard let fixed = EBookFixedPage.transformAngle(orientation[...]) else { return nil }
                angle = fixed
            }
            guard scale > 0 else { return nil }
            if nonScalingStroke, units == "strokeWidth" {
                let origin = vertex.point.applying(host)
                let heading = atan2(host.b * cos(angle) + host.d * sin(angle),
                                    host.a * cos(angle) + host.c * sin(angle))
                let handedness: Double = host.a * host.d - host.b * host.c < 0 ? -1 : 1
                return Affine2D(translationX: origin.x, y: origin.y)
                    .rotated(by: heading).scaledBy(x: scale, y: scale * handedness)
            }
            return Affine2D(translationX: vertex.point.x, y: vertex.point.y)
                .rotated(by: angle).scaledBy(x: scale, y: scale).concatenating(host)
        }
    }

    /// @brief 当前页面所属的 SVG 解析作用域。
    let page: Scope
    /// @brief 可选的外部 SVG 资源加载器。
    let resources: EBookSVGResources?

    /**
     * @brief 解析 `marker-start`/`marker-mid`/`marker-end` 属性值指向的 `<marker>` 定义。
     *
     * @param value 包含 `url(...)` 引用的标记属性值。
     * @return 解析成功的标记定义；URL 无效、未命中或目标非 `<marker>` 时返回 `nil`。
     */
    func definition(for value: String?) -> Definition? {
        guard let value, let address = EBookCSS.address(in: value[...]),
              address.rest.allSatisfy(\.isWhitespace),
              let reference = EBookReference(href: address.url, from: page.chapter.reference.path),
              let fragment = reference.fragment else { return nil }
        let scope: Scope
        if reference.path == page.chapter.reference.path { scope = page }
        else {
            guard let document = try? resources?.document(for: reference) else { return nil }
            scope = document.scope
        }
        guard let element = scope.chapter.element(withFragment: fragment),
              element.name == "marker", element.namespace == EBookMarkup.svgNamespace else { return nil }
        return Definition(reference: reference, scope: scope, element: element, style: scope.properties(of: element))
    }

    /**
     * @brief 路径上用于放置单个标记的顶点描述。
     */
    struct Vertex {
        /// @brief 顶点在路径局部坐标系中的位置。
        let point: Point2D
        /// @brief 顶点处计算得到的角平分线或切线朝向弧度。
        let angle: Double
        /// @brief 该顶点对应的标记属性名（`"marker-start"`、`"marker-mid"` 或 `"marker-end"`）。
        let property: String
    }

    /**
     * @brief 在解析 SVG 路径命令时记录原始作者定义的顶点与出入切线方向。
     *
     * Core Graphics 会将圆弧细分为多段三次贝塞尔曲线，但这些细分产生的人造节点不应
     * 触发标记绘制，因此需要独立于 `BookPath` 追踪作者原始段与顶点。
     */
    final class Path {
        /**
         * @brief 子路径中的单个原始几何段。
         */
        private struct Segment {
            /// @brief 当前段的终点坐标。
            let end: Point2D
            /// @brief 段起点处的出射切线弧度；退化为零长度时为 `nil`。
            let outgoing: Double?
            /// @brief 段终点处的入射切线弧度；退化为零长度时为 `nil`。
            let incoming: Double?
        }
        /**
         * @brief 由一次 `move(to:)` 开启的连续子路径。
         */
        private struct Subpath {
            /// @brief 子路径的起始点。
            let start: Point2D
            /// @brief 组成子路径的几何段序列。
            var segments: [Segment] = []
            /// @brief 标记该子路径是否已显式闭合。
            var closed = false
        }
        /// @brief 已记录的所有子路径集合。
        private var subpaths: [Subpath] = []
        /// @brief 当前活动子路径的末端位置。
        private var current: Point2D { subpaths.last!.segments.last?.end ?? subpaths.last!.start }

        /**
         * @brief 以给定起点开启一段新的子路径。
         *
         * @param point 新子路径的起始点。
         */
        func move(to point: Point2D) { subpaths.append(Subpath(start: point)) }

        /**
         * @brief 向当前子路径追加一段具有显式出射与入射切线角的几何段。
         *
         * @param end 段终点坐标。
         * @param outgoing 起点出射切线弧度。
         * @param incoming 终点入射切线弧度。
         */
        func append(to end: Point2D, outgoing: Double?, incoming: Double?) {
            if let last = subpaths.last, last.closed { move(to: last.start) }
            subpaths[subpaths.count - 1].segments.append(Segment(end: end, outgoing: outgoing, incoming: incoming))
        }

        /**
         * @brief 追加一条从当前点到目标终点的直线段。
         *
         * @param end 直线段终点坐标。
         */
        func line(to end: Point2D) {
            let direction = Self.direction(from: current, to: end)
            append(to: end, outgoing: direction, incoming: direction)
        }

        /**
         * @brief 追加一条贝塞尔曲线段，并依据首个/末个非重合控制点推导出入切线方向。
         *
         * @param end 曲线终点坐标。
         * @param controls 按序排列的控制点列表。
         */
        func curve(to end: Point2D, controls: [Point2D]) {
            let start = current
            let outgoing = (controls + [end]).lazy.compactMap { Self.direction(from: start, to: $0) }.first
            let incoming = (Array(controls.reversed()) + [start]).lazy.compactMap { Self.direction(from: $0, to: end) }.first
            append(to: end, outgoing: outgoing, incoming: incoming)
        }

        /**
         * @brief 闭合当前未闭合的子路径，连接回子路径起点。
         */
        func close() {
            guard let last = subpaths.last, !last.closed else { return }
            line(to: last.start)
            subpaths[subpaths.count - 1].closed = true
        }

        /**
         * @brief 按照 SVG 规范为椭圆或圆形记录四个象限弧段及闭合子路径。
         *
         * @param box 椭圆的外接矩形；为空时忽略。
         */
        func ellipse(_ box: Rect2D) {
            guard !box.isEmpty else { return }
            let first = Point2D(x: box.maxX, y: box.midY)
            move(to: first)
            append(to: Point2D(x: box.midX, y: box.maxY), outgoing: .pi / 2, incoming: .pi)
            append(to: Point2D(x: box.minX, y: box.midY), outgoing: .pi, incoming: -.pi / 2)
            append(to: Point2D(x: box.midX, y: box.minY), outgoing: -.pi / 2, incoming: 0)
            append(to: first, outgoing: 0, incoming: .pi / 2)
            subpaths[subpaths.count - 1].closed = true
        }

        /**
         * @brief 按照 SVG 规范为直角或圆角矩形记录原始边、圆角弧段及闭合子路径。
         *
         * @param box 矩形边界框；为空时忽略。
         * @param rx 水平圆角半径。
         * @param ry 垂直圆角半径。
         */
        func rectangle(_ box: Rect2D, rx: Double, ry: Double) {
            guard !box.isEmpty else { return }
            if rx == 0 || ry == 0 {
                move(to: box.origin)
                line(to: Point2D(x: box.maxX, y: box.minY))
                line(to: Point2D(x: box.maxX, y: box.maxY))
                line(to: Point2D(x: box.minX, y: box.maxY))
                close()
                return
            }
            let first = Point2D(x: box.minX + rx, y: box.minY)
            move(to: first)
            line(to: Point2D(x: box.maxX - rx, y: box.minY))
            append(to: Point2D(x: box.maxX, y: box.minY + ry), outgoing: 0, incoming: .pi / 2)
            line(to: Point2D(x: box.maxX, y: box.maxY - ry))
            append(to: Point2D(x: box.maxX - rx, y: box.maxY), outgoing: .pi / 2, incoming: .pi)
            line(to: Point2D(x: box.minX + rx, y: box.maxY))
            append(to: Point2D(x: box.minX, y: box.maxY - ry), outgoing: .pi, incoming: -.pi / 2)
            line(to: Point2D(x: box.minX, y: box.minY + ry))
            append(to: first, outgoing: -.pi / 2, incoming: 0)
            subpaths[subpaths.count - 1].closed = true
        }

        /**
         * @brief 计算从起点指向终点的方向角（弧度）。
         *
         * @param start 起点坐标。
         * @param end 终点坐标。
         * @return 两点不重合时返回 `atan2` 角度，重合时返回 `nil`。
         */
        private static func direction(from start: Point2D, to end: Point2D) -> Double? {
            start == end ? nil : atan2(end.y - start.y, end.x - start.x)
        }

        /**
         * @brief 汇总所有子路径的顶点、朝向角以及对应的标记属性类型。
         *
         * 会按 SVG 2 规范处理零长度段的方向回退与首尾闭合角平分线；若整条路径仅含
         * 单个顶点，则同时产出 `marker-start` 与 `marker-end` 两个顶点记录。
         *
         * @return 按路径顺序排列的标记顶点列表。
         */
        func vertices() -> [Vertex] {
            var points: [(Point2D, Double)] = []
            for subpath in subpaths {
                let segments = subpath.segments
                var following = Array<Double?>(repeating: nil, count: segments.count)
                var next: Double?
                for index in segments.indices.reversed() {
                    following[index] = next
                    next = segments[index].outgoing ?? next
                }
                let initial = next
                let final = segments.reversed().lazy.compactMap(\.incoming).first
                var preceding: Double?
                var incoming = subpath.closed ? final : nil
                var point = subpath.start
                func angle(_ incoming: Double?, _ outgoing: Double?) -> Double {
                    guard let incoming, let outgoing else { return incoming ?? outgoing ?? 0 }
                    let change = outgoing - incoming
                    return incoming + atan2(sin(change), cos(change)) / 2
                }
                for (index, segment) in segments.enumerated() {
                    let outgoing = segment.outgoing ?? preceding ?? following[index]
                    points.append((point, angle(incoming, outgoing)))
                    preceding = segment.incoming ?? preceding
                    incoming = segment.incoming ?? following[index] ?? preceding
                    point = segment.end
                }
                points.append((point, angle(incoming, subpath.closed ? initial : nil)))
            }
            return points.enumerated().flatMap { index, value -> [Vertex] in
                if points.count == 1 {
                    return ["marker-start", "marker-end"].map { Vertex(point: value.0, angle: value.1, property: $0) }
                }
                let property = index == 0 ? "marker-start" : index == points.count - 1 ? "marker-end" : "marker-mid"
                return [Vertex(point: value.0, angle: value.1, property: property)]
            }
        }
    }
}
