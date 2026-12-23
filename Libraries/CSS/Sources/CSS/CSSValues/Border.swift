import GraphicsCore

extension CSSSyntax {
    static let lineStyles: [String: CSSLineStyle] = [
        "none": .none, "hidden": .hidden, "solid": .solid, "double": .double, "dotted": .dotted,
        "dashed": .dashed, "groove": .groove, "ridge": .ridge, "inset": .inset, "outset": .outset
    ]

    static func borderWidth(_ token: String) -> CSSLength? {
        let value = ["thin": "1px", "medium": "3px", "thick": "5px"][token.lowercased()] ?? token
        guard !value.contains("%"), CSSNumeric(value, nonnegative: true, allowsViewportUnits: true) != nil else { return nil }
        return CSSLength(value)
    }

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
