/**
 * @file Geometry.swift
 * @brief 定义二维基础几何值类型、路径元素、数值校验错误以及 64 位浮点几何运算工具。
 */

/**
 * @brief 表示双精度二维平面上的坐标点或二维向量。
 */
public struct Point2D: Sendable, Hashable {
    /// @brief 分别表示横坐标 `x` 与纵坐标 `y`。
    public let x, y: Double

    /**
     * @brief 使用指定横纵坐标初始化二维点。
     *
     * @param x 横坐标值。
     * @param y 纵坐标值。
     */
    public init(x: Double, y: Double) { self.x = x; self.y = y }
}

/**
 * @brief 表示双精度二维尺寸（宽度与高度）。
 */
public struct Size2D: Sendable, Hashable {
    /// @brief 分别表示宽度 `width` 与高度 `height`。
    public let width, height: Double

    /**
     * @brief 使用指定宽度与高度初始化二维尺寸。
     *
     * @param width 宽度值。
     * @param height 高度值。
     */
    public init(width: Double, height: Double) { self.width = width; self.height = height }
}

/**
 * @brief 表示由原点与尺寸定义的双精度二维轴对齐矩形。
 */
public struct Rect2D: Sendable, Hashable {
    /// @brief 矩形的原点坐标。
    public let origin: Point2D
    /// @brief 矩形的宽度与高度尺寸。
    public let size: Size2D

    /**
     * @brief 使用原点和尺寸初始化二维矩形。
     *
     * @param origin 矩形原点。
     * @param size 矩形尺寸。
     */
    public init(origin: Point2D, size: Size2D) { self.origin = origin; self.size = size }
}

/**
 * @brief 表示二维仿射变换矩阵，按列向量形式映射点 `(x, y)` 为 `(a*x + c*y + tx, b*x + d*y + ty)`。
 */
public struct Affine2D: Sendable, Hashable {
    /// @brief 分别表示线性变换矩阵元素 `a, b, c, d` 以及平移分量 `tx, ty`。
    public let a, b, c, d, tx, ty: Double

    /**
     * @brief 使用六个仿射矩阵分量初始化二维仿射变换。
     *
     * @param a 线性部分 `(0, 0)` 元素（X 轴缩放/旋转分量）。
     * @param b 线性部分 `(1, 0)` 元素（X 轴对 Y 轴的错切/旋转分量）。
     * @param c 线性部分 `(0, 1)` 元素（Y 轴对 X 轴的错切/旋转分量）。
     * @param d 线性部分 `(1, 1)` 元素（Y 轴缩放/旋转分量）。
     * @param tx X 方向平移量。
     * @param ty Y 方向平移量。
     */
    public init(a: Double, b: Double, c: Double, d: Double, tx: Double, ty: Double) {
        self.a = a; self.b = b; self.c = c; self.d = d; self.tx = tx; self.ty = ty
    }
}

/**
 * @brief 表示构成二维矢量路径的基本绘图指令元素。
 */
public enum PathElement2D: Sendable, Hashable {
    /// @brief 移动当前点至指定位置以开启新的子路径。
    case move(Point2D)
    /// @brief 从当前点绘制直线段至目标端点。
    case line(Point2D)
    /// @brief 以单个控制点和目标端点绘制二次贝塞尔曲线。
    case quad(Point2D, Point2D)
    /// @brief 以两个控制点和目标端点绘制三次贝塞尔曲线。
    case cubic(Point2D, Point2D, Point2D)
    /// @brief 以直线闭合当前子路径，回到子路径起点。
    case close
}

/**
 * @brief 表示图形数值与几何运算过程中的校验错误类型。
 */
public enum GraphicsValueError: Error {
    /// @brief 输入或中间计算结果包含 NaN 或无穷大等非有限浮点数。
    case nonFinite
    /// @brief 数值超出业务或数学定义的有效取值范围。
    case outOfRange
    /// @brief 仿射变换矩阵奇异（行列式为零）而不可逆。
    case singular
}

/**
 * @brief 校验传入的所有双精度浮点数是否均为有限值。
 *
 * @param values 待检查的变长浮点数列表。
 * @throws GraphicsValueError.nonFinite 当任意数值为 NaN 或无穷大时抛出。
 */
func requireFinite(_ values: Double...) throws {
    guard values.allSatisfy(\.isFinite) else { throw GraphicsValueError.nonFinite }
}

/**
 * @brief 为 `Point2D` 提供内部数值合法性校验方法。
 */
extension Point2D {
    /**
     * @brief 校验点的 `x`、`y` 坐标均为有限浮点数。
     *
     * @throws GraphicsValueError.nonFinite 当任一坐标为非有限值时抛出。
     */
    func validate() throws { try requireFinite(x, y) }
}

/**
 * @brief 为 `Size2D` 提供内部数值合法性校验方法。
 */
extension Size2D {
    /**
     * @brief 校验尺寸的宽度与高度均为非负有限浮点数。
     *
     * @throws GraphicsValueError.nonFinite 当宽度或高度为非有限值时抛出。
     * @throws GraphicsValueError.outOfRange 当宽度或高度小于 `0` 时抛出。
     */
    func validate() throws {
        try requireFinite(width, height)
        guard width >= 0, height >= 0 else { throw GraphicsValueError.outOfRange }
    }
}

/**
 * @brief 为 `Affine2D` 提供内部数值有限性校验方法。
 */
extension Affine2D {
    /**
     * @brief 校验仿射矩阵全部六个分量均为有限浮点数并返回自身。
     *
     * @return 通过校验的当前仿射矩阵。
     * @throws GraphicsValueError.nonFinite 当任意矩阵分量为非有限值时抛出。
     */
    func checked() throws -> Self {
        try requireFinite(a, b, c, d, tx, ty)
        return self
    }
}

/**
 * @brief 提供基于 64 位浮点数的数值稳健几何运算命名空间。
 */
public enum Geometry64 {
    /**
     * @brief 复合两个二维仿射变换，等价于先应用 `inner` 再应用 `outer`（矩阵乘法 `outer * inner`）。
     *
     * @param outer 外层仿射变换。
     * @param inner 内层仿射变换。
     * @return 复合后的有限二维仿射变换。
     * @throws GraphicsValueError.nonFinite 当输入或复合结果包含非有限值时抛出。
     */
    public static func compose(_ outer: Affine2D, _ inner: Affine2D) throws -> Affine2D {
        let l = try outer.checked()
        let r = try inner.checked()
        return try Affine2D(
            a: l.a * r.a + l.c * r.b, b: l.b * r.a + l.d * r.b,
            c: l.a * r.c + l.c * r.d, d: l.b * r.c + l.d * r.d,
            tx: l.a * r.tx + l.c * r.ty + l.tx,
            ty: l.b * r.tx + l.d * r.ty + l.ty
        ).checked()
    }

    /**
     * @brief 计算二维仿射变换的逆矩阵，并在求行列式前对列向量进行 2 的幂缩放以降低溢出/下溢风险。
     *
     * @param transform 待求逆的二维仿射变换。
     * @return 对应的有限逆仿射变换矩阵。
     * @throws GraphicsValueError.nonFinite 当输入或逆矩阵分量溢出为非有限值时抛出。
     * @throws GraphicsValueError.singular 当矩阵线性部分退化或行列式为零时抛出。
     */
    public static func inverse(_ transform: Affine2D) throws -> Affine2D {
        let t = try transform.checked()
        // Scale each column by a power of two before taking the determinant.
        let x = max(abs(t.a), abs(t.b)), y = max(abs(t.c), abs(t.d))
        guard x > 0, y > 0 else { throw GraphicsValueError.singular }
        let sx = Double(sign: .plus, exponent: x.exponent, significand: 1)
        let sy = Double(sign: .plus, exponent: y.exponent, significand: 1)
        let a = t.a / sx, b = t.b / sx, c = t.c / sy, d = t.d / sy
        let bc = b * c
        let det = (-bc).addingProduct(a, d) + bc.addingProduct(-b, c)
        guard det != 0 else { throw GraphicsValueError.singular }
        let ia = d / det / sx, ib = -b / det / sy
        let ic = -c / det / sx, id = a / det / sy
        return try Affine2D(a: ia, b: ib, c: ic, d: id,
                            tx: -(ia * t.tx + ic * t.ty),
                            ty: -(ib * t.tx + id * t.ty)).checked()
    }

    /**
     * @brief 按 CSS 圆角缩减规则将矩形四角圆角半径等比缩放以适配目标矩形尺寸。
     *
     * @param size 目标矩形的宽与高，均须非负且有限。
     * @param topLeft 左上角椭圆圆角半径。
     * @param topRight 右上角椭圆圆角半径。
     * @param bottomRight 右下角椭圆圆角半径。
     * @param bottomLeft 左下角椭圆圆角半径。
     * @return 经统一最小比例系数约束后的四个角半径元组。
     * @throws GraphicsValueError.nonFinite 当任意输入尺寸或相邻半径之和为非有限值时抛出。
     * @throws GraphicsValueError.outOfRange 当矩形或圆角半径包含负值时抛出。
     */
    public static func fittedRadii(in size: Size2D, topLeft: Size2D, topRight: Size2D,
                                   bottomRight: Size2D, bottomLeft: Size2D) throws
        -> (topLeft: Size2D, topRight: Size2D, bottomRight: Size2D, bottomLeft: Size2D) {
        for value in [size, topLeft, topRight, bottomRight, bottomLeft] { try value.validate() }
        var factor = 1.0
        func constrain(_ edge: Double, _ sum: Double) throws {
            try requireFinite(sum)
            if sum > edge { factor = min(factor, edge / sum) }
        }
        try constrain(size.width, topLeft.width + topRight.width)
        try constrain(size.width, bottomLeft.width + bottomRight.width)
        try constrain(size.height, topLeft.height + bottomLeft.height)
        try constrain(size.height, topRight.height + bottomRight.height)
        func fit(_ radius: Size2D) -> Size2D {
            Size2D(width: radius.width * factor, height: radius.height * factor)
        }
        return (fit(topLeft), fit(topRight), fit(bottomRight), fit(bottomLeft))
    }
}

extension Geometry64 {
    @_spi(Rendering) public static func checked(_ point: Point2D) throws -> Point2D {
        try point.validate()
        return point
    }

    @_spi(Rendering) public static func checked(_ rect: Rect2D) throws -> Rect2D {
        try rect.origin.validate()
        try rect.size.validate()
        return rect
    }

    @_spi(Rendering) public static func checked(_ transform: Affine2D) throws -> Affine2D {
        try transform.checked()
    }

    @_spi(Rendering) public static func apply(_ t: Affine2D, to p: Point2D) throws -> Point2D {
        try checked(Point2D(x: t.a * p.x + t.c * p.y + t.tx, y: t.b * p.x + t.d * p.y + t.ty))
    }

    @_spi(Rendering) public static func apply(_ t: Affine2D, to path: [PathElement2D]) throws -> [PathElement2D] {
        try path.map { element in
            switch element {
            case .move(let p): return try .move(apply(t, to: p))
            case .line(let p): return try .line(apply(t, to: p))
            case .quad(let c, let p): return try .quad(apply(t, to: c), apply(t, to: p))
            case .cubic(let a, let b, let p): return try .cubic(apply(t, to: a), apply(t, to: b), apply(t, to: p))
            case .close: return .close
            }
        }
    }
}
