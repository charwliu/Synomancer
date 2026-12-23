/**
 * @file BackgroundSyntax.swift
 * @brief 提供 CSS `background` 简写属性的默认值映射与长写展开解析。
 */

import Foundation

extension CSSSyntax {
    /// @brief `background` 简写对应的所有长写属性及其 CSS 初始值映射表。
    public static let backgroundInitial: [String: String] = [
        "background-image": "none", "background-position": "0% 0%", "background-size": "auto",
        "background-repeat": "repeat", "background-origin": "padding-box", "background-clip": "border-box", "background-attachment": "scroll",
        "background-color": "transparent"
    ]

    /**
     * @brief 将 `background` 简写声明展开为多图层逗号分隔的长写属性映射。
     *
     * 支持全局关键字与 `var(...)` 透传，并校验背景色仅允许出现在最后一层且图层总数不超过 32。
     *
     * @param value `background` 简写属性值字符串。
     * @param acceptsPosition 校验候选定位字符串是否合法的回调闭包。
     * @param image 校验单个词法子串是否为图像值的回调闭包。
     * @return 展开后的长写属性键值字典；输入非法或超出长度/图层上限时返回空字典。
     */
    public static func backgroundDeclarations(_ value: String, acceptsPosition: (String) -> Bool,
                                              image: (Substring) -> Bool) -> [String: String] {
        let normalized = value.lowercased()
        if wide(normalized) || normalized.contains("var(") { return backgroundInitial.mapValues { _ in value } }
        guard value.utf8.count <= 16_384 else { return [:] }
        let parts = components(value[...], separatedBy: ",")
        guard (1...32).contains(parts.count) else { return [:] }
        var entries: [String: [String]] = [:]
        var color = backgroundInitial["background-color"]!
        for (index, part) in parts.enumerated() {
            guard let layer = shorthandLayer(part, acceptsPosition: acceptsPosition, image: image) else { return [:] }
            if let declaredColor = layer["background-color"] {
                guard index == parts.count - 1 else { return [:] }
                color = declaredColor
            }
            for (key, fallback) in backgroundInitial where key != "background-color" {
                entries[key, default: []].append(layer[key] ?? fallback)
            }
        }
        var result = entries.mapValues { $0.joined(separator: ", ") }
        result["background-color"] = color
        return result
    }

    /**
     * @brief 解析 `background` 简写中单个图层的分量声明。
     *
     * 支持可选的 `position / size` 斜杠语法、图像、重复、附着、参考盒与背景色。
     *
     * @param value 单层简写子串。
     * @param acceptsPosition 校验候选定位字符串是否合法的回调闭包。
     * @param image 校验单个词法子串是否为图像值的回调闭包。
     * @return 解析出的该层长写键值映射；语法冲突或非法时返回 `nil`。
     */
    private static func shorthandLayer(_ value: Substring, acceptsPosition: (String) -> Bool,
                                       image: (Substring) -> Bool) -> [String: String]? {
        let sides = components(value, separatedBy: "/")
        guard (1...2).contains(sides.count) else { return nil }
        let leading = words(in: sides[0])
        guard !leading.isEmpty else { return nil }
        var trailing = sides.count == 2 ? words(in: sides[1]) : []
        var result: [String: String] = [:]
        if sides.count == 2 {
            guard let first = trailing.first,
                  BackgroundSize(first.lowercased()) != nil else { return nil }
            var size = first.lowercased()
            trailing.removeFirst()
            if let second = trailing.first {
                let pair = size + " " + second.lowercased()
                if BackgroundSize(pair) != nil {
                    size = pair
                    trailing.removeFirst()
                }
            }
            result["background-size"] = size
        }

        var position: [String] = [], repeats: [String] = [], boxes: [String] = []
        for (index, token) in (leading + trailing).enumerated() {
            let lower = token.lowercased()
            if image(token) {
                guard result["background-image"] == nil else { return nil }
                result["background-image"] = String(token)
            } else if boxesByName[lower] != nil {
                boxes.append(lower)
            } else if repeatPair(lower) != nil {
                repeats.append(lower)
            } else if ["scroll", "fixed", "local"].contains(lower) {
                guard result["background-attachment"] == nil else { return nil }
                result["background-attachment"] = lower
            } else if isColor(lower) {
                guard result["background-color"] == nil else { return nil }
                result["background-color"] = String(token)
            } else {
                guard index < leading.count else { return nil }
                position.append(lower)
            }
        }
        guard boxes.count <= 2 else { return nil }
        if let first = boxes.first {
            result["background-origin"] = first
            result["background-clip"] = boxes.last
        }
        if !repeats.isEmpty {
            let value = repeats.joined(separator: " ")
            guard repeatPair(value) != nil else { return nil }
            result["background-repeat"] = value
        }
        if !position.isEmpty {
            let value = position.joined(separator: " ")
            guard acceptsPosition(value) else { return nil }
            result["background-position"] = value
        } else if sides.count == 2 { return nil }
        return result
    }
}
