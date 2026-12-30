/**
 * @file Path.swift
 * @brief SVG 路径（`d` 属性）有界解析器、椭圆弧转三次贝塞尔曲线算法及二维点便捷运算扩展。
 * @note 改编自 MVG/SVGPath，在共享双精度几何类型中保留路径数据。
 */

// Adapted from MVG/SVGPath. Keep path data in shared double-precision geometry.
import Foundation
import GraphicsCore

/**
 * @brief 为 `Point2D` 提供无标签初始化、零点常量以及向量加减运算辅助扩展。
 */
extension Point2D {
    /**
     * @brief 使用无标签的 `x`、`y` 双精度坐标构造二维点。
     *
     * @param x 横坐标值。
     * @param y 纵坐标值。
     */
    init(_ x: Double, _ y: Double) { self.init(x: x, y: y) }

    /// @brief 原点 `(0, 0)` 常量。
    static let zero = Point2D(0, 0)

    /**
     * @brief 计算两个二维点/向量的逐分量和。
     *
     * @param a 第一个操作数。
     * @param b 第二个操作数。
     * @return 坐标相加后的新 `Point2D`。
     */
    static func + (a: Self, b: Self) -> Self { Self(a.x + b.x, a.y + b.y) }

    /**
     * @brief 计算两个二维点/向量的逐分量差。
     *
     * @param a 被减数。
     * @param b 减数。
     * @return 坐标相减后的新 `Point2D`。
     */
    static func - (a: Self, b: Self) -> Self { Self(a.x - b.x, a.y - b.y) }
}

/**
 * @brief 为 `Point2D` 提供文件内有限性校验辅助扩展。
 */
private extension Point2D {
    /**
     * @brief 校验当前点的 `x` 与 `y` 分量均为有限浮点数。
     *
     * @return 校验通过时返回自身。
     * @throws SVGError.invalidGeometry 当任一坐标为 NaN 或无穷大时抛出。
     */
    func checked() throws -> Point2D {
        guard x.isFinite, y.isFinite else { throw SVGError.invalidGeometry }
        return self
    }
}

/**
 * @brief 为 `PathElement2D` 数组提供 SVG 椭圆弧段离散化扩展。
 */
private extension Array where Element == PathElement2D {
    /**
     * @brief 将 SVG 端点参数化椭圆弧转换为一段或多段三次贝塞尔曲线并追加到路径数组末尾。
     *
     * @param start 弧段起点坐标。
     * @param end 弧段终点坐标（与起点重合时忽略）。
     * @param radii 椭圆 x、y 半轴长度（任一半轴为 0 时退化为直线段）。
     * @param rotation 椭圆 x 轴旋转角度（单位：度）。
     * @param large 大弧标志（`large-arc-flag`）。
     * @param sweep 顺/逆时针扫掠方向标志（`sweep-flag`）。
     * @throws SVGError.invalidGeometry 当缩放系数、角度或生成控制点出现非有限数值时抛出。
     */
    mutating func arc(
        from start: Point2D, to end: Point2D, radii: Point2D, rotation: Double,
        large: Bool, sweep: Bool
    ) throws {
        guard start != end else { return }
        var rx = abs(radii.x)
        var ry = abs(radii.y)
        guard rx > 0, ry > 0 else {
            append(.line(end))
            return
        }
        let angle = rotation * .pi / 180
        let c = cos(angle)
        let s = sin(angle)
        let dx = (start.x - end.x) / 2
        let dy = (start.y - end.y) / 2
        var x = (c * dx + s * dy) / rx
        var y = (-s * dx + c * dy) / ry
        let length = hypot(x, y)
        guard length > 0, length.isFinite else { throw SVGError.invalidGeometry }
        if length > 1 {
            rx *= length
            ry *= length
            x /= length
            y /= length
        }
        let k = (large == sweep ? -1.0 : 1.0) * sqrt(Swift.max(0, 1 / (x * x + y * y) - 1))
        let cx = k * y
        let cy = -k * x
        let theta = atan2(y - cy, x - cx)
        var delta = atan2(-y - cy, -x - cx) - theta
        if sweep && delta < 0 { delta += 2 * .pi }
        if !sweep && delta > 0 { delta -= 2 * .pi }
        guard delta.isFinite else { throw SVGError.invalidGeometry }
        let n = Swift.max(1, Int(ceil(abs(delta) / (.pi / 2))))
        let step = delta / Double(n)
        let tangent = 4 / 3 * tan(step / 4)
        func at(_ a: Double, _ t: Double) -> Point2D {
            let u = rx * (cx + cos(a) - t * sin(a))
            let v = ry * (cy + sin(a) + t * cos(a))
            return Point2D(
                c * u - s * v + start.x - dx, s * u + c * v + start.y - dy)
        }
        for i in 0..<n {
            let a = theta + Double(i) * step
            let b = a + step
            try append(.cubic(at(a, tangent).checked(), at(b, -tangent).checked(),
                              i == n - 1 ? end : at(b, 0).checked()))
        }
    }
}

/**
 * @brief SVG 路径数据与数值序列的字节级流式词法与语法解析器。
 */
struct SVGPathParser {
    /// @brief 待扫描的 UTF-8 原始字节数组。
    let bytes: [UInt8]
    /// @brief 当前扫描游标在 `bytes` 中的字节索引。
    var cursor = 0
    /// @brief 椭圆弧拆分为多段三次贝塞尔曲线时生成的内部衔接段索引集合。
    var arcInteriors = Set<Int>()
    /// @brief 指示当前位置是否允许消费一个参数分隔逗号。
    var allowComma = false
    /// @brief 当前游标位置的字节值；到达末尾时返回 `0`。
    var next: UInt8 { cursor < bytes.count ? bytes[cursor] : 0 }
    /// @brief 指示当前字节是否为 ASCII 数字 `'0'...'9'`。
    var digit: Bool { next >= 48 && next <= 57 }

    /**
     * @brief 跳过当前游标处连续的 ASCII 空白字符（空格、制表符、换行符、回车符）。
     */
    mutating func whitespace() {
        while next == 32 || next == 9 || next == 10 || next == 13 { cursor += 1 }
    }

    /**
     * @brief 消费 SVG 数值或标志参数之间的空白与至多一个可选逗号分隔符。
     */
    mutating func separator() {
        whitespace()
        defer { allowComma = true }
        if next == 44 && allowComma {
            cursor += 1
            whitespace()
        }
    }

    /**
     * @brief 从当前游标处解析一个 SVG 浮点数（支持正负号、小数部分与科学计数法）。
     *
     * @return 解析得到的有限双精度浮点数。
     * @throws SVGError.invalidGeometry 当文本无法构成合法有限浮点数时抛出。
     */
    mutating func number() throws -> Double {
        separator()
        let start = cursor
        let negative = next == 45
        if next == 43 || negative { cursor += 1 }
        // Up to 15 digits and the decimal divisor are exact integers in
        // binary64. A single division rounds once, like the general parser.
        var magnitude: UInt64 = 0
        let first = cursor
        while digit {
            magnitude = magnitude &* 10 &+ UInt64(next - 48)
            cursor += 1
        }
        var digits = cursor - first
        var divisor: UInt64 = 1
        if next == 46 {
            cursor += 1
            let fraction = cursor
            while digit {
                magnitude = magnitude &* 10 &+ UInt64(next - 48)
                divisor &*= 10
                cursor += 1
            }
            digits += cursor - fraction
        }
        if digits > 0 && digits <= 15 && next != 101 && next != 69 {
            let n = Double(magnitude) / Double(divisor)
            return negative ? -n : n
        }
        // Long mantissas and exponents use the original bytes, never the
        // possibly wrapped accumulator above.
        if next == 101 || next == 69 {
            cursor += 1
            if next == 43 || next == 45 { cursor += 1 }
            while digit { cursor += 1 }
        }
        guard let n = Double(String(decoding: bytes[start..<cursor], as: UTF8.self)), n.isFinite else {
            throw SVGError.invalidGeometry
        }
        return n
    }

    /**
     * @brief 解析一对坐标值并叠加至指定基准点，返回经有限性校验后的二维点。
     *
     * @param base 相对命令时为当前点，绝对命令时为原点 `.zero`。
     * @return 叠加后的有限 `Point2D`。
     * @throws SVGError.invalidGeometry 当数值非法或叠加结果非有限时抛出。
     */
    mutating func point(_ base: Point2D) throws -> Point2D {
        try (base + Point2D(number(), number())).checked()
    }

    /**
     * @brief 解析 SVG 椭圆弧命令中的单字符布尔标志（`'0'` 或 `'1'`）。
     *
     * @return `'1'` 返回 `true`，`'0'` 返回 `false`。
     * @throws SVGError.invalidGeometry 当当前字符既不是 `'0'` 也不是 `'1'` 时抛出。
     */
    mutating func flag() throws -> Bool {
        separator()
        guard next == 48 || next == 49 else { throw SVGError.invalidGeometry }
        defer { cursor += 1 }
        return next == 49
    }

    /**
     * @brief 解析完整 SVG 路径命令序列（`M/L/H/V/C/S/Q/T/A/Z` 及对应小写相对命令）为路径元素数组。
     *
     * @param limit 允许生成的最大路径段数与操作步数上限。
     * @return 解析得到的 `PathElement2D` 数组。
     * @throws SVGError.invalidGeometry 当首条命令不是 `M`/`m`、命令非法或参数无效时抛出。
     * @throws SVGError.limitExceeded 当生成的路径段数或命令步数超过 `limit` 时抛出。
     * @throws CancellationError 当当前并发任务被取消时抛出。
     */
    mutating func parse(limit: Int) throws -> [PathElement2D] {
        var path = [PathElement2D]()
        try appendPath(to: &path, limit: limit)
        return path
    }

    // SVG Paths §4.9. A bearing changes relative coordinates without
    // creating a segment or marker vertex. Keep quarter turns exact.
    private struct Bearing {
        let degrees: Double
        let c, s: Double

        init(_ angle: Double = 0) {
            degrees = angle.truncatingRemainder(dividingBy: 360)
            switch degrees {
            case 0: (c, s) = (1, 0)
            case 90, -270: (c, s) = (0, 1)
            case 180, -180: (c, s) = (-1, 0)
            case 270, -90: (c, s) = (0, -1)
            default:
                let radians = degrees * .pi / 180
                (c, s) = (cos(radians), sin(radians))
            }
        }

        func offset(_ x: Double, _ y: Double) -> Point2D {
            // The draft defines h along (cos, sin) and v along (sin, cos).
            Point2D(x * c + y * s, x * s + y * c)
        }
    }

    private mutating func coordinate(_ base: Point2D, _ bearing: Bearing) throws -> Point2D {
        if bearing.degrees == 0 { return try point(base) }
        return try (base + bearing.offset(number(), number())).checked()
    }

    // Each complete argument group commits one segment. Document parsing can
    // keep that prefix, while standalone pathData and CSS path() remain strict.
    mutating func appendPath(to path: inout [PathElement2D], limit: Int) throws {
        var operations = 0
        var op: UInt8 = 0
        var relative = false
        var current = Point2D.zero
        var start = Point2D.zero
        var bearing = Bearing()
        var segmentStart: Point2D?
        var cubic: Point2D?
        var quad: Point2D?
        while true {
            whitespace()
            guard path.count <= limit else { throw SVGError.limitExceeded }
            if cursor == bytes.count { return }
            if path.count >= limit { throw SVGError.limitExceeded }
            if operations % 1024 == 0 { try Task.checkCancellation() }
            operations += 1
            guard operations <= limit else { throw SVGError.limitExceeded }
            if (65...90).contains(next) || (97...122).contains(next) {
                allowComma = false
                relative = next >= 97
                op = next & 0xdf
                cursor += 1
            }
            if path.isEmpty && op != UInt8(ascii: "M") { throw SVGError.invalidGeometry }
            let base = relative ? current : .zero
            let axes = relative ? bearing : Bearing()
            let previous = current
            let oldCubic = cubic
            let oldQuad = quad
            cubic = nil
            quad = nil
            switch op {
            case UInt8(ascii: "B"):
                let angle = try number().truncatingRemainder(dividingBy: 360)
                var direction = 0.0
                if relative {
                    // Only b needs the endpoint tangent. A split arc ends in
                    // a cubic, and coincident controls use the next distinct point.
                    var from = segmentStart ?? current
                    if segmentStart != nil {
                        switch path.last {
                        case .move: from = current
                        case .cubic(let a, let b, _) where b != current || a != current:
                            from = b == current ? a : b
                        case .quad(let a, _) where a != current: from = a
                        default: break
                        }
                    }
                    direction = from == current ? bearing.degrees
                        : atan2(current.y - from.y, current.x - from.x) * 180 / .pi
                }
                bearing = Bearing(direction + angle)
                segmentStart = nil
                continue
            case UInt8(ascii: "M"):
                current = try coordinate(base, axes)
                path.append(.move(current))
                start = current
                op = UInt8(ascii: "L")
            case UInt8(ascii: "H"):
                let x = try number()
                current = try (relative ? current + axes.offset(x, 0) : Point2D(x, current.y)).checked()
                path.append(.line(current))
            case UInt8(ascii: "V"):
                let y = try number()
                current = try (relative ? current + axes.offset(0, y) : Point2D(current.x, y)).checked()
                path.append(.line(current))
            case UInt8(ascii: "L"):
                current = try coordinate(base, axes)
                path.append(.line(current))
            case UInt8(ascii: "C"), UInt8(ascii: "S"):
                let a = try op == UInt8(ascii: "C") ? coordinate(base, axes) : (current + (current - (oldCubic ?? current))).checked()
                let b = try coordinate(base, axes)
                current = try coordinate(base, axes)
                path.append(.cubic(a, b, current))
                cubic = b
            case UInt8(ascii: "Q"), UInt8(ascii: "T"):
                let a = try op == UInt8(ascii: "Q") ? coordinate(base, axes) : (current + (current - (oldQuad ?? current))).checked()
                current = try coordinate(base, axes)
                path.append(.quad(a, current))
                quad = a
            case UInt8(ascii: "A"):
                let radii = try point(.zero)
                let rotation = try number() + axes.degrees
                let large = try flag()
                let sweep = try flag()
                let p = try coordinate(base, axes)
                let first = path.count
                do {
                    try path.arc(from: current, to: p, radii: radii, rotation: rotation, large: large, sweep: sweep)
                } catch {
                    path.removeSubrange(first...)
                    throw error
                }
                if path.count > first + 1 { arcInteriors.formUnion(first..<(path.count - 1)) }
                if path.count == first { continue }
                current = p
            case UInt8(ascii: "Z"):
                path.append(.close)
                current = start
                op = 0
            default: throw SVGError.invalidGeometry
            }
            segmentStart = previous
        }
    }
}

/**
 * @brief 为外部模块（MVG、EBook）暴露独立的 SVG 路径解析入口。
 */
extension SVGDocument {
    /**
     * @brief 使用与 SVG 文档一致的有界扫描器解析独立的 `d` 路径属性字符串。
     *
     * @param value SVG `d` 路径数据字符串。
     * @return 解析得到的 `PathElement2D` 数组（段数上限 1,000,000）。
     * @throws SVGError.invalidGeometry 当路径语法或数值非法时抛出。
     * @throws SVGError.limitExceeded 当路径段数或命令步数超出上限时抛出。
     * @throws CancellationError 当当前并发任务被取消时抛出。
     */
    @_spi(MVG) @_spi(EBook) public static func pathData(_ value: String) throws -> [PathElement2D] {
        try Task.checkCancellation()
        var parser = SVGPathParser(bytes: Array(value.utf8))
        return try parser.parse(limit: 1_000_000)
    }
}
