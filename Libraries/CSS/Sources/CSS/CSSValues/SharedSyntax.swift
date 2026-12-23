/**
 * @file SharedSyntax.swift
 * @brief 提供字体族、OpenType 特性、渐变角度与色标分布及圆角简写等共享 CSS 语法解析辅助。
 */

import Foundation

extension CSSSyntax {
    /**
     * @brief 解析逗号分隔的 `font-family` 列表，去除首尾空白并解码引号包裹的字体族名。
     *
     * @param source `font-family` 属性值字符串。
     * @return 非空字体族名称数组，保持声明顺序。
     */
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

    /**
     * @brief 将 CSS 角度词法（`0`、`deg`、`grad`、`rad`、`turn`）解析为弧度值。
     *
     * @param token 角度词法字符串。
     * @return 对应的弧度值；单位非法、数值非有限或绝对值超过上限时返回 `nil`。
     */
    public static func gradientAngle(_ token: String) -> Double? {
        if Double(token) == 0 { return 0 }
        for (unit, factor) in [("grad", 0.9), ("deg", 1.0), ("rad", 180 / Double.pi), ("turn", 360.0)]
            where token.lowercased().hasSuffix(unit) {
            guard let value = Double(token.dropLast(unit.count)), value.isFinite, abs(value) <= 1e8 else { return nil }
            return value * factor * .pi / 180
        }
        return nil
    }

    /**
     * @brief 按 CSS Images 规范原地补齐渐变色标的隐式位置并保证单调非递减。
     *
     * @param offsets 色标偏移量数组，`nil` 表示未显式指定位置；调用后所有元素均被填充为有序偏移。
     */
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

    /// @brief 四个边框圆角长写属性名列表（顺时针：左上、右上、右下、左下）。
    static let corners = ["border-top-left-radius", "border-top-right-radius", "border-bottom-right-radius", "border-bottom-left-radius"]

    /**
     * @brief 按 CSS 四边/四角简写规则将 1~4 个值补齐为 4 元素数组。
     *
     * @param values 包含 1 至 4 个元素的输入数组。
     * @return 补齐后的 4 元素数组；输入为空时返回空数组。
     */
    public static func four<T>(_ values: [T]) -> [T] {
        guard !values.isEmpty else { return [] }
        let second = values.count > 1 ? values[1] : values[0]
        return [values[0], second, values.count > 2 ? values[2] : values[0], values.count > 3 ? values[3] : second]
    }

    /**
     * @brief 将 `border-radius` 简写声明（支持可选 `/` 分隔的水平与垂直半径）展开为四个角长写映射。
     *
     * @param value `border-radius` 简写属性值字符串。
     * @return 四个圆角长写属性到 `"x y"` 值字符串的映射表；语法非法时返回空字典。
     */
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
