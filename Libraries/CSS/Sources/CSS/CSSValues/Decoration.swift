import GraphicsCore

extension CSSSyntax {
    static let decorationInitial = ["text-decoration-line": "none", "text-decoration-style": "solid",
                                    "text-decoration-color": "currentColor", "text-decoration-thickness": "auto"]
    static let decorationStyles: [String: CSSDecorationStyle] = [
        "solid": .solid, "double": .double, "dashed": .dashed, "dotted": .dotted, "wavy": .wavy
    ]
    static let lines: [String: CSSDecorationLine] = [
        "underline": .underline, "overline": .overline, "line-through": .lineThrough
    ]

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
    var decorationTokens: [String: String]? {
        guard token("text-decoration-line").lowercased() != "none" else { return nil }
        var layer = CSSSyntax.decorationInitial
        for key in layer.keys { layer[key] = token(key) }
        layer["text-underline-offset"] = token("text-underline-offset")
        return layer
    }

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
