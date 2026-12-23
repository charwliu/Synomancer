/**
 * @file Border.swift
 * @brief 提供 CSS 边框简写展开、边框计算样式解析与圆角半径缩放计算。
 */

import GraphicsCore

extension CSSSyntax {
    /// @brief 边框线型关键字到 `CSSLineStyle` 的映射表。
    static let lineStyles: [String: CSSLineStyle] = [
        "none": .none, "hidden": .hidden, "solid": .solid, "double": .double, "dotted": .dotted,
        "dashed": .dashed, "groove": .groove, "ridge": .ridge, "inset": .inset, "outset": .outset
    ]

    /**
     * @brief 解析边框宽度词法（支持 `thin`/`medium`/`thick` 及非负非百分比长度）。
     *
     * @param token 边框宽度词法字符串。
     * @return 解析得到的 `CSSLength`；若为百分比、负数或非法词法则返回 `nil`。
     */
    static func borderWidth(_ token: String) -> CSSLength? {
        let value = ["thin": "1px", "medium": "3px", "thick": "5px"][token.lowercased()] ?? token
        guard !value.contains("%"), CSSNumeric(value, nonnegative: true, allowsViewportUnits: true) != nil else { return nil }
        return CSSLength(value)
    }

    /**
     * @brief 将各类 `border*` 简写声明（不含 `border-radius`）展开为长写属性映射。
     *
     * 支持 `border`、`border-{top,right,bottom,left}` 与 `border-{width,style,color}`，以及全局关键字和 `var(...)` 透传。
     *
     * @param property 边框简写属性名。
     * @param value 简写属性值字符串。
     * @return 若属性不是受支持的边框简写则返回 `nil`；语法无效时返回空字典；合法时返回长写映射表。
     */
    public static func borderDeclarations(_ property: String, value: String) -> [String: String]? {
        guard property.hasPrefix("border"), property != "border-radius",
              let keys = shorthandKeys[property] else { return nil }
        if value.lowercased().contains("var(") || wide(value) {
            return Dictionary(uniqueKeysWithValues: keys.map { ($0, value) })
        }
        let tokens = words(in: value[...]).map { $0.lowercased() }
        func valid(_ token: String, _ part: String) -> Bool {
            switch part {
            case "width": return borderWidth(token) != nil
            case "style": return lineStyles[token] != nil
            default: return isColor(token)
            }
        }
        let part = String(property.dropFirst(7))
        if borderParts.contains(part) {
            guard (1...4).contains(tokens.count), tokens.allSatisfy({ valid($0, part) }) else { return [:] }
            return Dictionary(uniqueKeysWithValues: zip(keys, four(tokens)))
        }
        var components: [String: String] = [:]
        for token in tokens {
            guard let name = borderParts.first(where: { valid(token, $0) }), components[name] == nil else { return [:] }
            components[name] = token
        }
        var result: [String: String] = [:]
        for key in keys {
            if let name = key.split(separator: "-").last { result[key] = components[String(name)] ?? defaults[key] }
        }
        return result
    }
}

extension CSSComputedStyle {
    /**
     * @brief 从当前计算样式解析四条边框及四个圆角的完整边框结构。
     *
     * @return 解析得到的 `CSSBorder` 值。
     * @throws CSSError 当任意边框宽度、线型、颜色或圆角长度声明不支持或非法时抛出。
     */
    public func border() throws -> CSSBorder {
        func edge(_ side: String) throws -> CSSBorderEdge {
            let prefix = "border-\(side)-"
            guard let width = CSSSyntax.borderWidth(token(prefix + "width")),
                  let style = CSSSyntax.lineStyles[token(prefix + "style").lowercased()]
            else { throw CSSError.unsupported(prefix) }
            return try CSSBorderEdge(width: width, color: requiredColor(prefix + "color"), style: style)
        }
        let corners = try CSSSyntax.corners.map { key -> (CSSLength, CSSLength) in
            let values = CSSSyntax.words(in: token(key)[...])
            guard (1...2).contains(values.count), let x = CSSLength(String(values[0])),
                  let y = CSSLength(String(values[values.count - 1])) else { throw CSSError.unsupported(key) }
            return (x, y)
        }
        return try CSSBorder(top: edge("top"), right: edge("right"), bottom: edge("bottom"),
                             left: edge("left"), corners: corners)
    }
}

extension CSSBorder {
    /**
     * @brief 在给定边框盒尺寸与长度上下文中计算四个角的最终椭圆圆角半径。
     *
     * 当任意相邻两角的半径之和超过对应边长时，按 CSS Backgrounds 规范对所有圆角统一等比缩小以防重叠。
     *
     * @param box 目标边框盒矩形。
     * @param context CSS 长度单位求值上下文。
     * @return 依次为左上、右上、右下、左下的圆角半径尺寸元组。
     * @throws CSSError 当盒宽高为负或长度求值失败时抛出。
     */
    public func radii(in box: Rect2D, context: CSSLengthContext) throws
        -> (topLeft: Size2D, topRight: Size2D, bottomRight: Size2D, bottomLeft: Size2D) {
        let w = box.size.width, h = box.size.height
        guard w >= 0, h >= 0 else { throw CSSError.invalidEnvironment }
        let cx = try context.relative(to: w), cy = try context.relative(to: h)
        let r = try corners.map { x, y in
            try Size2D(width: max(0, x.resolve(in: cx)), height: max(0, y.resolve(in: cy)))
        }
        // Reduce all radii by the same factor when any pair overlaps.
        var factor = 1.0
        for (limit, sum) in [(w, r[0].width + r[1].width), (w, r[2].width + r[3].width),
                             (h, r[0].height + r[3].height), (h, r[1].height + r[2].height)] where sum > limit {
            factor = min(factor, limit / sum)
        }
        let scaled = r.map { Size2D(width: $0.width * factor, height: $0.height * factor) }
        return (scaled[0], scaled[1], scaled[2], scaled[3])
    }
}
