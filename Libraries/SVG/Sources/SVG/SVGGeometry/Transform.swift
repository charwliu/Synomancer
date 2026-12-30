/**
 * @file Transform.swift
 * @brief SVG 数值列表解析、仿射变换列表求值、`viewBox` 与 `preserveAspectRatio` 映射矩阵计算。
 */

import Foundation
import GraphicsCore
@_spi(Parsing) @_spi(Values) import CSS

/**
 * @brief 按 SVG 数值列表语法（空白或可选逗号分隔）解析浮点数数组。
 *
 * @param raw 原始数值列表字符串。
 * @param limit 允许解析的最大数值个数，默认 `6`。
 * @param allowPixels 仅元素平移分量可带紧邻数值的 px 单位。
 * @return 解析得到的双精度浮点数数组。
 * @throws SVGError.invalidGeometry 当包含非法数值或非法分隔符时抛出。
 * @throws SVGError.limitExceeded 当数值个数达到或超过 `limit` 时抛出。
 * @throws CancellationError 当当前并发任务被取消时抛出。
 */
func svgNumbers(_ raw: String, limit: Int = 6, allowPixels: Bool = false) throws -> [Double] {
    var parser = SVGPathParser(bytes: Array(raw.utf8))
    var values = [Double]()
    parser.whitespace()
    while parser.cursor < parser.bytes.count {
        guard values.count < limit else { throw SVGError.limitExceeded }
        if values.count % 1024 == 0 { try Task.checkCancellation() }
        values.append(try parser.number())
        // A CSS pixel is one local user unit. Preserve the original number
        // scanner and require a separator after a dimension token.
        if allowPixels, parser.next == 112 || parser.next == 80 {
            parser.cursor += 1
            guard parser.next == 120 || parser.next == 88 else { throw SVGError.invalidGeometry }
            parser.cursor += 1
            let end = parser.cursor
            parser.whitespace()
            guard end == parser.bytes.count || parser.cursor > end || parser.next == 44 else {
                throw SVGError.invalidGeometry
            }
        }
        parser.whitespace()
    }
    return values
}

/**
 * @brief 解析 SVG `transform` 属性字符串并按从左到右顺序复合为单个二维仿射变换矩阵。
 *
 * @param raw `transform` 属性原始字符串；为 `nil` 或 `"none"` 时返回单位矩阵。
 * @return 复合后的 `Affine2D` 变换矩阵（支持 `matrix`、`translate`、`scale`、`rotate`、`skewX`、`skewY`）。
 * @throws SVGError.invalidGeometry 当函数名、参数个数、括号或分隔逗号语法非法时抛出。
 * @throws SVGError.limitExceeded 当单次变换列表中的函数数量超过 4096 时抛出。
 * @throws CancellationError 当当前并发任务被取消时抛出。
 */
func svgTransform(_ raw: String?, patternGrid: Bool = false, pixelTranslation: Bool = false) throws -> Affine2D {
    guard let raw, raw != "none" else { return .identity }
    var result = Affine2D.identity
    var count = 0
    var rest = raw[...]
    while !rest.isEmpty {
        rest = rest.drop(while: \.isWhitespace)
        if rest.isEmpty { break }
        if rest.first == "," {
            guard count > 0 else { throw SVGError.invalidGeometry }
            rest = rest.dropFirst().drop(while: \.isWhitespace)
            guard !rest.isEmpty, rest.first != "," else { throw SVGError.invalidGeometry }
        }
        try Task.checkCancellation()
        count += 1
        guard count <= 4096 else { throw SVGError.limitExceeded }
        guard let start = rest.firstIndex(of: "("), let end = rest.firstIndex(of: ")"), start < end else {
            throw SVGError.invalidGeometry
        }
        let op = rest[..<start].trimmingCharacters(in: .whitespacesAndNewlines)
        let v = try svgNumbers(String(rest[rest.index(after: start)..<end]),
                               allowPixels: pixelTranslation && op == "translate")
        rest = rest[rest.index(after: end)...]
        let m: Affine2D
        switch (op, v.count) {
        case ("matrix", 6): m = .init(a: v[0], b: v[1], c: v[2], d: v[3], tx: v[4], ty: v[5])
        case ("translate", 1...2): m = .init(translationX: v[0], y: v.count == 1 ? 0 : v[1])
        case ("scale", 1...2): m = .init(scaleX: v[0], y: v.count == 1 ? v[0] : v[1])
        case ("rotate", 1), ("rotate", 3):
            let x = v.count == 3 ? v[1] : 0, y = v.count == 3 ? v[2] : 0
            // Preserve exact grid axes for quarter turns, including rotations
            // around a pivot. Never snap a nearby arbitrary angle.
            let c, s: Double
            switch patternGrid ? v[0].truncatingRemainder(dividingBy: 360) : nil {
            case 0: (c, s) = (1, 0)
            case 90, -270: (c, s) = (0, 1)
            case 180, -180: (c, s) = (-1, 0)
            case 270, -90: (c, s) = (0, -1)
            default:
                let angle = v[0] * (.pi / 180)
                (c, s) = (cos(angle), sin(angle))
            }
            m = .init(a: c, b: s, c: -s, d: c, tx: x - c * x + s * y, ty: y - s * x - c * y)
        case ("skewX", 1): m = .init(a: 1, b: 0, c: tan(v[0] * .pi / 180), d: 1, tx: 0, ty: 0)
        case ("skewY", 1): m = .init(a: 1, b: tan(v[0] * .pi / 180), c: 0, d: 1, tx: 0, ty: 0)
        default: throw SVGError.invalidGeometry
        }
        result = try Geometry64.compose(result, m)
    }
    return result
}

func svgElementTransform(_ raw: String?, patternGrid: Bool = false) throws -> Affine2D {
    do { return try svgTransform(raw, patternGrid: patternGrid, pixelTranslation: true) }
    catch SVGError.invalidGeometry { return .identity }
}

func svgPaintServerTransform(_ raw: String?, patternGrid: Bool = false) throws -> Affine2D? {
    let transform: Affine2D
    do { transform = try svgTransform(raw, patternGrid: patternGrid) }
    catch SVGError.invalidGeometry { return .identity }
    do { _ = try Geometry64.inverse(transform) }
    catch GraphicsValueError.singular { return nil }
    return transform
}

func svgApplyTransformOrigin(_ transform: Affine2D, _ raw: String?, reference: Rect2D,
                             viewport: Size2D, verticalInlineAxis: Bool = false,
                             fontContext: ((Set<String>, Double) throws -> CSSLengthContext)? = nil) throws -> Affine2D {
    guard let raw, transform.a != 1 || transform.b != 0 || transform.c != 0 || transform.d != 1 else {
        return transform
    }
    let values = CSSSyntax.words(in: raw[...]).map { $0.lowercased() }
    guard (1...3).contains(values.count) else { return transform }
    var x = values[0], y = values.count > 1 ? values[1] : "center"
    if x == "top" || x == "bottom" || y == "left" || y == "right" { swap(&x, &y) }
    func offset(_ token: String, from start: String, to end: String, relativeTo size: Double) throws -> Double {
        switch token {
        case start: return 0
        case "center": return size / 2
        case end: return size
        case "auto": throw SVGError.invalidGeometry
        default:
            return try svgLength(token, basis: size, viewport: viewport,
                                 verticalInlineAxis: verticalInlineAxis, fontContext: fontContext)
        }
    }
    let origin: Point2D
    do {
        if values.count == 3 {
            guard values[2] != "auto", !values[2].contains("%") else { return transform }
            _ = try svgLength(values[2], basis: 0, viewport: viewport,
                              verticalInlineAxis: verticalInlineAxis, fontContext: fontContext)
        }
        origin = try reference.origin + Point2D(offset(x, from: "left", to: "right", relativeTo: reference.size.width),
                                                 offset(y, from: "top", to: "bottom", relativeTo: reference.size.height))
    } catch SVGError.invalidGeometry { return transform }
    catch CSSError.unsupported { return transform }
    catch CSSError.invalidEnvironment { return transform }

    let toOrigin = Affine2D(translationX: -origin.x, y: -origin.y)
    let fromOrigin = Affine2D(translationX: origin.x, y: origin.y)
    return try Geometry64.compose(fromOrigin, Geometry64.compose(transform, toOrigin))
}

/**
 * @brief 为 `Affine2D` 提供单位矩阵、平移/缩放构造以及二维点映射便捷扩展。
 */
extension Affine2D {
    /// @brief 二维恒等仿射变换矩阵。
    static let identity = Affine2D(translationX: 0, y: 0)

    /**
     * @brief 构造纯平移仿射变换矩阵。
     *
     * @param x X 轴平移量。
     * @param y Y 轴平移量。
     */
    init(translationX x: Double, y: Double) { self.init(a: 1, b: 0, c: 0, d: 1, tx: x, ty: y) }

    /**
     * @brief 构造纯缩放仿射变换矩阵。
     *
     * @param x X 轴缩放比例。
     * @param y Y 轴缩放比例。
     */
    init(scaleX x: Double, y: Double) { self.init(a: x, b: 0, c: 0, d: y, tx: 0, ty: 0) }

    /**
     * @brief 将当前仿射变换应用于指定二维点。
     *
     * @param p 输入二维点坐标。
     * @return 经矩阵变换后的目标二维点坐标。
     */
    func map(_ p: Point2D) -> Point2D { Point2D(a * p.x + c * p.y + tx, b * p.x + d * p.y + ty) }
}

extension Size2D {
    /// A zero extent disables this viewport without invalidating the document.
    var isEmptyViewBox: Bool { width == 0 || height == 0 }
}

/**
 * @brief 解析 SVG `viewBox` 属性（`min-x min-y width height`）为矩形区域。
 *
 * @param raw `viewBox` 原始属性字符串；为 `nil` 时返回 `nil`。
 * @return 宽高非负的 `Rect2D`，零尺寸停绘；输入为 `nil` 时返回 `nil`。
 * @throws SVGError.invalidGeometry 当参数数量不等于 4、数值非法或宽/高为负时抛出。
 */
func svgViewBox(_ raw: String?) throws -> Rect2D? {
    try raw.map { raw -> Rect2D in
        let v = try svgNumbers(raw)
        guard v.count == 4 else { throw SVGError.invalidGeometry }
        let rect = Rect2D(origin: Point2D(v[0], v[1]), size: Size2D(width: v[2], height: v[3]))
        guard v[2] >= 0, v[3] >= 0 else { throw SVGError.invalidGeometry }
        return rect
    }
}

/**
 * @brief 根据 `viewBox`、目标视口尺寸与 `preserveAspectRatio` 属性计算视口映射仿射矩阵。
 *
 * @param box 源 `viewBox` 坐标矩形。
 * @param size 目标视口尺寸。
 * @param raw `preserveAspectRatio` 原始属性字符串（如 `"xMidYMid meet"`、`"none"`）；为 `nil` 时默认 `"xMidYMid meet"`。
 * @return 将 `box` 映射至目标视口的 `Affine2D` 仿射变换矩阵。
 * @throws SVGError.invalidGeometry 当对齐关键字或 `meet`/`slice` 模式语法非法时抛出。
 */
func svgMapping(_ box: Rect2D, _ size: Size2D, _ raw: String?) throws -> Affine2D {
    guard !box.size.isEmptyViewBox else { throw SVGError.invalidGeometry }
    let parts = (raw ?? "xMidYMid meet").split(whereSeparator: { $0.isWhitespace })
    guard let align = parts.first, parts.count <= 2,
          parts.count == 1 || parts[1] == "slice" || parts[1] == "meet" else { throw SVGError.invalidGeometry }
    var x = size.width / box.size.width, y = size.height / box.size.height
    var tx = 0.0, ty = 0.0
    if align != "none" {
        let fractions = ["Min": 0.0, "Mid": 0.5, "Max": 1.0]
        guard align.count == 8, align.first == "x", align.dropFirst(4).first == "Y",
              let fx = fractions[String(align.dropFirst().prefix(3))],
              let fy = fractions[String(align.suffix(3))] else { throw SVGError.invalidGeometry }
        x = parts.last == "slice" ? max(x, y) : min(x, y)
        y = x
        tx = (size.width - x * box.size.width) * fx
        ty = (size.height - y * box.size.height) * fy
    }
    return Affine2D(a: x, b: 0, c: 0, d: y, tx: tx - x * box.origin.x, ty: ty - y * box.origin.y)
}

func svgReferenceLength(_ raw: String?, near: String, far: String,
                        basis: Double, viewport: Size2D) throws -> Double {
    let value = raw?.trimmingCharacters(in: .whitespacesAndNewlines)
    switch value {
    case near: return 0
    case "center": return basis / 2
    case far: return basis
    default: return try svgLength(value, basis: basis, viewport: viewport)
    }
}

// Reference coordinates are given in the symbol's content space. An omitted
// axis is anchored at the corresponding viewport edge, even for a nonzero viewBox.
func svgSymbolReference(_ attributes: [String: String], mapping: Affine2D, user: Size2D) throws -> Point2D {
    func coordinate(_ raw: String?, near: String, far: String, basis: Double,
                    scale: Double, translation: Double) throws -> Double {
        guard let raw else { return 0 }
        let value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if value.isEmpty || value == "auto" { return 0 }
        let position: Double
        do { position = try svgReferenceLength(value, near: near, far: far, basis: basis, viewport: user) }
        catch SVGError.invalidGeometry { return 0 }
        catch CSSError.invalidEnvironment { return 0 }
        return position * scale + translation
    }
    return try Point2D(coordinate(attributes["refX"], near: "left", far: "right", basis: user.width,
                                  scale: mapping.a, translation: mapping.tx),
                       coordinate(attributes["refY"], near: "top", far: "bottom", basis: user.height,
                                  scale: mapping.d, translation: mapping.ty))
}

extension Element {
    // An empty transform list leaves the template in control. An explicit
    // identity such as scale(1) still overrides the referenced transform.
    func paintServerAttribute(_ key: String) -> String? {
        guard let value = attributes[key] else { return nil }
        if (key == "gradientTransform" || key == "patternTransform") && value.allSatisfy(\.isWhitespace) {
            return nil
        }
        return value
    }
}
