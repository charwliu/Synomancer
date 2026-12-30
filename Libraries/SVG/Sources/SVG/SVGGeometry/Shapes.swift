/**
 * @file Shapes.swift
 * @brief SVG 长度求值、基础图形（矩形、圆、椭圆、线段）路径生成以及视口无关静态路径预解析。
 */

import Foundation
import GraphicsCore
@_spi(Parsing) @_spi(Values) import CSS

/**
 * @brief 为 `Size2D` 提供 SVG 归一化对角线基准与正有限尺寸校验扩展。
 */
extension Size2D {
    /// @brief 按 SVG 规范计算的归一化对角线长度（`hypot(width, height) / sqrt(2)`），用于半径等非轴向百分比基准。
    var diagonal: Double { hypot(width, height) / sqrt(2) }

    /**
     * @brief 校验当前尺寸的宽高均为严格大于 0 的有限浮点数。
     *
     * @return 校验通过时返回自身。
     * @throws SVGError.invalidGeometry 当宽度或高度为非正数、NaN 或无穷大时抛出。
     */
    func checked() throws -> Self {
        guard width.isFinite, height.isFinite, width > 0, height > 0 else { throw SVGError.invalidGeometry }
        return self
    }
}

/**
 * @brief 解析 SVG 长度或 CSS 数值表达式并按给定百分比基准与视口求值。
 *
 * @param token 原始长度属性值或样式标记；为 `nil` 或 `"auto"` 时返回 `fallback`。
 * @param basis 百分比长度所参照的基准数值。
 * @param viewport 用于解析视口单位（`vw`/`vh` 等）的当前视口尺寸。
 * @param fallback 当输入缺失或为 `"auto"` 时返回的默认数值，默认 `0`。
 * @param verticalInlineAxis 元素内联轴是否垂直。
 * @return 解析后的双精度用户坐标长度。
 * @throws SVGError.invalidGeometry 当长度语法非法或求值失败时抛出。
 */
func svgLength(_ token: String?, basis: Double, viewport: Size2D, fallback: Double = 0, verticalInlineAxis: Bool = false,
               fontContext: ((Set<String>, Double) throws -> CSSLengthContext)? = nil) throws -> Double {
    guard let token, token != "auto" else { return fallback }
    let value = token.trimmingCharacters(in: .whitespacesAndNewlines)
    if let n = Double(value), n.isFinite { return n }
    guard let expression = CSSNumeric(value, allowsViewportUnits: true, allowsFontMetrics: fontContext != nil) else {
        throw SVGError.invalidGeometry
    }
    if let fontContext, !expression.fontUnits.isEmpty {
        return try expression.resolve(in: fontContext(expression.fontUnits, basis))
    }
    return try expression.resolve(in: CSSLengthContext(basis: basis, em: 16, rem: 16, ex: 0, ch: 0, viewport: viewport,
                                                       verticalInlineAxis: verticalInlineAxis))
}

/**
 * @brief 将 SVG 基础图形元素（`rect`、`circle`、`ellipse`、`line` 及预解析路径）转换为标准矢量路径。
 */
struct Shapes {
    /// @brief 当前用户坐标系的参考视口尺寸。
    let user: Size2D
    /// @brief CSS 视口单位使用文档的初始视口。
    let viewport: Size2D
    /// @brief 元素对应的 CSS 计算样式（用于读取几何表现属性）。
    let style: CSSComputedStyle
    /// @brief 待转换的 SVG 元素节点。
    let node: Element

    /**
     * @brief 按水平轴基准（`user.width`）解析指定几何属性的长度值。
     *
     * @param key 属性或样式名称（如 `"x"`、`"width"`、`"cx"`）。
     * @param fallback 属性缺失或为 `"auto"` 时的回退值，默认 `0`。
     * @param fontContext 字体相对单位的求值环境。
     * @return 求值后的用户坐标数值。
     * @throws SVGError.invalidGeometry 当属性值无法解析为合法长度时抛出。
     */
    func x(_ key: String, fallback: Double = 0,
           fontContext: ((Set<String>, Double) throws -> CSSLengthContext)? = nil) throws -> Double {
        try svgLength(style[key]?.tokens ?? node.attributes[key], basis: user.width, viewport: viewport, fallback: fallback,
                      verticalInlineAxis: style.verticalViewportInlineAxis, fontContext: fontContext)
    }

    /**
     * @brief 按垂直轴基准（`user.height`）解析指定几何属性的长度值。
     *
     * @param key 属性或样式名称（如 `"y"`、`"height"`、`"cy"`）。
     * @param fallback 属性缺失或为 `"auto"` 时的回退值，默认 `0`。
     * @param fontContext 字体相对单位的求值环境。
     * @return 求值后的用户坐标数值。
     * @throws SVGError.invalidGeometry 当属性值无法解析为合法长度时抛出。
     */
    func y(_ key: String, fallback: Double = 0,
           fontContext: ((Set<String>, Double) throws -> CSSLengthContext)? = nil) throws -> Double {
        try svgLength(style[key]?.tokens ?? node.attributes[key], basis: user.height, viewport: viewport, fallback: fallback,
                      verticalInlineAxis: style.verticalViewportInlineAxis, fontContext: fontContext)
    }

    struct Outline {
        let path: [PathElement2D]
        var roundedBox: (bounds: Rect2D, radii: Size2D)? = nil
    }

    /**
     * @brief 生成矢量路径，保留圆、椭圆和圆角矩形的解析包围盒与半径。
     * @param fontContext 图形属性使用字体相对单位时的求值环境。
     *
     * @return 预解析或按元素类型生成的路径，以及圆角矩形所用的半径。
     * @throws SVGError.invalidGeometry 当路径边界溢出或线段坐标无效时抛出。
     * @throws SVGError.unsupported 当元素标签不是受支持的图形类型时抛出。
     */
    func outline(fontContext: (Set<String>, Double) throws -> CSSLengthContext) throws -> Outline {
        if let path = node.geometry { return .init(path: path) }
        func length(_ key: String, _ basis: Double) throws -> Double? {
            guard let token = style[key]?.tokens ?? node.attributes[key] else { return nil }
            let value = token.trimmingCharacters(in: .whitespacesAndNewlines)
            if let number = Double(value), number.isFinite { return number }
            guard let expression = CSSNumeric(value, allowsViewportUnits: true) else { return nil }
            let context = try expression.fontUnits.isEmpty
                ? CSSLengthContext(basis: basis, em: 16, rem: 16, ex: 8, ch: 8, viewport: viewport,
                                   verticalInlineAxis: style.verticalViewportInlineAxis)
                : fontContext(expression.fontUnits, basis)
            do { return try expression.resolve(in: context) }
            catch CSSError.invalidEnvironment { return nil }
        }
        func radii() throws -> (Double, Double) {
            let rx = try length("rx", user.width).flatMap { $0 >= 0 ? $0 : nil }
            let ry = try length("ry", user.height).flatMap { $0 >= 0 ? $0 : nil }
            return (rx ?? ry ?? 0, ry ?? rx ?? 0)
        }
        switch node.name {
        case "rect":
            guard let w = try length("width", user.width), w > 0,
                  let h = try length("height", user.height), h > 0 else { return .init(path: []) }
            let (rx, ry) = try radii()
            let x = try length("x", user.width) ?? 0, y = try length("y", user.height) ?? 0
            let corners = Size2D(width: min(rx, w / 2), height: min(ry, h / 2))
            let path = try Self.rounded(x, y, w, h, rx, ry)
            let bounds = Rect2D(origin: .init(x, y), size: .init(width: w, height: h))
            return .init(path: path, roundedBox: corners.width > 0 && corners.height > 0 ? (bounds, corners) : nil)
        case "circle", "ellipse":
            let rx, ry: Double
            if node.name == "circle" {
                guard let r = try length("r", user.diagonal), r > 0 else { return .init(path: []) }
                (rx, ry) = (r, r)
            } else {
                (rx, ry) = try radii()
                guard rx > 0, ry > 0 else { return .init(path: []) }
            }
            let x = try (length("cx", user.width) ?? 0) - rx
            let y = try (length("cy", user.height) ?? 0) - ry
            let outline = try Self.rounded(x, y, rx * 2, ry * 2, rx, ry)
            // A fully rounded box has exactly four quarter curves. SVG starts
            // equivalent circle and ellipse paths at the rightmost vertex.
            guard outline.count == 6, case .cubic(_, _, let right) = outline[1] else {
                throw SVGError.invalidGeometry
            }
            let bounds = Rect2D(origin: .init(x, y), size: .init(width: rx * 2, height: ry * 2))
            return .init(path: [.move(right), outline[2], outline[3], outline[4], outline[1], .close],
                         roundedBox: (bounds, Size2D(width: rx, height: ry)))
        case "line":
            return try .init(path: [.move(Point2D(length("x1", user.width) ?? 0, length("y1", user.height) ?? 0)),
                                    .line(Point2D(length("x2", user.width) ?? 0, length("y2", user.height) ?? 0))])
        default: throw SVGError.unsupported(node.name)
        }
    }

    /**
     * @brief 构造圆角矩形（或退化为直角矩形、椭圆）的闭合贝塞尔路径。
     *
     * @param x 左上角横坐标。
     * @param y 左上角纵坐标。
     * @param w 矩形宽度（须非负，为 0 时返回空路径）。
     * @param h 矩形高度（须非负，为 0 时返回空路径）。
     * @param rx 水平圆角半径（须非负，将被钳制不超过 `w / 2`）。
     * @param ry 垂直圆角半径（须非负，将被钳制不超过 `h / 2`）。
     * @return 闭合的 `PathElement2D` 数组；宽或高为 0 时返回空数组。
     * @throws SVGError.invalidGeometry 当宽高或半径为负，或边界坐标非有限值时抛出。
     */
    static func rounded(_ x: Double, _ y: Double, _ w: Double, _ h: Double,
                         _ rx: Double, _ ry: Double) throws -> [PathElement2D] {
        let right = x + w, bottom = y + h
        guard min(w, h, rx, ry) >= 0, right.isFinite, bottom.isFinite else { throw SVGError.invalidGeometry }
        if w == 0 || h == 0 { return [] }
        if rx == 0 || ry == 0 {
            return [.move(.init(x, y)), .line(.init(right, y)), .line(.init(right, bottom)), .line(.init(x, bottom)), .close]
        }
        let a = min(rx, w / 2), b = min(ry, h / 2)
        let k = 1 - 4 * tan(Double.pi / 8) / 3
        let u = a * k, v = b * k
        var path: [PathElement2D] = [.move(.init(x + a, y))]
        if a < w / 2 { path.append(.line(.init(right - a, y))) }
        path.append(.cubic(.init(right - u, y), .init(right, y + v), .init(right, y + b)))
        if b < h / 2 { path.append(.line(.init(right, bottom - b))) }
        path.append(.cubic(.init(right, bottom - v), .init(right - u, bottom), .init(right - a, bottom)))
        if a < w / 2 { path.append(.line(.init(x + a, bottom))) }
        path.append(.cubic(.init(x + u, bottom), .init(x, bottom - v), .init(x, bottom - b)))
        if b < h / 2 { path.append(.line(.init(x, y + b))) }
        path.append(.cubic(.init(x, y + v), .init(x + u, y), .init(x + a, y)))
        path.append(.close)
        return path
    }
}

/**
 * @brief 为 `Element` 提供视口无关静态路径元素的预解析扩展。
 * @note 这些坐标独立于视口尺寸，因此在 XML 解析阶段仅对每个节点解析一次（包含被多个 `<use>` 实例复用的定义节点）。
 */
extension Element {
    // Resolve on a copy so use instances can substitute different custom
    // properties. Keep the XML path and its recovery metadata immutable.
    mutating func applyCSSPath(_ tokens: String, limit: Int) throws {
        let value = tokens.trimmingCharacters(in: .whitespacesAndNewlines)
        if value.lowercased() == "none" {
            geometry = []
            arcInteriors = []
            return
        }
        guard value.prefix(5).lowercased() == "path(", value.last == ")" else { return }
        let argument = value.dropFirst(5).dropLast().trimmingCharacters(in: .whitespacesAndNewlines)
        guard let (data, rest) = CSSSyntax.quotedCSSString(argument[...]), rest.isEmpty else { return }
        var parser = SVGPathParser(bytes: Array(data.utf8))
        do {
            geometry = try parser.parse(limit: limit)
            arcInteriors = parser.arcInteriors
        } catch SVGError.invalidGeometry {
            // A malformed CSS path cannot partially replace the attribute.
            return
        }
    }

    /**
     * @brief 解析 `path`、`textPath`、`polygon` 与 `polyline` 元素的静态路径几何，并在解析 `path` 时同步记录 `arcInteriors`。
     *
     * @param limit 允许生成的最大路径段数预算。
     * @return 解析得到的 `PathElement2D` 数组；非静态路径元素返回 `nil`。
     * @throws SVGError.invalidGeometry 无可用引用的 textPath 内联路径非法时抛出。
     * @throws SVGError.limitExceeded 当路径段数或数值数量超出预算上限时抛出。
     */
    mutating func fixedPath(limit: Int, recovery: inout SVGRecovery) throws -> [PathElement2D]? {
        switch name {
        case "textPath":
            guard let data = attributes["path"] else { return nil }
            var parser = SVGPathParser(bytes: Array(data.utf8))
            var inline: [PathElement2D] = []
            do {
                try parser.appendPath(to: &inline, limit: limit)
            } catch SVGError.invalidGeometry {
                // A drawable prefix still outranks href. A move alone does
                // not provide a guide when the first segment is malformed.
                guard inline.contains(where: {
                    switch $0 {
                    case .move, .close: return false
                    default: return true
                    }
                }) else {
                    if href != nil { return nil }
                    throw SVGError.invalidGeometry
                }
                recovery.truncatedPaths += 1
            }
            return inline.isEmpty ? nil : inline
        case "path":
            var parser = SVGPathParser(bytes: Array((attributes["d"] ?? "").utf8))
            var result: [PathElement2D] = []
            do {
                try parser.appendPath(to: &result, limit: limit)
            } catch SVGError.invalidGeometry {
                recovery.truncatedPaths += 1
            }
            arcInteriors = parser.arcInteriors
            return result
        case "polygon", "polyline":
            var parser = SVGPathParser(bytes: Array((attributes["points"] ?? "").utf8))
            var result: [PathElement2D] = []
            parser.whitespace()
            while parser.cursor < parser.bytes.count {
                guard result.count < limit else { throw SVGError.limitExceeded }
                if result.count % 512 == 0 { try Task.checkCancellation() }
                do {
                    let p = try parser.point(.zero)
                    result.append(result.isEmpty ? .move(p) : .line(p))
                } catch SVGError.invalidGeometry {
                    recovery.truncatedPaths += 1
                    break
                }
                parser.whitespace()
            }
            if !result.isEmpty && name == "polygon" { result.append(.close) }
            return result
        default: return nil
        }
    }
}
