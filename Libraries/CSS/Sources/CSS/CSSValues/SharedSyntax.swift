import Foundation

extension CSSSyntax {
    public static func families(_ source: String) -> [String] {
        components(source[...], separatedBy: ",").map {
            let item = $0.drop(while: isCSSWhitespace)
            if let (family, rest) = quotedCSSString(item), rest.allSatisfy(\.isWhitespace) { return family }
            return item.trimmingCharacters(in: .whitespacesAndNewlines)
        }.filter { !$0.isEmpty }
    }

    /// @brief `font-variant-ligatures` 关键字到对应 OpenType 连字标签的映射表。
    static let ligatureTags = [
        "common-ligatures": ["liga", "clig"], "discretionary-ligatures": ["dlig"],
        "historical-ligatures": ["hlig"], "contextual": ["calt"]
    ]

    /**
     * @brief 将 `font-feature-settings` 或 `font-variant-ligatures` 声明解析为 OpenType 四字符标签开关字典。
     *
     * @param source 属性值字符串。
     * @param property 属性名（`font-feature-settings` 或 `font-variant-ligatures`）。
     * @return 4 字节 ASCII 标签到整型值（`0`/`1`/索引）的映射表；语法非法时返回 `nil`。
     */
    public static func fontFeatures(_ source: String, property: String) -> [String: Int]? {
        let value = source.trimmingCharacters(in: .whitespacesAndNewlines)
        let keyword = value.lowercased()
        if keyword == "normal" || keyword == "initial" { return [:] }
        if property == "font-variant-ligatures" {
            if keyword == "none" {
                return Dictionary(uniqueKeysWithValues: ligatureTags.values.joined().map { ($0, 0) })
            }
            var features: [String: Int] = [:]
            for word in words(in: value[...]) {
                let token = word.lowercased()
                let disabled = token.hasPrefix("no-")
                let name = disabled ? String(token.dropFirst(3)) : token
                guard let tags = ligatureTags[name], tags.allSatisfy({ features[$0] == nil }) else { return nil }
                for tag in tags { features[tag] = disabled ? 0 : 1 }
            }
            return features.isEmpty ? nil : features
        }
        var features: [String: Int] = [:]
        for component in components(value[...], separatedBy: ",") {
            let item = component.drop(while: \.isWhitespace)
            guard let (tag, remainder) = CSSSyntax.quotedCSSString(item), tag.utf8.count == 4,
                  tag.utf8.allSatisfy({ (0x20...0x7e).contains($0) }) else { return nil }
            let setting = remainder.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            switch setting {
            case "", "on": features[tag] = 1
            case "off": features[tag] = 0
            default:
                guard let index = Int(setting), index >= 0 else { return nil }
                features[tag] = index
            }
        }
        return features
    }
    public static func gradientAngle(_ token: String) -> Double? {
        if Double(token) == 0 { return 0 }
        for (unit, factor) in [("grad", 0.9), ("deg", 1.0), ("rad", 180 / Double.pi), ("turn", 360.0)]
            where token.lowercased().hasSuffix(unit) {
            guard let value = Double(token.dropLast(unit.count)), value.isFinite, abs(value) <= 1e8 else { return nil }
            return value * factor * .pi / 180
        }
        return nil
    }

    public static func distributeStops(_ offsets: inout [Double?]) {
        guard offsets.count >= 2 else { return }
        offsets[0] = offsets[0] ?? 0
        offsets[offsets.count - 1] = offsets[offsets.count - 1] ?? 1
        var last = 0
        for index in offsets.indices.dropFirst() {
            guard let offset = offsets[index] else { continue }
            let start = offsets[last]!
            let end = max(start, offset)
            offsets[index] = end
            if index > last + 1 {
                for implicit in (last + 1)..<index {
                    offsets[implicit] = start + (end - start) * Double(implicit - last) / Double(index - last)
                }
            }
            last = index
        }
    }
    static let corners = ["border-top-left-radius", "border-top-right-radius", "border-bottom-right-radius", "border-bottom-left-radius"]
    public static func four<T>(_ values: [T]) -> [T] {
        guard !values.isEmpty else { return [] }
        let second = values.count > 1 ? values[1] : values[0]
        return [values[0], second, values.count > 2 ? values[2] : values[0], values.count > 3 ? values[3] : second]
    }
    public static func radiusDeclarations(_ value: String) -> [String: String] {
        let normalized = value.lowercased()
        if normalized.contains("var(") || ["inherit", "initial", "unset", "revert", "revert-layer"].contains(normalized) {
            return Dictionary(uniqueKeysWithValues: corners.map { ($0, value) })
        }
        let axes = components(value[...], separatedBy: "/")
        guard (1...2).contains(axes.count) else { return [:] }
        func list(_ axis: Substring) -> [Substring]? {
            let values = words(in: axis)
            guard (1...4).contains(values.count), values.allSatisfy({
                CSSNumeric(String($0), nonnegative: true, allowsViewportUnits: true) != nil
            }) else { return nil }
            return four(values)
        }
        guard let horizontal = list(axes[0]), let vertical = list(axes.last!) else { return [:] }
        return Dictionary(uniqueKeysWithValues: corners.indices.map { (corners[$0], "\(horizontal[$0]) \(vertical[$0])") })
    }

}
