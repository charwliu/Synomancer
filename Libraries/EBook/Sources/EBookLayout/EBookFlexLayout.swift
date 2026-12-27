import struct GraphicsCore.Point2D
import struct GraphicsCore.Size2D
import struct GraphicsCore.Rect2D
/**
 * @file EBookFlexLayout.swift
 * @brief 实现基于 CSS 逻辑轴的弹性盒（Flexbox）属性展开、尺寸分配与盒模型排布算法。
 */

import EBookStyles
import Foundation

/**
 * @brief 弹性盒（Flexbox）布局引擎。
 *
 * 弹性尺寸计算均在 CSS 逻辑轴坐标系下进行，由固定版式合成器提供子项测量结果并负责绘制最终生成的盒区域。
 */
struct EBookFlexLayout {
    /// @brief 支持展开的 CSS 弹性布局简写属性名集合。
    static let shorthands: Set<String> = ["flex", "flex-flow", "gap"]
    /// @brief 弹性布局识别并参与计算的 CSS 属性名集合（含简写属性及完整属性）。
    static let properties: Set<String> = shorthands.union([
        "flex-grow", "flex-shrink", "flex-basis", "flex-direction", "flex-wrap", "row-gap", "column-gap",
        "order", "justify-content", "align-items", "align-self", "align-content",
        "max-inline-size", "min-block-size", "max-block-size",
        "margin-inline-start", "margin-inline-end", "margin-block-start", "margin-block-end"
    ])
    /// @brief 合法的 `flex-direction` 关键字列表。
    private static let directions = ["row", "row-reverse", "column", "column-reverse"]
    /// @brief 合法的 `flex-wrap` 关键字列表。
    private static let wraps = ["nowrap", "wrap", "wrap-reverse"]

    /**
     * @brief 解析非负数值型弹性缩放因子（用于 `flex-grow` 与 `flex-shrink`）。
     *
     * @param string 待解析的 CSS 数值字符串。
     * @return 解析得到的非负浮点因子；格式非法或为负值时返回 `nil`。
     */
    private static func factor(_ string: String) -> Double? {
        guard let number = EBookCSSMeasurement(string, dimension: .number) else { return nil }
        let value = number.resolve(relative: 0, em: 16)
        return value >= 0 ? value : nil
    }

    /**
     * @brief 将弹性布局简写属性（`flex`、`flex-flow`、`gap`）展开为对应的标准长属性映射。
     *
     * @param property 简写属性名。
     * @param value 属性原始取值字符串。
     * @param pending 是否处于待定解析阶段（如包含 CSS 变量，需原样透传给所有子属性）。
     * @return 展开后的属性名到取值的字典；语法无效时返回空字典。
     */
    static func abbreviation(_ property: String, value: String, pending: Bool) -> [String: String] {
        let keys = switch property {
        case "flex": ["flex-grow", "flex-shrink", "flex-basis"]
        case "flex-flow": ["flex-direction", "flex-wrap"]
        default: ["row-gap", "column-gap"]
        }
        let components = EBookCSS.words(in: value[...]).map { $0.lowercased() }
        if pending || (components.count == 1 && ["inherit", "initial", "unset", "revert", "revert-layer"].contains(components[0])) {
            return Dictionary(uniqueKeysWithValues: keys.map { ($0, value) })
        }
        switch property {
        case "flex-flow":
            guard (1...2).contains(components.count) else { return [:] }
            let direction = components.filter { directions.contains($0) }
            let wrap = components.filter { wraps.contains($0) }
            guard direction.count <= 1, wrap.count <= 1, direction.count + wrap.count == components.count else { return [:] }
            return ["flex-direction": direction.first ?? "row", "flex-wrap": wrap.first ?? "nowrap"]
        case "gap":
            guard (1...2).contains(components.count), components.allSatisfy({
                $0 == "normal" || EBookCSSMeasurement($0, nonnegative: true, allowsViewportUnits: true) != nil
            }) else { return [:] }
            return ["row-gap": components[0], "column-gap": components.last!]
        default:
            if components == ["none"] { return ["flex-grow": "0", "flex-shrink": "0", "flex-basis": "auto"] }
            if components == ["auto"] { return ["flex-grow": "1", "flex-shrink": "1", "flex-basis": "auto"] }
            guard (1...3).contains(components.count) else { return [:] }
            var factors: [String] = []
            var basis: String?
            var factorsWereClosed = false
            for component in components {
                if factors.count < 2, factor(component) != nil, !factorsWereClosed {
                    factors.append(component)
                } else if basis == nil, ["auto", "content", "min-content", "max-content"].contains(component)
                    || EBookCSSMeasurement(component, nonnegative: true, allowsViewportUnits: true) != nil {
                    basis = component
                    factorsWereClosed = !factors.isEmpty
                } else { return [:] }
            }
            return ["flex-grow": factors.first ?? "1", "flex-shrink": factors.dropFirst().first ?? "1", "flex-basis": basis ?? "0%"]
        }
    }

    /**
     * @brief 描述弹性容器的主轴、交叉轴方向及换行翻转映射关系。
     */
    struct Axes {
        /// @brief 底层的书写模式与逻辑轴转换器。
        let logical: EBookTableAxes
        /// @brief 主轴是否沿行内方向（`row` 或 `row-reverse`）。
        let row: Bool
        /// @brief 主轴方向是否反向排列（`row-reverse` 或 `column-reverse`）。
        let reverse: Bool
        /// @brief 容器是否允许多行换行（`wrap` 或 `wrap-reverse`）。
        let wrap: Bool
        /// @brief 交叉轴换行方向是否反向（`wrap-reverse`）。
        let wrapReverse: Bool

        /**
         * @brief 根据书写模式、文本方向和容器样式构造弹性轴描述。
         *
         * @param mode 当前容器的书写模式。
         * @param rightToLeft 行内方向是否为从右到左（RTL）。
         * @param style 容器的计算后 CSS 声明字典。
         */
        init(mode: EBookWritingMode, rightToLeft: Bool, style: [String: String]) {
            logical = .init(mode: mode, rightToLeft: rightToLeft)
            let direction = style["flex-direction"]?.lowercased()
            row = direction != "column" && direction != "column-reverse"
            reverse = direction == "row-reverse" || direction == "column-reverse"
            let wrapping = style["flex-wrap"]?.lowercased()
            wrapReverse = wrapping == "wrap-reverse"
            wrap = wrapping == "wrap" || wrapReverse
        }

        /// @brief 主轴在物理页面坐标系中是否为水平方向。
        var mainIsHorizontal: Bool { row != logical.vertical }

        /**
         * @brief 在物理尺寸与弹性逻辑尺寸之间进行转置。
         *
         * 弹性布局中的 `Size2D` 约定以 `width` 表示主轴尺寸、`height` 表示交叉轴尺寸。
         *
         * @param size 待转置的尺寸。
         * @return 转置后的尺寸。
         */
        func transpose(_ size: Size2D) -> Size2D {
            mainIsHorizontal ? size : Size2D(width: size.height, height: size.width)
        }

        /**
         * @brief 将弹性主轴/交叉轴坐标系中的矩形映射为物理页面坐标系下的矩形。
         *
         * @param rect 弹性坐标系下的子项矩形（`x`/`width` 为主轴，`y`/`height` 为交叉轴）。
         * @param size 容器在弹性坐标系下的总尺寸。
         * @param origin 容器在物理坐标系下的原点位置。
         * @return 对应的物理坐标系矩形。
         */
        func physical(_ rect: Rect2D, within size: Size2D, at origin: Point2D) -> Rect2D {
            let main = reverse ? size.width - rect.maxX : rect.minX
            let cross = wrapReverse ? size.height - rect.maxY : rect.minY
            let logicalRect = row ? Rect2D(x: main, y: cross, width: rect.width, height: rect.height)
                : Rect2D(x: cross, y: main, width: rect.height, height: rect.width)
            let logicalSize = row ? size : Size2D(width: size.height, height: size.width)
            return logical.physical(logicalRect, in: logicalSize, at: origin)
        }

        /**
         * @brief 将物理四边外边距映射为主轴起止和交叉轴起止方向的外边距数组。
         *
         * @param values 按物理边（上、右、下、左）索引的外边距字典。
         * @return 包含主轴两端 `main` 与交叉轴两端 `cross` 外边距的元组，已考虑主轴反向与换行反向。
         */
        func edges(_ values: [EBookBoxBorder.Side: Margin]) -> (main: [Margin], cross: [Margin]) {
            var inline = [Margin(), Margin()]
            var block = [Margin(), Margin()]
            for (side, value) in values {
                switch logical.logical(side) {
                case .inlineStart: inline[0] = value
                case .inlineEnd: inline[1] = value
                case .blockStart: block[0] = value
                case .blockEnd: block[1] = value
                }
            }
            let main = row ? inline : block
            let cross = row ? block : inline
            return (reverse ? Array(main.reversed()) : main,
                    wrapReverse ? Array(cross.reversed()) : cross)
        }
    }

    /**
     * @brief 表示弹性子项单侧外边距的数值与自动伸缩标记。
     */
    struct Margin {
        /// @brief 外边距的固定长度值，默认为 `0`。
        var value: Double = 0
        /// @brief 是否为 `auto` 自动外边距，默认为 `false`。
        var automatic = false
    }

    /**
     * @brief 表示子项在某一轴上的最小与最大尺寸约束范围。
     */
    struct Limits {
        /// @brief 允许的最小尺寸，默认为 `0`。
        var minimum: Double = 0
        /// @brief 允许的最大尺寸，默认为 `32_768`。
        var maximum: Double = 32_768

        /**
         * @brief 将给定尺寸裁剪到 `[minimum, maximum]` 区间内。
         *
         * @param value 待裁剪的原始尺寸。
         * @return 满足上下界约束后的尺寸值。
         */
        func clamp(_ value: Double) -> Double { max(minimum, min(maximum, value)) }
    }

    /**
     * @brief 单个弹性子项参与布局计算所需的几何与弹性参数。
     */
    struct Item {
        /// @brief 解析后的主轴基础尺寸（`flex-basis`）。
        let basis: Double
        /// @brief 主轴方向的内边距与边框占位之和，用于计算加权收缩因子。
        let mainPadding: Double
        /// @brief 主轴方向的最小/最大尺寸限制。
        let mainLimits: Limits
        /// @brief 交叉轴方向的最小/最大尺寸限制。
        let crossLimits: Limits
        /// @brief 主轴起点与终点外边距（固定长度为 2）。
        let mainMargins: [Margin]
        /// @brief 交叉轴起点与终点外边距（固定长度为 2）。
        let crossMargins: [Margin]
        /// @brief 弹性增长系数（`flex-grow`）。
        let grow: Double
        /// @brief 弹性收缩系数（`flex-shrink`）。
        let shrink: Double
        /// @brief 显式指定的交叉轴尺寸；为 `nil` 时由布局阶段按需测量。
        let crossSize: Double?
        /// @brief 交叉轴对齐关键字（来自 `align-self` 或容器 `align-items`）。
        let alignment: String
        /// @brief 可选的基线距交叉轴起点的偏移量，用于基线对齐计算。
        var baseline: Double? = nil

        /**
         * @brief 构造一个弹性子项描述。
         *
         * @param basis 主轴基础尺寸。
         * @param mainPadding 主轴方向内边距与边框总和。
         * @param mainLimits 主轴尺寸上下限。
         * @param crossLimits 交叉轴尺寸上下限。
         * @param margins 主轴与交叉轴方向的外边距元组。
         * @param crossSize 显式交叉轴尺寸，未指定时为 `nil`。
         * @param alignment 交叉轴对齐方式字符串。
         * @param style 子项计算后的 CSS 声明字典，用于提取 `flex-grow` 与 `flex-shrink`。
         */
        init(basis: Double, mainPadding: Double, mainLimits: Limits, crossLimits: Limits,
             margins: (main: [Margin], cross: [Margin]), crossSize: Double?, alignment: String, style: [String: String]) {
            self.basis = basis
            self.mainPadding = mainPadding
            self.mainLimits = mainLimits
            self.crossLimits = crossLimits
            mainMargins = margins.main
            crossMargins = margins.cross
            grow = style["flex-grow"].flatMap(EBookFlexLayout.factor) ?? 0
            shrink = style["flex-shrink"].flatMap(EBookFlexLayout.factor) ?? 1
            self.crossSize = crossSize
            self.alignment = alignment
        }

        /// @brief 经主轴上下限裁剪后的假设主轴尺寸（hypothetical main size）。
        var hypothetical: Double { mainLimits.clamp(basis) }
        /// @brief 主轴两侧固定外边距之和。
        var mainMargin: Double { mainMargins[0].value + mainMargins[1].value }
        /// @brief 交叉轴两侧固定外边距之和。
        var crossMargin: Double { crossMargins[0].value + crossMargins[1].value }
    }

    /// @brief 容器的弹性轴向与换行配置。
    let axes: Axes
    /// @brief 同一弹性行内相邻子项之间的主轴间距。
    let mainGap: Double
    /// @brief 相邻弹性行之间的交叉轴间距。
    let crossGap: Double
    /// @brief 主轴内容分布方式（`justify-content`）。
    let mainAlignment: String
    /// @brief 多行交叉轴分布方式（`align-content`）。
    let lineAlignment: String

    /**
     * @brief 执行弹性行切分、弹性尺寸求解及子项位置排布。
     *
     * @param items 按展示顺序排列的弹性子项列表。
     * @param main 容器可用主轴尺寸；为 `nil` 时按子项自然宽度确定。
     * @param cross 容器可用交叉轴尺寸；为 `nil` 时按各行交叉轴高度之和确定。
     * @param measureCross 当子项未指定 `crossSize` 时用于测量其交叉轴尺寸的回调，入参为子项索引与最终主轴尺寸。
     * @return 包含容器在弹性坐标系下总尺寸 `size` 与各子项布局矩形数组 `frames` 的元组。
     * @throws 当任务被取消或 `measureCross` 抛出错误时向外传播。
     */
    func arrange(_ items: [Item], main: Double?, cross: Double?,
                 measureCross: (Int, Double) throws -> Double) throws -> (size: Size2D, frames: [Rect2D]) {
        guard !items.isEmpty else { return (Size2D(width: main ?? 0, height: cross ?? 0), []) }
        var lines: [Range<Int>] = []
        var start = 0
        var lineWidth: Double = 0
        for (index, item) in items.enumerated() {
            let hypothetical = item.hypothetical + item.mainMargin
            if let main, axes.wrap, index > start, lineWidth + mainGap + hypothetical > main + 0.0001 {
                lines.append(start..<index)
                start = index
                lineWidth = 0
            }
            lineWidth += hypothetical + (index == start ? 0 : mainGap)
        }
        lines.append(start..<items.count)

        let mainExtent = main ?? max(0, lineWidth)
        var mainSizes = Array(repeating: Double.zero, count: items.count)
        var crossSizes = mainSizes
        var lineSizes: [Double] = []
        var lineBaselines: [Double] = []
        for line in lines {
            try Task.checkCancellation()
            let sizes = Self.flexedSizes(items[line], available: mainExtent - mainGap * Double(line.count - 1))
            var lineSize: Double = 0
            var baseline: Double = 0
            var descent: Double = 0
            for (index, width) in zip(line, sizes) {
                let item = items[index]
                mainSizes[index] = width
                let measured = try item.crossSize ?? measureCross(index, width)
                let bounded = item.crossLimits.clamp(measured)
                crossSizes[index] = bounded
                lineSize = max(lineSize, bounded + item.crossMargin)
                if let distance = item.baseline, item.alignment.hasSuffix("baseline"),
                   !item.crossMargins.contains(where: \.automatic) {
                    baseline = max(baseline, min(bounded, distance) + item.crossMargins[0].value)
                    descent = max(descent, max(0, bounded - distance) + item.crossMargins[1].value)
                }
            }
            lineSizes.append(max(lineSize, baseline + descent))
            lineBaselines.append(baseline)
        }
        let gapExtent = crossGap * Double(lines.count - 1)
        let naturalCross = lineSizes.reduce(gapExtent, +)
        let crossExtent = cross ?? naturalCross
        if !axes.wrap {
            lineSizes[0] = crossExtent
        } else if ["stretch", "normal"].contains(lineAlignment), crossExtent > naturalCross {
            let extra = (crossExtent - naturalCross) / Double(lines.count)
            lineSizes = lineSizes.map { $0 + extra }
        }
        let lineOffsets = Self.spacing(lineAlignment, free: crossExtent - lineSizes.reduce(gapExtent, +),
                                       count: lines.count, reversed: axes.wrapReverse)
        var crossCursor = lineOffsets.start
        var frames = Array(repeating: Rect2D.zero, count: items.count)
        for (lineIndex, line) in lines.enumerated() {
            let occupied = line.reduce(mainGap * Double(line.count - 1)) { $0 + mainSizes[$1] + items[$1].mainMargin }
            let mainFree = mainExtent - occupied
            let autoCount = line.reduce(0) { $0 + items[$1].mainMargins.filter(\.automatic).count }
            let autoMargin = autoCount > 0 ? max(0, mainFree) / Double(autoCount) : 0
            let offsets = Self.spacing(mainAlignment, free: mainFree - Double(autoCount) * autoMargin,
                                       count: line.count, reversed: axes.reverse)
            var mainCursor = offsets.start
            for index in line {
                let item = items[index]
                let width = mainSizes[index]
                let available = lineSizes[lineIndex] - item.crossMargin
                let alignment = item.alignment
                let automatic = item.crossMargins.filter(\.automatic).count
                let height = item.crossSize == nil && automatic == 0 && ["normal", "stretch"].contains(alignment)
                    ? item.crossLimits.clamp(available) : crossSizes[index]
                let crossFree = available - height
                let alignmentOffset: Double
                if automatic > 0 {
                    alignmentOffset = item.crossMargins[0].automatic ? max(0, crossFree) / Double(automatic) : 0
                } else if let distance = item.baseline, alignment.hasSuffix("baseline") {
                    alignmentOffset = lineBaselines[lineIndex] - min(height, distance) - item.crossMargins[0].value
                } else {
                    alignmentOffset = Self.spacing(alignment, free: crossFree, count: 1, reversed: axes.wrapReverse).start
                }
                mainCursor += item.mainMargins[0].automatic ? autoMargin : item.mainMargins[0].value
                frames[index] = Rect2D(x: mainCursor, y: crossCursor + item.crossMargins[0].value + alignmentOffset,
                                       width: width, height: height)
                mainCursor += width + mainGap + offsets.between
                    + (item.mainMargins[1].automatic ? autoMargin : item.mainMargins[1].value)
            }
            crossCursor += lineSizes[lineIndex] + crossGap + lineOffsets.between
        }
        return (Size2D(width: mainExtent, height: crossExtent), frames)
    }

    /**
     * @brief 按 CSS Flexbox 规范对单个弹性行迭代分配剩余空间或收缩量，并处理最小/最大尺寸冻结。
     *
     * @param line 属于同一弹性行的子项切片。
     * @param available 扣除子项间距后该行可用于子项及外边距的总主轴空间。
     * @return 与 `line` 一一对应的最终主轴尺寸数组。
     */
    private static func flexedSizes(_ line: ArraySlice<Item>, available: Double) -> [Double] {
        let growing = line.reduce(0) { $0 + $1.hypothetical + $1.mainMargin } < available
        let items = Array(line)
        let factors = items.map { growing ? $0.grow : $0.shrink }
        let weights = zip(items, factors).map { growing ? $1 : max(0, $0.basis - $0.mainPadding) * $1 }
        var sizes = items.map(\.basis)
        var active = items.indices.filter { index in
            let item = items[index]
            if factors[index] == 0 || (growing ? item.basis > item.hypothetical : item.basis < item.hypothetical) {
                sizes[index] = item.hypothetical
                return false
            }
            return true
        }
        let initial = items.reduce(available) { $0 - $1.mainMargin } - sizes.reduce(0, +)
        var remaining = initial
        while !active.isEmpty {
            let sum = active.reduce(Double.zero) { $0 + factors[$1] }
            let totalWeight = active.reduce(Double.zero) { $0 + weights[$1] }
            let partial = initial * sum
            let space = sum < 1 && abs(partial) < abs(remaining) ? partial : remaining
            let adjustments = active.map { index in
                let value = items[index].basis + (totalWeight > 0 ? space * weights[index] / totalWeight : 0)
                sizes[index] = items[index].mainLimits.clamp(value)
                return sizes[index] - value
            }
            let violation = adjustments.reduce(0, +)
            if abs(violation) < 0.0001 { break }
            let left = zip(active, adjustments).filter { _, adjustment in
                violation > 0 ? adjustment <= 0 : adjustment >= 0
            }.map(\.0)
            // Each pass freezes at least one item. Use those frozen sizes when redistributing space.
            for index in active { remaining += items[index].basis - sizes[index] }
            for index in left { remaining -= items[index].basis - sizes[index] }
            active = left
        }
        return sizes
    }

    /**
     * @brief 根据对齐关键字与剩余空间计算起始偏移量和项间附加间距。
     *
     * @param value CSS 对齐取值（支持 `safe`/`unsafe` 前缀及常见分布关键字）。
     * @param free 当前轴上的剩余自由空间（溢出时可为负值）。
     * @param count 参与分布的子项或行数量。
     * @param reversed 当前轴向是否处于反向排列状态。
     * @return 包含首项前起始偏移 `start` 与相邻项额外间隔 `between` 的元组。
     */
    private static func spacing(_ value: String, free: Double, count: Int, reversed: Bool) -> (start: Double, between: Double) {
        let alignment = value.replacingOccurrences(of: "unsafe ", with: "")
        if value.hasPrefix("safe "), free < 0 { return (0, 0) }
        switch alignment.replacingOccurrences(of: "safe ", with: "") {
        case "flex-end": return (free, 0)
        case "start", "self-start": return (reversed ? free : 0, 0)
        case "end", "self-end": return (reversed ? 0 : free, 0)
        case "center": return (free / 2, 0)
        case "space-between" where free > 0 && count > 1: return (0, free / Double(count - 1))
        case "space-around" where free > 0: return (free / Double(count * 2), free / Double(count))
        case "space-evenly" where free > 0: return (free / Double(count + 1), free / Double(count + 1))
        default: return (0, 0)
        }
    }
}
