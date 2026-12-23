/**
 * @file GraphicsCG.swift
 * @brief 提供 GraphicsCore 与 CoreGraphics 基础几何、路径和颜色类型之间的安全双向转换。
 */

import CoreGraphics
import GraphicsCore

/**
 * @brief CoreGraphics 与 GraphicsCore 之间的值类型转换命名空间。
 *
 * @note 所有转换均会对有限值、范围有效性与色彩空间进行显式校验，防止静默裁剪或非法几何数据进入渲染管线。
 */
public enum GraphicsCG {
    /**
     * @brief 校验给定的所有浮点值是否均为有限数。
     *
     * @param values 待校验的 `CGFloat` 可变参数列表。
     * @throws 当任意参数为 NaN 或无穷大时抛出 `GraphicsValueError.nonFinite`。
     */
    private static func finite(_ values: CGFloat...) throws {
        guard values.allSatisfy(\.isFinite) else { throw GraphicsValueError.nonFinite }
    }

    /**
     * @brief 将 `CGPoint` 转换为 `Point2D`。
     *
     * @param value 待转换的 CoreGraphics 二维点。
     * @return 转换后的 `Point2D`。
     * @throws 当坐标包含非有限数时抛出 `GraphicsValueError.nonFinite`。
     */
    public static func point(_ value: CGPoint) throws -> Point2D {
        try finite(value.x, value.y)
        return Point2D(x: value.x, y: value.y)
    }

    /**
     * @brief 将 `Point2D` 转换为 `CGPoint`。
     *
     * @param value 待转换的 GraphicsCore 二维点。
     * @return 转换后的 `CGPoint`。
     * @throws 当坐标包含非有限数时抛出 `GraphicsValueError.nonFinite`。
     */
    public static func point(_ value: Point2D) throws -> CGPoint {
        try finite(value.x, value.y)
        return CGPoint(x: value.x, y: value.y)
    }

    /**
     * @brief 将 `CGSize` 转换为 `Size2D`。
     *
     * @param value 待转换的 CoreGraphics 尺寸。
     * @return 转换后的非负 `Size2D`。
     * @throws 当宽高包含非有限数时抛出 `GraphicsValueError.nonFinite`；当宽或高小于 0 时抛出 `GraphicsValueError.outOfRange`。
     */
    public static func size(_ value: CGSize) throws -> Size2D {
        try finite(value.width, value.height)
        guard value.width >= 0, value.height >= 0 else { throw GraphicsValueError.outOfRange }
        return Size2D(width: value.width, height: value.height)
    }

    /**
     * @brief 将 `Size2D` 转换为 `CGSize`。
     *
     * @param value 待转换的 GraphicsCore 尺寸。
     * @return 转换后的非负 `CGSize`。
     * @throws 当宽高包含非有限数时抛出 `GraphicsValueError.nonFinite`；当宽或高小于 0 时抛出 `GraphicsValueError.outOfRange`。
     */
    public static func size(_ value: Size2D) throws -> CGSize {
        let result = CGSize(width: value.width, height: value.height)
        _ = try size(result)
        return result
    }

    /**
     * @brief 将 `CGRect` 转换为 `Rect2D`。
     *
     * @param value 待转换的 CoreGraphics 矩形。
     * @return 转换后的 `Rect2D`。
     * @throws 当矩形满足 `isNull` 或 `isInfinite`，或宽高为负时抛出 `GraphicsValueError.outOfRange`；当包含非有限数时抛出 `GraphicsValueError.nonFinite`。
     */
    public static func rect(_ value: CGRect) throws -> Rect2D {
        guard !value.isNull, !value.isInfinite else { throw GraphicsValueError.outOfRange }
        return try Rect2D(origin: point(value.origin), size: size(value.size))
    }

    /**
     * @brief 将 `Rect2D` 转换为 `CGRect`。
     *
     * @param value 待转换的 GraphicsCore 矩形。
     * @return 转换后的 `CGRect`。
     * @throws 当原点或尺寸包含非有限数、尺寸为负或结果矩形为 `isNull`/`isInfinite` 时抛出 `GraphicsValueError`。
     */
    public static func rect(_ value: Rect2D) throws -> CGRect {
        let result = try CGRect(origin: point(value.origin), size: size(value.size))
        guard !result.isNull, !result.isInfinite else { throw GraphicsValueError.outOfRange }
        return result
    }

    /**
     * @brief 将 `CGAffineTransform` 转换为 `Affine2D`。
     *
     * @param value 待转换的 CoreGraphics 二维仿射变换矩阵。
     * @return 转换后的 `Affine2D`。
     * @throws 当矩阵任意元素非有限时抛出 `GraphicsValueError.nonFinite`。
     */
    public static func transform(_ value: CGAffineTransform) throws -> Affine2D {
        try finite(value.a, value.b, value.c, value.d, value.tx, value.ty)
        return Affine2D(a: value.a, b: value.b, c: value.c, d: value.d, tx: value.tx, ty: value.ty)
    }

    /**
     * @brief 将 `Affine2D` 转换为 `CGAffineTransform`。
     *
     * @param value 待转换的 GraphicsCore 二维仿射变换矩阵。
     * @return 转换后的 `CGAffineTransform`。
     * @throws 当矩阵任意元素非有限时抛出 `GraphicsValueError.nonFinite`。
     */
    public static func transform(_ value: Affine2D) throws -> CGAffineTransform {
        try finite(value.a, value.b, value.c, value.d, value.tx, value.ty)
        return CGAffineTransform(a: value.a, b: value.b, c: value.c, d: value.d, tx: value.tx, ty: value.ty)
    }

    /**
     * @brief 将 `CGPath` 提取为 `PathElement2D` 序列。
     *
     * @param value 待遍历的 CoreGraphics 路径。
     * @return 按绘制顺序排列的 `PathElement2D` 数组。
     * @throws 当路径包含未知元素类型时抛出 `ResourceError.unsupported`；当控制点或端点坐标非有限时抛出 `GraphicsValueError.nonFinite`。
     */
    public static func path(_ value: CGPath) throws -> [PathElement2D] {
        var result = [PathElement2D]()
        var failure: Error?
        value.applyWithBlock { pointer in
            guard failure == nil else { return }
            let element = pointer.pointee
            let p = element.points
            do {
                switch element.type {
                case .moveToPoint: result.append(try .move(point(p[0])))
                case .addLineToPoint: result.append(try .line(point(p[0])))
                case .addQuadCurveToPoint: result.append(try .quad(point(p[0]), point(p[1])))
                case .addCurveToPoint: result.append(try .cubic(point(p[0]), point(p[1]), point(p[2])))
                case .closeSubpath: result.append(.close)
                @unknown default: throw ResourceError.unsupported
                }
            } catch { failure = error }
        }
        if let failure { throw failure }
        return result
    }

    /**
     * @brief 将 `PathElement2D` 序列构建为不可变的 `CGPath`。
     *
     * @param value 待构建的路径元素序列。
     * @return 构建完成的不可变 `CGPath`。
     * @throws 当出现连续 `.move` 或连续 `.close` 时抛出 `ResourceError.unsupported`；当在首个 `.move` 之前出现线段、曲线或 `.close` 时抛出 `GraphicsValueError.outOfRange`；当坐标非有限时抛出 `GraphicsValueError.nonFinite`；当无法复制路径时抛出 `ResourceError.invalid`。
     */
    public static func path(_ value: [PathElement2D]) throws -> CGPath {
        let result = CGMutablePath()
        var previous: PathElement2D?
        for element in value {
            switch element {
            case let .move(p):
                // CGMutablePath replaces a pending move, losing the first subpath.
                if case .move? = previous { throw ResourceError.unsupported }
                result.move(to: try point(p))
            case .close:
                guard previous != nil else { throw GraphicsValueError.outOfRange }
                if case .close? = previous { throw ResourceError.unsupported }
                result.closeSubpath()
            case let .line(p):
                guard previous != nil else { throw GraphicsValueError.outOfRange }
                result.addLine(to: try point(p))
            case let .quad(c, p):
                guard previous != nil else { throw GraphicsValueError.outOfRange }
                result.addQuadCurve(to: try point(p), control: try point(c))
            case let .cubic(a, b, p):
                guard previous != nil else { throw GraphicsValueError.outOfRange }
                result.addCurve(to: try point(p), control1: try point(a), control2: try point(b))
            }
            previous = element
        }
        guard let copy = result.copy() else { throw ResourceError.invalid }
        return copy
    }

    /**
     * @brief 将 `CGColor` 转换为 `SRGBA`。
     *
     * @param value 待转换的 CoreGraphics 颜色对象。
     * @return 转换后的 `SRGBA` 颜色值。
     * @throws 当颜色缺少色彩空间、属于图案（pattern）色彩空间、分量非有限或无法转换到扩展 sRGB（4 分量）时抛出 `ResourceError.unsupported`；当分量超出 `SRGBA` 范围时抛出对应值错误。
     * @note 转换目标采用 `extendedSRGB` 以避免广色域原色被静默裁剪。
     */
    public static func color(_ value: CGColor) throws -> SRGBA {
        guard let source = value.colorSpace, source.model != .pattern,
              value.components?.allSatisfy(\.isFinite) == true,
              let space = CGColorSpace(name: CGColorSpace.extendedSRGB) else { throw ResourceError.unsupported }
        // A bounded destination would silently clamp wide-gamut primaries.
        let converted: CGColor?
        if source == space || source == CGColorSpace(name: CGColorSpace.sRGB) {
            converted = value
        } else {
            converted = value.converted(to: space, intent: .relativeColorimetric, options: nil)
        }
        guard let c = converted?.components, c.count == 4 else { throw ResourceError.unsupported }
        return try SRGBA(c[0], c[1], c[2], c[3])
    }

    /**
     * @brief 将 `SRGBA` 转换为标准 sRGB 色彩空间的 `CGColor`。
     *
     * @param value 待转换的 `SRGBA` 颜色值。
     * @return 构建完成的 `CGColor` 对象。
     * @throws 当系统无法创建 sRGB 色彩空间或构造 `CGColor` 失败时抛出 `ResourceError.unsupported`。
     */
    public static func color(_ value: SRGBA) throws -> CGColor {
        let c = value.components
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let result = CGColor(colorSpace: space, components: [c.x, c.y, c.z, c.w])
        else { throw ResourceError.unsupported }
        return result
    }
}
