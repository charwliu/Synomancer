/**
 * @file EBookCSSGradient.swift
 * @brief 实现 CSS 线性、径向与圆锥渐变（含重复模式与现代色彩空间插值）的解析及原生绘制。
 */

@_spi(Values) import CSS
import EBookStyles
import CoreGraphics
import Foundation

/**
 * @brief CSS 生成渐变图像，其渐变参考盒由 CSS 图像定位分配的瓦片矩形确定。
 *
 * 支持 `linear-gradient`、`radial-gradient`、`conic-gradient` 及各自的 `repeating-*` 变体，
 * 以及 sRGB、线性 sRGB、Display P3、Oklab 与 Oklch（含色相插值方向）色彩空间插值。
 */
struct EBookCSSGradient {
    /**
     * @brief 渐变函数的基类类别。
     */
    private enum Kind: String {
        /// @brief 线性渐变（`linear-gradient`）。
        case linear = "linear-gradient"
        /// @brief 径向渐变（`radial-gradient`）。
        case radial = "radial-gradient"
        /// @brief 圆锥渐变（`conic-gradient`）。
        case conic = "conic-gradient"
    }

    /**
     * @brief 径向渐变结束形状的相对尺寸关键字。
     */
    private enum Extent: String {
        /// @brief 延伸至距离圆心最近的边（`closest-side`）。
        case closestSide = "closest-side"
        /// @brief 延伸至距离圆心最远的边（`farthest-side`）。
        case farthestSide = "farthest-side"
        /// @brief 延伸至距离圆心最近的角（`closest-corner`）。
        case closestCorner = "closest-corner"
        /// @brief 延伸至距离圆心最远的角（`farthest-corner`）。
        case farthestCorner = "farthest-corner"
    }

    /**
     * @brief 径向渐变结束形状的尺寸定义。
     */
    private enum RadialSize {
        /// @brief 按相对边/角关键字计算半径。
        case extent(Extent)
        /// @brief 显式指定的圆形长度半径字符串。
        case circle(String)
        /// @brief 显式指定的椭圆水平与垂直长度半径字符串。
        case ellipse(String, String)
    }

    /**
     * @brief 解析后的渐变几何形态与方向参数。
     */
    private enum Shape {
        /// @brief 按指定弧度角方向延展的线性渐变。
        case linear(angle: CGFloat)
        /// @brief 朝向目标边或角（如 `to bottom right`）延展的线性渐变。
        case corner(x: CGFloat, y: CGFloat)
        /// @brief 径向渐变，包含尺寸模式、是否为正圆以及中心点位置。
        case radial(RadialSize, circle: Bool, center: EBookMaskImage.Position)
        /// @brief 圆锥渐变，包含起始角度（弧度）与中心点位置。
        case conic(angle: CGFloat, center: EBookMaskImage.Position)
    }

    /**
     * @brief 色标位置或过渡中点提示（color hint）的偏移量表示。
     */
    private enum Offset {
        /// @brief 归一化比例位置（百分比或圆锥渐变的角度圈数）。
        case fraction(Double)
        /// @brief 需结合渐变总长度与 `em` 求值的绝对/相对长度字符串。
        case length(String)

        /**
         * @brief 从 CSS 记号解析色标位置或过渡提示。
         *
         * @param token 位置记号字符串。
         * @param angular 是否为圆锥渐变（接受角度单位而非长度单位）。
         * @return 语法无效或超出范围时返回 `nil`。
         */
        init?(_ token: String, angular: Bool) {
            if token.hasSuffix("%"), let percent = Double(token.dropLast()), percent.isFinite, abs(percent) <= 1e8 {
                self = .fraction(percent / 100)
            } else if angular, let angle = EBookCSSGradient.angle(token) {
                self = .fraction(Double(angle) / (2 * .pi))
            } else if !angular, EBookMaskImage.isLength(token) {
                self = .length(token)
            } else { return nil }
        }

        /**
         * @brief 在给定渐变轴总长度与字号下计算归一化位置值。
         *
         * @param distance 渐变轴长度。
         * @param em 当前字体 `em` 基准尺寸。
         * @return 归一化到渐变轴的浮点位置。
         */
        func position(distance: CGFloat, em: CGFloat) -> Double {
            switch self {
            case .fraction(let fraction): fraction
            case .length(let token): Double((EBookFixedPage.length(token, em: em) ?? 0) / distance)
            }
        }
    }

    /**
     * @brief 渐变色标使用的颜色来源表示。
     */
    private enum StopColor {
        /// @brief 动态继承元素的 `currentcolor`。
        case current
        /// @brief 已解析的绝对 `CGColor`。
        case value(CGColor)
        /// @brief 保留原始缺失通道信息的 Oklab/Oklch 感知颜色。
        case perceptual(EBookCSSColor.Perceptual)
    }

    /**
     * @brief 极坐标色彩空间（如 Oklch）的色相插值路径策略。
     */
    private enum Hue: String {
        /// @brief 沿色相环较短弧插值（默认）。
        case shorter
        /// @brief 沿色相环较长弧插值。
        case longer
        /// @brief 沿色相角递增方向插值。
        case increasing
        /// @brief 沿色相角递减方向插值。
        case decreasing

        /**
         * @brief 按当前色相插值规则调整相邻两个色相角（单位：圈），使其可直接线性插值。
         *
         * @param first 起始色相角（原地修改）。
         * @param last 终止色相角（原地修改）。
         */
        func adjust(_ first: inout Double, _ last: inout Double) {
            let difference = last - first
            switch self {
            case .shorter:
                if difference > 0.5 { first += 1 }
                if difference < -0.5 { last += 1 }
            case .longer:
                if 0 <= difference, difference < 0.5 { first += 1 }
                if -0.5 < difference, difference < 0 { last += 1 }
            case .increasing:
                if difference < 0 { last += 1 }
            case .decreasing:
                if difference > 0 { first += 1 }
            }
        }
    }

    /**
     * @brief 渐变颜色插值所使用的色彩空间与编码策略。
     */
    private enum Interpolation {
        /// @brief 标准 sRGB 空间。
        case srgb
        /// @brief 线性 sRGB 空间。
        case linearSRGB
        /// @brief Display P3 空间。
        case p3
        /// @brief 线性 Display P3 空间。
        case linearP3
        /// @brief Oklab 直角感知空间。
        case oklab
        /// @brief Oklch 极坐标感知空间，附带色相插值方向。
        case oklch(Hue)

        /**
         * @brief 从 CSS `in <colorspace> [<hue> hue]` 记号解析插值模式。
         *
         * @param name 色彩空间关键字。
         * @param hue 可选的色相插值方法（仅对 `oklch` 有效）。
         * @return 组合不受支持时返回 `nil`。
         */
        init?(_ name: String, hue: Hue?) {
            if name == "oklch" { self = .oklch(hue ?? .shorter); return }
            guard hue == nil else { return nil }
            switch name {
            case "srgb": self = .srgb
            case "srgb-linear": self = .linearSRGB
            case "display-p3": self = .p3
            case "display-p3-linear": self = .linearP3
            case "oklab": self = .oklab
            default: return nil
            }
        }

        /// @brief 最终传递给 Core Graphics 着色或位图渲染的输出色彩空间。
        var outputSpace: CGColorSpace {
            switch self {
            case .srgb: return CGColorSpace(name: CGColorSpace.sRGB)!
            case .linearSRGB: return CGColorSpace(name: CGColorSpace.linearSRGB)!
            case .linearP3: return CGColorSpace(name: CGColorSpace.extendedLinearDisplayP3)!
            case .p3, .oklab, .oklch: return CGColorSpace(name: CGColorSpace.displayP3)!
            }
        }

        /// @brief 将色标颜色转换到插值前工作空间时使用的中间色彩空间。
        var inputSpace: CGColorSpace {
            switch self {
            case .srgb: return CGColorSpace(name: CGColorSpace.extendedSRGB)!
            case .linearSRGB, .oklab, .oklch: return CGColorSpace(name: CGColorSpace.extendedLinearSRGB)!
            case .p3: return CGColorSpace(name: CGColorSpace.extendedDisplayP3)!
            case .linearP3: return outputSpace
            }
        }

        /// @brief 若为 Oklch 插值则返回其色相插值策略，否则返回 `nil`。
        private var hue: Hue? {
            if case .oklch(let method) = self { return method }
            return nil
        }

        /// @brief 是否在 Oklab/Oklch 感知色彩空间内执行插值。
        var perceptual: Bool {
            switch self {
            case .oklab, .oklch: return true
            default: return false
            }
        }

        /**
         * @brief 将单个色标颜色转换为当前插值空间下的四维分量向量。
         *
         * @param stop 色标颜色来源。
         * @param currentColor 当前元素的 `currentcolor`。
         * @param space 目标中间输入色彩空间。
         * @return 插值工作空间中的 `(c0, c1, c2, alpha)` 分量向量。
         */
        func components(_ stop: StopColor, currentColor: CGColor, space: CGColorSpace) -> SIMD4<Double> {
            let source: CGColor
            switch stop {
            case .current: source = currentColor
            case .value(let value): source = value
            case .perceptual(let value):
                if perceptual { return value.components(polar: hue != nil) }
                guard let color = value.rgb.flatMap(EBookCSSColor.makeColor) else { return .zero }
                source = color
            }
            guard let values = source.converted(to: space, intent: .defaultIntent, options: nil)?.components,
                  values.count == 4 else { return .zero }
            var axes = SIMD3<Double>(values[0], values[1], values[2])
            if perceptual {
                axes = EBookCSSColor.Perceptual.lab(fromLinearSRGB: axes)
                if hue != nil { axes = EBookCSSColor.Perceptual.lch(fromLab: axes) }
            }
            return SIMD4(axes.x, axes.y, axes.z, values[3])
        }

        /**
         * @brief 处理相邻两端点的缺失分量（`NaN` 沿用对端值）、色相环对齐并计算预乘透明度分量。
         *
         * @param a 区间起点四维分量。
         * @param b 区间终点四维分量。
         * @return 可直接线性插值的预乘端点对 `(first, last)`。
         */
        func premultiplied(_ a: SIMD4<Double>, _ b: SIMD4<Double>) -> (SIMD4<Double>, SIMD4<Double>) {
            var first = a, last = b
            for index in 0..<4 {
                if first[index].isNaN { first[index] = last[index].isNaN ? 0 : last[index] }
                if last[index].isNaN { last[index] = first[index] }
            }
            if let hue {
                var startAngle = first.z, endAngle = last.z
                hue.adjust(&startAngle, &endAngle)
                return (SIMD4(first.x * first.w, first.y * first.w, startAngle, first.w),
                        SIMD4(last.x * last.w, last.y * last.w, endAngle, last.w))
            }
            return (SIMD4(first.x * first.w, first.y * first.w, first.z * first.w, first.w),
                    SIMD4(last.x * last.w, last.y * last.w, last.z * last.w, last.w))
        }

        /**
         * @brief 将插值得到的预乘样本编码为 `outputSpace` 下的预乘 RGBA 分量。
         *
         * @param sample 插值空间中的预乘颜色样本。
         * @return 目标输出色彩空间下的预乘 RGBA 分量。
         */
        func encoded(_ sample: SIMD4<Double>) -> SIMD4<Double> {
            let alpha = sample.w
            guard alpha > 0 else { return .zero }
            if !perceptual {
                return SIMD4(min(alpha, max(0, sample.x)), min(alpha, max(0, sample.y)),
                             min(alpha, max(0, sample.z)), alpha)
            }
            var values = SIMD3(sample.x, sample.y, sample.z) / alpha
            if hue != nil {
                values.z = sample.z
                values = EBookCSSColor.Perceptual.lab(fromLCH: values)
            }
            let rgb = EBookCSSColor.Perceptual.linearSRGB(fromLab: values)
            // Convert D65 linear sRGB to D65 linear Display P3 before applying its transfer curve.
            let p3 = SIMD3(0.822461969 * rgb.x + 0.177538031 * rgb.y,
                           0.033194199 * rgb.x + 0.966805801 * rgb.y,
                           0.017082631 * rgb.x + 0.072397441 * rgb.y + 0.910519929 * rgb.z)
            func gamma(_ component: Double) -> Double {
                let component = min(1, max(0, component))
                return component <= 0.0031308 ? 12.92 * component : 1.055 * pow(component, 1 / 2.4) - 0.055
            }
            return SIMD4(gamma(p3.x) * alpha, gamma(p3.y) * alpha, gamma(p3.z) * alpha, alpha)
        }
    }

    /**
     * @brief 解析后的单个色标条目及其可选中点过渡提示。
     */
    private struct Stop {
        /// @brief 色标颜色。
        let color: StopColor
        /// @brief 可选的显式色标位置；省略时按 CSS 规范均匀补齐。
        let position: Offset?
        /// @brief 可选的与下一色标之间的过渡中点提示（color hint）。
        var hint: Offset?
    }

    /// @brief 渐变几何形状与方向定义。
    private let shape: Shape
    /// @brief 是否为 `repeating-*` 周期重复渐变。
    private let repeats: Bool
    /// @brief 颜色插值空间与色相策略。
    private let interpolation: Interpolation
    /// @brief 色标列表（至少包含两个色标）。
    private let stops: [Stop]

    /**
     * @brief 从输入子串前缀解析首个 CSS 渐变函数并返回剩余未消费文本。
     *
     * @param input 待解析的 CSS 值子串。
     * @return 解析成功时返回 `(gradient, rest)` 元组；无法匹配合法渐变函数时返回 `nil`。
     */
    static func function(in input: Substring) -> (gradient: Self, rest: Substring)? {
        let text = input.drop(while: \.isWhitespace)
        guard let open = text.firstIndex(of: "(") else { return nil }
        let name = text[..<open].lowercased()
        let repeats = name.hasPrefix("repeating-")
        guard let kind = Kind(rawValue: repeats ? String(name.dropFirst("repeating-".count)) : name) else { return nil }
        let start = text.index(after: open)
        var depth = 1
        for index in text[start...].indices {
            if text[index] == "(" { depth += 1 }
            if text[index] == ")" { depth -= 1 }
            if depth == 0 {
                guard let gradient = parse(kind, repeats: repeats, body: text[start..<index]) else { return nil }
                return (gradient, text[text.index(after: index)...])
            }
        }
        return nil
    }

    /**
     * @brief 解析渐变函数括号内的前导配置（方向/形状/插值空间）与色标列表。
     *
     * @param kind 渐变类别。
     * @param repeats 是否为重复渐变。
     * @param body 括号内部的参数体子串。
     * @return 解析得到的渐变实例；语法无效或色标不足时返回 `nil`。
     */
    private static func parse(_ kind: Kind, repeats: Bool, body: Substring) -> Self? {
        var parts = EBookCSS.components(body, separatedBy: ",")
        guard (2...1025).contains(parts.count) else { return nil }
        let initial = EBookCSS.words(in: parts[0]).map { $0.lowercased() }
        let hasPrelude = initial.first.flatMap(color) == nil
        var prelude = hasPrelude ? initial : []
        var interpolation = Interpolation.srgb
        if let space = prelude.firstIndex(of: "in") {
            guard space + 1 < prelude.count else { return nil }
            var end = space + 1
            var hue: Hue?
            if end + 1 < prelude.count, let method = Hue(rawValue: prelude[end + 1]) {
                guard end + 2 < prelude.count, prelude[end + 2] == "hue" else { return nil }
                hue = method
                end += 2
            }
            guard let method = Interpolation(prelude[space + 1], hue: hue) else { return nil }
            interpolation = method
            prelude.removeSubrange(space...end)
        }
        guard let shape = shape(kind, prelude) else { return nil }
        if hasPrelude { parts.removeFirst() }
        var stops: [Stop] = []
        for part in parts {
            let tokens = EBookCSS.words(in: part).map(String.init)
            guard let first = tokens.first else { return nil }
            if let color = color(first) {
                let positions = tokens.dropFirst().compactMap { Offset($0, angular: kind == .conic) }
                guard positions.count <= 2, positions.count == tokens.count - 1 else { return nil }
                stops.append(Stop(color: color, position: positions.first))
                if positions.count == 2 { stops.append(Stop(color: color, position: positions[1])) }
            } else {
                guard tokens.count == 1, let hint = Offset(first, angular: kind == .conic),
                      let last = stops.indices.last, stops[last].hint == nil else { return nil }
                stops[last].hint = hint
            }
        }
        guard stops.count >= 2, stops.last?.hint == nil else { return nil }
        return Self(shape: shape, repeats: repeats, interpolation: interpolation, stops: stops)
    }

    /**
     * @brief 解析渐变前导参数中的方向、形状、尺寸与中心位置。
     *
     * @param kind 渐变类别。
     * @param tokens 移除色彩插值子句后的小写前导记号列表。
     * @return 解析成功的几何形态；语法无效时返回 `nil`。
     */
    private static func shape(_ kind: Kind, _ tokens: [String]) -> Shape? {
        switch kind {
        case .linear:
            if tokens.isEmpty { return .linear(angle: .pi) }
            if tokens.count == 1, let angle = angle(tokens[0]) { return .linear(angle: angle) }
            guard (2...3).contains(tokens.count), tokens[0] == "to" else { return nil }
            let x = tokens.contains("left") ? -1.0 : tokens.contains("right") ? 1.0 : 0.0
            let y = tokens.contains("top") ? -1.0 : tokens.contains("bottom") ? 1.0 : 0.0
            guard (x == 0 ? 0 : 1) + (y == 0 ? 0 : 1) == tokens.count - 1 else { return nil }
            return .corner(x: x, y: y)
        case .radial, .conic:
            let at = tokens.firstIndex(of: "at") ?? tokens.endIndex
            let head = Array(tokens[..<at])
            let position = at == tokens.endIndex ? "center" : tokens.dropFirst(at + 1).joined(separator: " ")
            guard let center = EBookMaskImage.Position.parse(position) else { return nil }
            if kind == .conic {
                if head.isEmpty { return .conic(angle: 0, center: center) }
                guard head.count == 2, head[0] == "from", let from = angle(head[1]) else { return nil }
                return .conic(angle: from, center: center)
            }
            let shapes = head.filter { $0 == "circle" || $0 == "ellipse" }
            guard shapes.count <= 1 else { return nil }
            let sizes = head.filter { $0 != "circle" && $0 != "ellipse" }
            if sizes.isEmpty { return .radial(.extent(.farthestCorner), circle: shapes.first == "circle", center: center) }
            if sizes.count == 1, let extent = Extent(rawValue: sizes[0]) {
                return .radial(.extent(extent), circle: shapes.first == "circle", center: center)
            }
            guard sizes.allSatisfy({ EBookMaskImage.isLength($0, negative: false) }) else { return nil }
            if sizes.count == 1, shapes.first != "ellipse", !sizes[0].hasSuffix("%") {
                return .radial(.circle(sizes[0]), circle: true, center: center)
            }
            if sizes.count == 2, shapes.first != "circle" {
                return .radial(.ellipse(sizes[0], sizes[1]), circle: false, center: center)
            }
            return nil
        }
    }

    /**
     * @brief 解析 CSS 角度值（`deg`、`grad`、`rad`、`turn` 或 `0`）并转换为弧度。
     *
     * @param token 角度记号字符串。
     * @return 对应的弧度值；语法不合法或超出安全范围时返回 `nil`。
     */
    private static func angle(_ token: String) -> CGFloat? {
        if Double(token) == 0 { return 0 }
        for (unit, factor) in [("grad", 0.9), ("deg", 1.0), ("rad", 180 / Double.pi), ("turn", 360.0)]
            where token.lowercased().hasSuffix(unit) {
            guard let value = Double(token.dropLast(unit.count)), value.isFinite, abs(value) <= 1e8 else { return nil }
            return value * factor * .pi / 180
        }
        return nil
    }

    /**
     * @brief 解析单个渐变色标颜色记号（支持 `currentcolor`、Oklab/Oklch 与其他绝对颜色）。
     *
     * @param source 颜色记号字符串。
     * @return 解析得到的 `StopColor`；无法识别为合法颜色时返回 `nil`。
     */
    private static func color(_ source: String) -> StopColor? {
        if EBookCSSColor.isCurrent(source) { return .current }
        if let color = EBookCSSColor.perceptual(source) { return .perceptual(color) }
        return EBookCSSColor.resolve(source).map(StopColor.value)
    }

    /**
     * @brief 已按具体参考尺寸归一化后的渐变色带求值器，负责分段采样、中点幂次过渡与平均色计算。
     */
    private final class Ramp {
        /**
         * @brief 色带上的单个已定标采样节点。
         */
        struct Point {
            /// @brief 节点沿渐变轴的归一化位置。
            var position: Double
            /// @brief 节点在插值工作空间中的原始四维分量。
            let components: SIMD4<Double>
            /// @brief 当前段过渡中点（color hint）对应的幂次指数，默认线性插值为 `1.0`。
            var exponent = 1.0
        }

        /// @brief 按单调非降序排列的色标节点数组。
        let points: [Point]
        /// @brief 是否按 `[first, last]` 周期循环采样。
        let repeats: Bool
        /// @brief 重复渐变的单周期跨度（`last.position - first.position`）。
        let period: Double
        /// @brief 插值色彩空间与编码策略。
        private let interpolation: Interpolation
        /// @brief 预先计算好的每段相邻端点预乘分量对。
        private let pairs: [(SIMD4<Double>, SIMD4<Double>)]

        /**
         * @brief 使用归一化色标节点列表初始化色带求值器。
         *
         * @param points 归一化色标节点数组（至少 2 个元素）。
         * @param repeats 是否周期重复。
         * @param interpolation 插值色彩空间策略。
         */
        init(points: [Point], repeats: Bool, interpolation: Interpolation) {
            self.points = points
            self.repeats = repeats
            self.interpolation = interpolation
            period = points.last!.position - points.first!.position
            pairs = zip(points, points.dropFirst()).map { interpolation.premultiplied($0.components, $1.components) }
        }

        /// @brief 单个重复周期内的加权平均预乘颜色（用于在极小周期退化时替代高频条纹）。
        var average: SIMD4<Double> {
            var total = SIMD4<Double>.zero
            for index in pairs.indices {
                let a = points[index], b = points[index + 1]
                let weight = period > 0 ? (b.position - a.position) / period : 1 / Double(points.count - 1)
                for step in 0..<8 {
                    total += segment(index, fraction: (Double(step) + 0.5) / 8) * (weight / 8)
                }
            }
            return total
        }

        /**
         * @brief 在第 `index` 段内按局部归一化参数 `fraction` 插值并编码颜色。
         *
         * @param index 分段索引。
         * @param fraction 段内插值比例（`[0, 1]`）。
         * @return 输出色彩空间下的预乘 RGBA 分量。
         */
        private func segment(_ index: Int, fraction: Double) -> SIMD4<Double> {
            let (a, b) = pairs[index]
            let exponent = points[index].exponent
            let t = if exponent == 0 { 1.0 }
                else if exponent.isInfinite { 0.0 }
                else if exponent == 1 { fraction }
                else { pow(fraction, exponent) }
            return interpolation.encoded(a + (b - a) * t)
        }

        /**
         * @brief 计算指定色标端点编码后的预乘颜色。
         *
         * @param index `points` 中的节点索引。
         * @return 编码后的预乘 RGBA 分量。
         */
        func endpoint(_ index: Int) -> SIMD4<Double> {
            let value = points[index].components
            return interpolation.encoded(interpolation.premultiplied(value, value).0)
        }

        /**
         * @brief 按渐变轴位置采样对应的预乘输出颜色。
         *
         * @param position 渐变轴上的采样位置。
         * @return 编码后的预乘 RGBA 分量。
         */
        func sample(at position: Double) -> SIMD4<Double> {
            let start = points[0].position
            var position = position
            if repeats, period > 0 {
                let phase = (position - start).truncatingRemainder(dividingBy: period)
                position = start + (phase < 0 ? phase + period : phase)
            }
            var low = 0
            var high = points.count
            while low < high {
                let index = low + (high - low) / 2
                if points[index].position <= position { low = index + 1 } else { high = index }
            }
            guard low > 0, low < points.count else {
                return endpoint(low == 0 ? 0 : points.count - 1)
            }
            let a = points[low - 1]
            let b = points[low]
            return segment(low - 1, fraction: (position - a.position) / (b.position - a.position))
        }

        // Core Graphics takes unassociated color components for a shading function.
        /**
         * @brief 将预乘 RGBA 分量解预乘并钳制为 Core Graphics 着色回调所需的非关联 RGBA 数组。
         *
         * @param color 预乘 RGBA 分量向量。
         * @return 长度为 4 的非关联 `[R, G, B, A]` 数组。
         */
        static func unassociated(_ color: SIMD4<Double>) -> [CGFloat] {
            let alpha = min(1, max(0, color.w))
            guard alpha > 0 else { return [0, 0, 0, 0] }
            return [min(1, max(0, color.x / alpha)), min(1, max(0, color.y / alpha)),
                    min(1, max(0, color.z / alpha)), alpha]
        }
    }

    /**
     * @brief 桥接 `Ramp` 与 `CGFunction` 回调生命周期的托管上下文封装。
     */
    private final class ShadingFunction {
        /// @brief 底层渐变色带求值器。
        let ramp: Ramp
        /// @brief 映射 `CGFunction` 输入域 `[0, 1]` 所需的渐变轴跨度倍率。
        let extent: Double

        /**
         * @brief 创建着色函数回调上下文。
         *
         * @param ramp 已构建的色带求值器。
         * @param extent 采样域上界倍率。
         */
        init(ramp: Ramp, extent: Double) {
            self.ramp = ramp
            self.extent = extent
        }

        /**
         * @brief 构造供 `CGShading` 使用的一维输入、四维输出 `CGFunction`。
         *
         * @return 创建成功的 `CGFunction`；底层创建失败时自动释放引用并返回 `nil`。
         */
        func make() -> CGFunction? {
            let info = Unmanaged.passRetained(self).toOpaque()
            var callbacks = CGFunctionCallbacks(version: 0, evaluate: { info, input, output in
                let callback = Unmanaged<ShadingFunction>.fromOpaque(info!).takeUnretainedValue()
                let color = Ramp.unassociated(callback.ramp.sample(at: input[0] * callback.extent))
                for index in 0..<4 { output[index] = color[index] }
            }, releaseInfo: { info in
                Unmanaged<ShadingFunction>.fromOpaque(info!).release()
            })
            guard let function = CGFunction(info: info, domainDimension: 1, domain: [0, 1], rangeDimension: 4,
                                            range: [0, 1, 0, 1, 0, 1, 0, 1], callbacks: &callbacks) else {
                Unmanaged<ShadingFunction>.fromOpaque(info).release()
                return nil
            }
            return function
        }
    }

    /**
     * @brief 按 CSS Images 规范补全缺省色标位置、强制单调递增并解析中点过渡幂次，构建色带 `Ramp`。
     *
     * @param distance 当前渐变轴总长度。
     * @param em 当前字体 `em` 基准尺寸。
     * @param currentColor 当前元素的 `currentcolor`。
     * @return 构建完成的色带求值器。
     */
    private func ramp(distance: CGFloat, em: CGFloat, currentColor: CGColor) -> Ramp {
        var offsets = stops.map { $0.position?.position(distance: distance, em: em) }
        offsets[0] = offsets[0] ?? 0
        offsets[offsets.count - 1] = offsets[offsets.count - 1] ?? 1
        var last = 0
        for index in offsets.indices.dropFirst() {
            guard let offset = offsets[index] else { continue }
            let start = offsets[last]!
            let end = max(start, offset)
            offsets[index] = end
            if index > last + 1 {
                for implicit in (last + 1)..<index {
                    offsets[implicit] = start + (end - start) * Double(implicit - last) / Double(index - last)
                }
            }
            last = index
        }
        let space = interpolation.inputSpace
        let points = stops.enumerated().map { index, stop -> Ramp.Point in
            let color = interpolation.components(stop.color, currentColor: currentColor, space: space)
            let t = offsets[index]!
            var point = Ramp.Point(position: t, components: color)
            if let hint = stop.hint, index + 1 < offsets.count, let next = offsets[index + 1], next > t {
                let h = (hint.position(distance: distance, em: em) - t) / (next - t)
                point.exponent = h <= 0 ? 0 : h >= 1 ? .infinity : log(0.5) / log(h)
            }
            return point
        }
        return Ramp(points: points, repeats: repeats, interpolation: interpolation)
    }

    /**
     * @brief 在给定目标瓦片矩形内将渐变绘制到图形上下文中。
     *
     * 线性与径向渐变优先使用原生 `CGShading` 矢量着色，圆锥渐变则在像素预算内光栅化绘制；
     * 当重复渐变在设备像素下的周期小于半像素时，按规范退化为平均色纯色填充。
     *
     * @param context 目标 Core Graphics 绘制上下文。
     * @param rect 渐变参考盒矩形。
     * @param em 当前字体 `em` 基准尺寸。
     * @param currentColor 当前元素的 `currentcolor`。
     * @param pixelLimit 圆锥渐变光栅化允许的最大像素总数预算。
     */
    func draw(in context: CGContext, rect: CGRect, em: CGFloat, currentColor: CGColor, pixelLimit: Int) {
        guard !rect.isEmpty, rect.width.isFinite, rect.height.isFinite, !Task.isCancelled else { return }
        let space = interpolation.outputSpace
        context.saveGState()
        defer { context.restoreGState() }
        context.clip(to: rect)
        let device = context.userSpaceToDeviceSpaceTransform
        let scaleX = hypot(device.a, device.b)
        let scaleY = hypot(device.c, device.d)
        func origin(_ center: EBookMaskImage.Position) -> CGPoint {
            CGPoint(x: rect.minX + center.x.offset(freeSpace: rect.width, em: em),
                    y: rect.minY + center.y.offset(freeSpace: rect.height, em: em))
        }
        func paint(_ color: SIMD4<Double>) {
            guard let fill = CGColor(colorSpace: space, components: Ramp.unassociated(color)) else { return }
            context.setFillColor(fill)
            context.fill(rect)
        }
        switch shape {
        case .linear, .corner:
            let direction: CGPoint
            switch shape {
            case .linear(let angle): direction = CGPoint(x: sin(angle), y: -cos(angle))
            case .corner(let x, let y):
                let dx = x * rect.height
                let dy = y * rect.width
                let magnitude = hypot(dx, dy)
                direction = CGPoint(x: dx / magnitude, y: dy / magnitude)
            default: return
            }
            let distance = abs(rect.width * direction.x) + abs(rect.height * direction.y)
            guard distance > 0 else { return }
            let ramp = ramp(distance: distance, em: em, currentColor: currentColor)
            let deviceDistance = distance * hypot(direction.x * device.a + direction.y * device.c,
                                                   direction.x * device.b + direction.y * device.d)
            if repeats && ramp.period * deviceDistance < 0.5 { paint(ramp.average); return }
            let dx = direction.x * distance / 2
            let dy = direction.y * distance / 2
            if let function = ShadingFunction(ramp: ramp, extent: 1).make(),
               let shading = CGShading(axialSpace: space, start: CGPoint(x: rect.midX - dx, y: rect.midY - dy),
                    end: CGPoint(x: rect.midX + dx, y: rect.midY + dy), function: function, extendStart: true, extendEnd: true) {
                context.drawShading(shading)
            }
        case let .radial(ending, circle, center):
            let focus = origin(center)
            let radii = Self.radii(ending, circle: circle, center: focus, box: rect, em: em)
            let ramp = ramp(distance: radii.width > 0 ? radii.width : 1, em: em, currentColor: currentColor)
            if radii.height == 0 || (radii.width == 0 && circle) {
                paint(repeats ? ramp.average : ramp.endpoint(ramp.points.count - 1))
                return
            }
            let rx = max(radii.width, 1e-6)
            let ry = max(radii.height, 1e-6)
            if repeats && ramp.period * min(rx * scaleX, ry * scaleY) < 0.5 { paint(ramp.average); return }
            let cornersX = [abs(rect.minX - focus.x), abs(rect.maxX - focus.x)]
            let cornersY = [abs(rect.minY - focus.y), abs(rect.maxY - focus.y)]
            let extent = max(1, hypot(cornersX.max()! / rx, cornersY.max()! / ry))
            guard let function = ShadingFunction(ramp: ramp, extent: extent).make(),
                  let shading = CGShading(radialSpace: space, start: .zero, startRadius: 0, end: .zero, endRadius: extent,
                                          function: function, extendStart: false, extendEnd: true) else { return }
            context.translateBy(x: focus.x, y: focus.y)
            context.scaleBy(x: rx, y: ry)
            context.drawShading(shading)
        case let .conic(angle, center):
            let ramp = ramp(distance: 1, em: em, currentColor: currentColor)
            let focus = origin(center)
            let radius = hypot(max(abs(rect.minX - focus.x), abs(rect.maxX - focus.x)),
                               max(abs(rect.minY - focus.y), abs(rect.maxY - focus.y)))
            if repeats && ramp.period * radius * max(scaleX, scaleY) * 2 * .pi < 0.5 { paint(ramp.average); return }
            Self.drawConic(ramp, in: rect.intersection(context.boundingBoxOfClipPath), focus: focus,
                           angle: angle, context: context, space: space,
                           deviceScale: CGSize(width: scaleX, height: scaleY), limit: pixelLimit)
        }
    }

    /**
     * @brief 根据径向渐变尺寸模式、中心点与渐变盒计算结束形状的水平和垂直半径。
     *
     * @param size 径向渐变尺寸定义。
     * @param circle 结束形状是否为正圆。
     * @param center 渐变中心点坐标。
     * @param box 渐变参考盒矩形。
     * @param em 当前字体 `em` 基准尺寸。
     * @return 计算得到的 `(rx, ry)` 半径尺寸。
     */
    private static func radii(_ size: RadialSize, circle: Bool, center: CGPoint, box: CGRect, em: CGFloat) -> CGSize {
        switch size {
        case .circle(let value):
            let radius = EBookFixedPage.length(value, em: em) ?? 0
            return CGSize(width: radius, height: radius)
        case let .ellipse(x, y):
            return CGSize(width: EBookFixedPage.length(x, relative: box.width, em: em) ?? 0,
                          height: EBookFixedPage.length(y, relative: box.height, em: em) ?? 0)
        case .extent(let extent):
            let x = [abs(center.x - box.minX), abs(box.maxX - center.x)]
            let y = [abs(center.y - box.minY), abs(box.maxY - center.y)]
            let closest = extent == .closestSide || extent == .closestCorner
            let corner = extent == .closestCorner || extent == .farthestCorner
            let dx = closest ? x.min()! : x.max()!
            let dy = closest ? y.min()! : y.max()!
            if circle {
                let radius = corner ? hypot(dx, dy) : closest ? min(dx, dy) : max(dx, dy)
                return CGSize(width: radius, height: radius)
            }
            let scale: CGFloat = corner ? sqrt(2) : 1
            return CGSize(width: dx * scale, height: dy * scale)
        }
    }

    /**
     * @brief 在给定像素预算与最大边长约束内，将圆锥渐变逐像素采样为位图并绘制到上下文中。
     *
     * @param ramp 已构建的色带求值器。
     * @param rect 实际可见的绘制矩形区域。
     * @param focus 圆锥渐变中心点坐标。
     * @param angle 渐变起始旋转角度（弧度）。
     * @param context 目标 Core Graphics 上下文。
     * @param space 输出位图色彩空间。
     * @param deviceScale 当前上下文沿 X/Y 轴的设备缩放比例。
     * @param limit 允许分配的最大总像素数上限。
     */
    private static func drawConic(_ ramp: Ramp, in rect: CGRect, focus: CGPoint, angle: CGFloat, context: CGContext,
                                  space: CGColorSpace, deviceScale: CGSize, limit: Int) {
        guard !rect.isEmpty else { return }
        let targetWidth = max(1, rect.width * deviceScale.width)
        let targetHeight = max(1, rect.height * deviceScale.height)
        guard targetWidth.isFinite, targetHeight.isFinite else { return }
        let scale = min(1, 4096 / targetWidth, 4096 / targetHeight,
                        sqrt(CGFloat(limit) / targetWidth / targetHeight))
        let width = max(1, Int((targetWidth * scale).rounded(.down)))
        let height = max(1, Int((targetHeight * scale).rounded(.down)))
        let stepX = rect.width / CGFloat(width)
        let stepY = rect.height / CGFloat(height)
        let turn = angle.truncatingRemainder(dividingBy: 2 * .pi) / (2 * .pi)
        var bytes = Data(count: width * height * 4)
        bytes.withUnsafeMutableBytes { raw in
            let pixels = raw.bindMemory(to: UInt8.self)
            for row in 0..<height {
                let y = rect.minY + (CGFloat(row) + 0.5) * stepY - focus.y
                for column in 0..<width {
                    let x = rect.minX + (CGFloat(column) + 0.5) * stepX - focus.x
                    let direction = atan2(x, -y) / (2 * .pi) - turn
                    let color = ramp.sample(at: direction - floor(direction))
                    let index = (row * width + column) * 4
                    for component in 0..<4 {
                        pixels[index + component] = UInt8((min(1, max(0, color[component])) * 255).rounded())
                    }
                }
            }
        }
        guard let provider = CGDataProvider(data: bytes as CFData),
              let image = CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4,
                                 space: space, bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue)
                                    .union(.byteOrder32Big), provider: provider, decode: nil,
                                 shouldInterpolate: true, intent: .defaultIntent) else { return }
        context.translateBy(x: rect.minX, y: rect.maxY)
        context.scaleBy(x: 1, y: -1)
        context.draw(image, in: CGRect(origin: .zero, size: rect.size))
    }
}
