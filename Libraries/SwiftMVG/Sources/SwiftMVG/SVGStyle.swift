import Foundation

func svgOpacity(_ value: String?) throws -> Float {
    Float(min(1, max(0, try svgLength(value, 1, 1))))
}

func svgColor(_ raw: String, current: String? = nil) throws -> RGBA {
    let value = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    if value == "currentcolor" { return try svgColor(current?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "currentcolor" ? "black" : current ?? "black") }
    if value == "transparent" { return .clear }
    if (value.hasPrefix("rgb(") || value.hasPrefix("rgba(")), value.last == ")" {
        let parts = value.drop(while: { $0 != "(" }).dropFirst().dropLast()
            .split(whereSeparator: { $0 == "," || $0.isWhitespace || $0 == "/" })
        guard (3...4).contains(parts.count) else { throw MVGError.invalidResource }
        let c = try parts.prefix(3).map { Float(min(255, max(0, try svgLength(String($0), 255))) / 255) }
        return try RGBA(c[0], c[1], c[2], parts.count == 4 ? svgOpacity(String(parts[3])) : 1)
    }
    let named = ["black":"000000", "white":"ffffff", "red":"ff0000", "green":"008000", "blue":"0000ff",
                 "yellow":"ffff00", "cyan":"00ffff", "aqua":"00ffff", "lime":"00ff00", "magenta":"ff00ff",
                 "fuchsia":"ff00ff", "silver":"c0c0c0", "teal":"008080", "navy":"000080", "maroon":"800000",
                 "olive":"808000", "purple":"800080", "orange":"ffa500", "gray":"808080", "grey":"808080"]
    var hex = value.hasPrefix("#") ? String(value.dropFirst()) : named[value] ?? ""
    if hex.count == 3 || hex.count == 4 { hex = hex.map { "\($0)\($0)" }.joined() }
    if hex.count == 6 { hex += "ff" }
    guard hex.count == 8, let bits = UInt32(hex, radix: 16) else { throw MVGError.unsupportedFeature }
    func channel(_ shift: Int) -> Float { Float((bits >> shift) & 255) / 255 }
    return RGBA(channel(24), channel(16), channel(8), channel(0))
}

struct SVGStyles {
    private static let inherited: Set<String> = [
        "fill", "color", "fill-opacity", "fill-rule", "stroke", "stroke-width", "stroke-opacity",
        "stroke-linecap", "stroke-linejoin", "stroke-miterlimit", "clip-rule", "visibility",
        "font-family", "font-size", "font-weight", "font-style", "text-anchor", "text-decoration",
        "text-decoration-line", "text-decoration-style", "text-decoration-color", "text-decoration-thickness",
        "text-underline-offset"
    ]
    private static let properties = inherited.union(["opacity", "display", "clip-path", "stop-color", "stop-opacity",
        "stroke-dasharray", "stroke-dashoffset", "mask", "filter", "mix-blend-mode", "vector-effect",
        "marker", "marker-start", "marker-end", "marker-mid", "paint-order", "writing-mode", "letter-spacing"])
    private var rules = [String: [(Int, SVGAttributes)]]()

    private static func declarations(_ text: String) throws -> SVGAttributes {
        var values = SVGAttributes()
        for item in text.split(separator: ";") {
            if item.allSatisfy({ $0.isWhitespace }) { continue }
            let pair = item.split(separator: ":", maxSplits: 1)
            guard pair.count == 2 else { throw MVGError.invalidResource }
            let key = pair[0].trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard properties.contains(key) else { throw MVGError.unsupportedFeature }
            values[key] = pair[1].trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return values
    }

    init(_ styles: [String]) throws {
        var order = 0
        for style in styles {
            let css = style.replacingOccurrences(of: "(?s)/[*].*?[*]/", with: "", options: .regularExpression)
            for block in css.split(separator: "}") where !block.allSatisfy({ $0.isWhitespace }) {
                let parts = block.split(separator: "{", maxSplits: 1, omittingEmptySubsequences: false)
                guard parts.count == 2 else { throw MVGError.invalidResource }
                let values = try Self.declarations(String(parts[1]))
                for selector in parts[0].split(separator: ",") {
                    let key = selector.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard key == "*" || key.range(of: "^[.#]?[a-zA-Z_][-a-zA-Z0-9_]*$", options: .regularExpression) != nil
                    else { throw MVGError.unsupportedFeature }
                    rules[key, default: []].append((order, values))
                    order += 1
                    if order > 4096 { throw MVGError.capacityExceeded }
                }
            }
        }
    }

    func resolve(_ node: SVGNode, parent: SVGAttributes = [:]) throws -> SVGAttributes {
        let a = node.attributes
        var result = parent.filter { Self.inherited.contains($0.key) }
        func apply(_ values: SVGAttributes) {
            for (key, value) in values { result[key] = value == "inherit" ? parent[key] : value }
        }
        apply(a.filter { Self.properties.contains($0.key) })
        for key in ["*", node.name] {
            for (_, value) in rules[key] ?? [] { apply(value) }
        }
        if let classes = a["class"] {
            let names = Set(classes.split(whereSeparator: { $0.isWhitespace }))
            let matches = names.flatMap { rules["." + $0] ?? [] }
            for (_, value) in matches.sorted(by: { $0.0 < $1.0 }) { apply(value) }
        }
        if let id = a["id"] {
            for (_, value) in rules["#" + id] ?? [] { apply(value) }
        }
        if let inline = a["style"] { apply(try Self.declarations(inline)) }
        for (key, value) in result where !Self.inherited.contains(key) &&
            !["opacity", "display", "clip-path", "stop-color", "stop-opacity"].contains(key) &&
            value != "none" && value != "normal" && value != "0" { throw MVGError.unsupportedFeature }
        return result
    }
}
