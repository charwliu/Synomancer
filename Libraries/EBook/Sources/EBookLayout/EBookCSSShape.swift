import enum GraphicsCore.FillRule
import struct GraphicsCore.Point2D
import struct GraphicsCore.Size2D
import struct GraphicsCore.Rect2D
import struct GraphicsCore.Affine2D
/**
 * @file EBookCSSShape.swift
 * @brief 实现裁切坐标解析上下文与 CSS `shape()` 函数路径的语法解析和矢量路径求值。
 */

import EBookStyles
import Foundation

/**
 * @brief 为裁切形状、圆角与遮罩提供相对长度和位置解析的坐标上下文。
 */
struct EBookClipCoordinates {
    /// @brief 当前页面视口尺寸（用于解析 `vw`/`vh` 等视口单位）。
    let pageViewport: Size2D
    /// @brief 当前元素的字体 `em` 基准尺寸。
    let em: Double
    /// @brief 书写方向是否为从右到左（影响逻辑锚点映射）。
    let rightToLeft: Bool

    /**
     * @brief 解析 CSS 长度或百分比度量值。
     *
     * @param value CSS 度量对象。
     * @param relative 百分比计算所相对的参考轴长度。
     * @return 解析得到的逻辑点数值。
     */
    func length(_ value: EBookCSSMeasurement, relative: Double) -> Double {
        value.resolve(relative: relative, em: em, viewport: pageViewport)
    }

    /**
     * @brief 解析单个坐标轴上的位置锚点。
     *
     * @param anchor 位置锚点描述。
     * @param relative 该轴方向上的可用参考长度。
     * @return 沿该轴的偏移坐标。
     */
    func position(_ anchor: EBookMaskImage.Position.Anchor, relative: Double) -> Double {
        anchor.offset(freeSpace: relative, em: em, viewport: pageViewport, rightToLeft: rightToLeft)
    }

    /**
     * @brief 在给定参考盒尺寸内解析二维 CSS 位置。
     *
     * @param position 二维位置描述。
     * @param box 参考盒尺寸。
     * @return 参考盒局部坐标系下的二维点。
     */
    func position(_ position: EBookMaskImage.Position, in box: Size2D) -> Point2D {
        Point2D(x: self.position(position.x, relative: box.width),
                y: self.position(position.y, relative: box.height))
    }
}

/**
 * @brief 在参考盒局部坐标系中求值的 CSS `shape()` 矢量路径描述。
 *
 * 支持 `from` 起点、`nonzero`/`evenodd` 填充规则以及 `move`、`line`、`hline`、
 * `vline`、`curve`、`smooth`、`arc`、`close` 路径命令。
 */
struct EBookCSSShape {
    /**
     * @brief 控制点相对偏移所参照的原点类型（`from start` / `from end` / `from origin`）。
     */
    private enum Origin: String {
        /// @brief 相对于当前命令的起点。
        case start
        /// @brief 相对于当前命令的终点。
        case end
        /// @brief 相对于参考盒左上角原点。
        case origin
    }

    /**
     * @brief `shape()` 命令中的绝对位置点或相对偏移点。
     */
    private enum Point {
        /// @brief 绝对 CSS 位置坐标。
        case position(EBookMaskImage.Position)
        /// @brief 相对指定原点的 `(x, y)` 偏移量。
        case offset(EBookCSSMeasurement, EBookCSSMeasurement, Origin)

        /**
         * @brief 从词法记号序列解析坐标点或控制点。
         *
         * @param tokens 小写化后的记号数组。
         * @param relative 当前命令是否为相对命令（`by`）。
         * @param control 是否为贝塞尔控制点（允许后缀 `from start|end|origin`），默认为 `false`。
         * @return 语法不合法时返回 `nil`。
         */
        init?(_ tokens: [String], relative: Bool, control: Bool = false) {
            if !relative, let position = EBookMaskImage.Position.parse(tokens.joined(separator: " "), forBasicShape: true) {
                self = .position(position)
                return
            }
            guard tokens.count == 2 || (control && tokens.count == 4 && tokens[2] == "from"),
                  let x = EBookCSSMeasurement(tokens[0], allowsViewportUnits: true),
                  let y = EBookCSSMeasurement(tokens[1], allowsViewportUnits: true),
                  let origin = tokens.count == 4 ? Origin(rawValue: tokens[3]) : .start else { return nil }
            self = .offset(x, y, origin)
        }

        /**
         * @brief 在参考盒内将当前点求值为具体 `Point2D`。
         *
         * @param box 参考盒尺寸。
         * @param coordinates 单位与位置解析上下文。
         * @param start 当前命令起始点。
         * @param end 当前命令终止点（供 `from end` 控制点引用），默认为 `.zero`。
         * @return 求值后的局部坐标点。
         */
        func resolve(in box: Size2D, coordinates: EBookClipCoordinates, start: Point2D, end: Point2D = .zero) -> Point2D {
            switch self {
            case .position(let position):
                return coordinates.position(position, in: box)
            case let .offset(x, y, origin):
                let reference: Point2D = switch origin {
                case .start: start
                case .end: end
                case .origin: .zero
                }
                return Point2D(x: reference.x + coordinates.length(x, relative: box.width),
                               y: reference.y + coordinates.length(y, relative: box.height))
            }
        }
    }

    /**
     * @brief CSS `arc` 命令的椭圆半径、旋转角、扫描方向与大小弧参数。
     */
    private struct Arc {
        /// @brief 水平半轴（若省略垂直半轴，则同时作为圆半径）。
        let horizontal: EBookCSSMeasurement
        /// @brief 可选的垂直半轴。
        let vertical: EBookCSSMeasurement?
        /// @brief 可选的椭圆主轴旋转角度。
        let rotation: EBookCSSMeasurement?
        /// @brief 是否顺时针扫描（`cw` 为 `true`，`ccw` 为 `false`）。
        let sweep: Bool
        /// @brief 是否选取大弧（`large` 为 `true`，`small` 为 `false`）。
        let large: Bool

        /// @brief 标识 `arc` 参数区开始的关键字集合。
        static let keywords: Set<String> = ["of", "rotate", "cw", "ccw", "large", "small"]

        /**
         * @brief 从 `arc` 命令终点之后的记号切片解析圆弧修饰参数。
         *
         * @param tokens 包含 `of`、`rotate`、`cw`/`ccw`、`large`/`small` 等修饰符的记号切片。
         * @return 缺少必填半径或修饰符重复/非法时返回 `nil`。
         */
        init?(_ tokens: ArraySlice<String>) {
            var radii: [EBookCSSMeasurement]?
            var rotation: EBookCSSMeasurement?
            var sweep: Bool?
            var large: Bool?
            var remaining = tokens
            while let item = remaining.popFirst() {
                switch item {
                case "of":
                    guard radii == nil, let first = remaining.popFirst(),
                          let radius = EBookCSSMeasurement(first, allowsViewportUnits: true) else { return nil }
                    radii = [radius]
                    if let next = remaining.first, let second = EBookCSSMeasurement(next, allowsViewportUnits: true) {
                        radii?.append(second)
                        remaining = remaining.dropFirst()
                    }
                case "rotate":
                    guard rotation == nil, let angle = remaining.popFirst(),
                          let value = EBookCSSMeasurement(angle, dimension: .angle, allowsViewportUnits: true) else { return nil }
                    rotation = value
                case "cw", "ccw":
                    guard sweep == nil else { return nil }
                    sweep = item == "cw"
                case "large", "small":
                    guard large == nil else { return nil }
                    large = item == "large"
                default: return nil
                }
            }
            guard let radii else { return nil }
            horizontal = radii[0]
            vertical = radii.count == 2 ? radii[1] : nil
            self.rotation = rotation
            self.sweep = sweep ?? false
            self.large = large ?? false
        }

        /**
         * @brief 在给定参考盒中解析椭圆圆弧的水平与垂直半轴尺寸。
         *
         * 仅指定单一半径时，百分比按参考盒归一化对角线长度（`hypot(w, h) / sqrt(2)`）换算。
         *
         * @param box 参考盒尺寸。
         * @param coordinates 单位解析上下文。
         * @return 椭圆半轴尺寸。
         */
        func radii(in box: Size2D, coordinates: EBookClipCoordinates) -> Size2D {
            guard let vertical else {
                let radius = coordinates.length(horizontal, relative: hypot(box.width, box.height) / sqrt(2))
                return Size2D(width: radius, height: radius)
            }
            return Size2D(width: coordinates.length(horizontal, relative: box.width),
                          height: coordinates.length(vertical, relative: box.height))
        }
    }

    /**
     * @brief `shape()` 内部支持的单条路径绘制命令。
     */
    private enum Command {
        /// @brief 移动当前画笔位置（`move to/by`）。
        case move(Point)
        /// @brief 绘制直线段（`line to/by`）。
        case line(Point)
        /// @brief 沿水平或垂直轴绘制直线（`hline`/`vline`）。
        case axis(EBookMaskImage.Position.Anchor, horizontal: Bool, relative: Bool)
        /// @brief 绘制二次或三次贝塞尔曲线（`curve to/by ... with ...`）。
        case curve(Point, Point, Point?)
        /// @brief 绘制反射前序控制点的平滑二次或三次贝塞尔曲线（`smooth to/by`）。
        case smooth(Point, Point?)
        /// @brief 绘制椭圆弧段（`arc to/by ... of ...`）。
        case arc(Point, Arc)
        /// @brief 闭合当前子路径（`close`）。
        case close

        /**
         * @brief 从逗号分隔的单条命令子串解析路径命令。
         *
         * @param part 单条命令的 CSS 子串。
         * @return 语法不合法时返回 `nil`。
         */
        init?(_ part: Substring) {
            let sections = EBookCSS.components(part, separatedBy: "/")
            let tokens = EBookCSS.words(in: sections[0]).map { $0.lowercased() }
            if tokens == ["close"], sections.count == 1 {
                self = .close
                return
            }
            guard tokens.count >= 3, tokens[1] == "to" || tokens[1] == "by" else { return nil }
            let relative = tokens[1] == "by"
            let coordinate = tokens.dropFirst(2)
            if tokens[0] == "curve" || tokens[0] == "smooth" {
                let with = coordinate.firstIndex(of: "with") ?? coordinate.endIndex
                guard let end = Point(Array(coordinate[..<with]), relative: relative) else { return nil }
                if with == coordinate.endIndex {
                    guard tokens[0] == "smooth", sections.count == 1 else { return nil }
                    self = .smooth(end, nil)
                    return
                }
                guard let control = Point(Array(coordinate[(with + 1)...]), relative: relative, control: true) else { return nil }
                if tokens[0] == "smooth" {
                    guard sections.count == 1 else { return nil }
                    self = .smooth(end, control)
                } else if sections.count == 1 {
                    self = .curve(end, control, nil)
                } else {
                    guard sections.count == 2,
                          let second = Point(EBookCSS.words(in: sections[1]).map { $0.lowercased() },
                                             relative: relative, control: true) else { return nil }
                    self = .curve(end, control, second)
                }
                return
            }

            guard sections.count == 1 else { return nil }
            switch tokens[0] {
            case "move", "line":
                guard let point = Point(Array(coordinate), relative: relative) else { return nil }
                self = tokens[0] == "move" ? .move(point) : .line(point)
            case "hline", "vline":
                guard coordinate.count == 1, let token = coordinate.first else { return nil }
                let horizontal = tokens[0] == "hline"
                let anchor: EBookMaskImage.Position.Anchor?
                if let length = EBookCSSMeasurement(token, allowsViewportUnits: true) {
                    anchor = .init(edge: 0, length: length)
                } else if !relative, !token.hasPrefix("inline-"), !token.hasPrefix("block-") {
                    anchor = EBookMaskImage.Position.anchor(token, axis: horizontal ? .x : .y, logical: true)
                } else { anchor = nil }
                guard let anchor else { return nil }
                self = .axis(anchor, horizontal: horizontal, relative: relative)
            case "arc":
                guard let boundary = coordinate.firstIndex(where: Arc.keywords.contains),
                      let end = Point(Array(coordinate[..<boundary]), relative: relative),
                      let arc = Arc(coordinate[boundary...]) else { return nil }
                self = .arc(end, arc)
            default: return nil
            }
        }
    }

    /**
     * @brief 记录上一条贝塞尔曲线末控制点，供后续 `smooth` 命令执行对称反射。
     */
    private enum Control {
        /// @brief 二次贝塞尔曲线的控制点。
        case quadratic(Point2D)
        /// @brief 三次贝塞尔曲线的第二个控制点。
        case cubic(Point2D)
    }

    /// @brief 路径起始点（由 `from` 子句声明）。
    private let start: Point
    /// @brief 依次执行的路径绘制命令列表（最多 512 条）。
    private let commands: [Command]
    /// @brief 路径规范化使用的填充规则（非零环绕或奇偶规则）。
    private let fillRule: FillRule

    /**
     * @brief 解析 `shape(...)` 括号内的参数列表。
     *
     * @param arguments `shape(...)` 的参数体子串。
     * @return 语法错误或命令数量超限时返回 `nil`。
     */
    init?(_ arguments: Substring) {
        let pieces = EBookCSS.components(arguments, separatedBy: ",")
        guard (2...513).contains(pieces.count) else { return nil }
        var header = EBookCSS.words(in: pieces[0]).map { $0.lowercased() }[...]
        let rule: FillRule = header.first == "evenodd" ? .evenOdd : .nonZero
        if header.first == "nonzero" || header.first == "evenodd" { header = header.dropFirst() }
        guard header.popFirst() == "from", let start = Point(Array(header), relative: false) else { return nil }
        var commands: [Command] = []
        for part in pieces.dropFirst() {
            guard let command = Command(part) else { return nil }
            commands.append(command)
        }
        self.start = start
        self.commands = commands
        fillRule = rule
    }

    /**
     * @brief 按给定参考盒与坐标上下文求值并生成平移到参考盒坐标系的规范化 `BookPath`。
     *
     * @param box 目标参考盒矩形。
     * @param coordinates 单位与位置解析上下文。
     * @return 求值并按填充规则规范化后的 `BookPath`；圆弧构造失败时返回空路径。
     */
    func path(in box: Rect2D, coordinates: EBookClipCoordinates) -> BookPath {
        let path = BookPath()
        var current = start.resolve(in: box.size, coordinates: coordinates, start: .zero)
        var subpathStart = current
        var previous: Control?
        path.move(to: current)
        for command in commands {
            let start = current
            let control = previous
            previous = nil
            func resolve(_ point: Point, end: Point2D = .zero) -> Point2D {
                point.resolve(in: box.size, coordinates: coordinates, start: start, end: end)
            }
            func reflect(_ point: Point2D) -> Point2D {
                Point2D(x: 2 * start.x - point.x, y: 2 * start.y - point.y)
            }
            switch command {
            case .move(let point):
                current = resolve(point)
                subpathStart = current
                path.move(to: current)
            case .line(let point):
                current = resolve(point)
                path.addLine(to: current)
            case let .axis(anchor, horizontal, relative):
                if horizontal { current = .init(x: (relative ? start.x : 0) + coordinates.position(anchor, relative: box.width), y: current.y) }
                else { current = .init(x: current.x, y: (relative ? start.y : 0) + coordinates.position(anchor, relative: box.height)) }
                path.addLine(to: current)
            case let .curve(end, first, second):
                current = resolve(end)
                let first = resolve(first, end: current)
                if let second {
                    let second = resolve(second, end: current)
                    path.addCurve(to: current, control1: first, control2: second)
                    previous = .cubic(second)
                } else {
                    path.addQuadCurve(to: current, control: first)
                    previous = .quadratic(first)
                }
            case let .smooth(end, second):
                current = resolve(end)
                if let second {
                    let first = if case .cubic(let point) = control { reflect(point) } else { start }
                    let second = resolve(second, end: current)
                    path.addCurve(to: current, control1: first, control2: second)
                    previous = .cubic(second)
                } else {
                    let first = if case .quadratic(let point) = control { reflect(point) } else { start }
                    path.addQuadCurve(to: current, control: first)
                    previous = .quadratic(first)
                }
            case let .arc(end, arc):
                current = resolve(end)
                let rotation = arc.rotation?.resolve(relative: 0, em: coordinates.em, viewport: coordinates.pageViewport) ?? 0
                guard EBookFixedPage.appendArc(to: path, from: start, end: current, radii: arc.radii(in: box.size, coordinates: coordinates),
                    rotation: rotation, large: arc.large, sweep: arc.sweep) else {
                    return BookPath()
                }
            case .close:
                path.closeSubpath()
                current = subpathStart
            }
        }
        return EBookSVGClips.map(path.normalized(using: fillRule),
                                      through: Affine2D(translationX: box.minX, y: box.minY))
    }
}
