/**
 * @file Decoration.swift
 * @brief 提供 CSS `text-decoration` 简写展开与文本装饰图层解析。
 */

import GraphicsCore

extension CSSSyntax {
    /// @brief `text-decoration` 简写对应的长写属性及其初始值映射表。
    static let decorationInitial = ["text-decoration-line": "none", "text-decoration-style": "solid",
                                    "text-decoration-color": "currentColor", "text-decoration-thickness": "auto"]
    /// @brief 文本装饰线样式关键字到 `CSSDecorationStyle` 的映射表。
    static let decorationStyles: [String: CSSDecorationStyle] = [
        "solid": .solid, "double": .double, "dashed": .dashed, "dotted": .dotted, "wavy": .wavy
    ]
    /// @brief 文本装饰线位置关键字到 `CSSDecorationLine` 的映射表。
    static let lines: [String: CSSDecorationLine] = [
        "underline": .underline, "overline": .overline, "line-through": .lineThrough
    ]

    /**
     * @brief 将 `text-decoration` 简写声明展开为对应的长写属性映射。
     *
     * 未显式指定的分量回填为 `decorationInitial` 中的初始值；出现重复冲突或非法词法时返回空字典。
     *
     * @param value `text-decoration` 简写属性值字符串。
     * @return 展开后的长写属性键值字典；语法无效时返回空字典。
     */
    public static func decorationDeclarations(_ value: String) -> [String: String] {
        var result: [String: String] = [:], names: [String] = []
        for token in words(in: value[...]).map({ $0.lowercased() }) {
            let key: String
            if lines[token] != nil || token == "none" {
                guard !names.contains(token), names.isEmpty || (token != "none" && !names.contains("none")) else { return [:] }
                names.append(token)
                continue
            } else if decorationStyles[token] != nil { key = "text-decoration-style" }
            else if isColor(token) { key = "text-decoration-color" }
            else if ["auto", "from-font"].contains(token) || CSSLength(token) != nil { key = "text-decoration-thickness" }
            else { return [:] }
            guard result[key] == nil else { return [:] }
            result[key] = token
        }
        if !names.isEmpty { result["text-decoration-line"] = names.joined(separator: " ") }
        return result.merging(decorationInitial) { a, _ in a }
    }
}

extension CSSComputedStyle {
    @_spi(Values) public var decorationLayerSources: (inheritedCount: Int, ownUsesCurrentColor: Bool?) {
        (ancestorDecorations.count, decorationTokens.map { CSSColorParser.isCurrent($0["text-decoration-color"]) })
    }

    /// @brief 当前元素自身声明的非 `none` 文本装饰词法快照（含 `text-underline-offset`）；未启用时为 `nil`。
    var decorationTokens: [String: String]? {
        guard token("text-decoration-line").lowercased() != "none" else { return nil }
        var layer = CSSSyntax.decorationInitial
        for key in layer.keys { layer[key] = token(key) }
        layer["text-underline-offset"] = token("text-underline-offset")
        return layer
    }

    /**
     * @brief 解析从祖先传播而来及当前元素自身声明的所有文本装饰层。
     *
     * @return 按祖先到自身顺序排列的 `CSSTextDecoration` 数组。
     * @throws CSSError 当任一装饰层的线条、样式、颜色、粗细或偏移声明不受支持时抛出。
     */
    public func decorations() throws -> [CSSTextDecoration] {
        var layers = ancestorDecorations
        if let own = decorationTokens { layers.append(own) }
        return try layers.map { layer in
            func length(_ key: String) throws -> CSSLength? {
                guard let value = layer[key]?.lowercased(), value != "auto",
                      !(value == "from-font" && key == "text-decoration-thickness") else { return nil }
                guard let result = CSSLength(value) else { throw CSSError.unsupported(value) }
                return result
            }
            let names = CSSSyntax.words(in: (layer["text-decoration-line"] ?? "")[...])
            let lines = Set(names.compactMap { CSSSyntax.lines[$0.lowercased()] })
            guard !lines.isEmpty, lines.count == names.count,
                  let style = CSSSyntax.decorationStyles[layer["text-decoration-style"]?.lowercased() ?? ""],
                  let color = CSSColor(layer["text-decoration-color"] ?? "") else { throw CSSError.unsupported("text-decoration") }
            return try CSSTextDecoration(lines: lines, style: style, color: color,
                thickness: length("text-decoration-thickness"), offset: length("text-underline-offset"))
        }
    }
}
