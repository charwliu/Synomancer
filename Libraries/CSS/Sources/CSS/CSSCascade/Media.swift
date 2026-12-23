/**
 * @file Media.swift
 * @brief 实现 CSS 媒体查询（`@media` 与样式表 `media` 属性）的解析与视口条件求值。
 */

import Foundation
import GraphicsCore

@_spi(Parsing) extension CSSSyntax {
    /**
     * @brief CSS `@media` 与样式表 `media` 属性媒体查询求值器。
     *
     * 支持 `all`/`screen` 媒体类型、`not`/`only`/`and`/`or` 逻辑组合，以及基于视口的
     * `width`、`height`、`aspect-ratio`、`orientation` 与区间比较语法（Media Queries Level 4）。
     */
    public struct Media {
        /// @brief 当前视口逻辑尺寸；流式无固定视口时为 `nil`。
        let viewport: Size2D?

        /**
         * @brief 使用可选的视口逻辑尺寸初始化媒体查询求值器。
         *
         * @param viewport 当前视口逻辑尺寸；无固定视口时传入 `nil`。
         */
        public init(viewport: Size2D?) { self.viewport = viewport }

        /**
         * @brief 判断逗号分隔的媒体查询列表是否至少有一项匹配当前视口。
         *
         * @param expression 媒体查询表达式字符串；为 `nil` 或空白时视为匹配。
         * @return 匹配时返回 `true`。
         */
        public func matches(_ expression: String?) -> Bool {
            guard let expression else { return true }
            let query = expression.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
            if query.isEmpty { return true }
            return CSSSyntax.components(query[...], separatedBy: ",").contains { item in
                evaluate(CSSSyntax.words(in: item)) == true
            }
        }

        /**
         * @brief 评估单条媒体查询词元序列的三值逻辑结果（真、假或未知 `nil`）。
         *
         * @param words 已按空白拆分的查询词元数组。
         * @return 求值结果；语法无法识别或特性未知时返回 `nil`。
         */
        private func evaluate(_ words: [Substring]) -> Bool? {
            guard let first = words.first else { return nil }
            if first.hasPrefix("(") || (first == "not" && words.dropFirst().first?.hasPrefix("(") == true) {
                return condition(words, depth: 0)
            }
            let qualified = first == "not" || first == "only"
            let media = Array(words.dropFirst(qualified ? 1 : 0))
            guard let type = media.first, type.allSatisfy(CSSSyntax.isIdentifierCharacter) else { return nil }
            if media.count > 1, media[1] != "and" || media.count < 3 { return nil }
            let applies = type == "all" || type == "screen"
            let result = if !applies { Optional(false) }
                         else if media.count == 1 { Optional(true) }
                         else { condition(Array(media.dropFirst(2)), depth: 0, allowsOr: false) }
            return first == "not" ? result.map { !$0 } : result
        }

        /**
         * @brief 递归求值媒体条件表达式（支持 `not`、`and`、`or` 及括号分组）。
         *
         * @param words 媒体条件词元序列。
         * @param depth 当前递归深度（限制最大 16 层）。
         * @param allowsOr 是否允许顶层出现 `or`（跟在媒体类型 `and` 后按规范不允许）。
         * @return 三值逻辑结果；未知或语法非法返回 `nil`。
         */
        private func condition(_ words: [Substring], depth: Int, allowsOr: Bool = true) -> Bool? {
            guard depth < 16, let first = words.first else { return nil }
            if first == "not" {
                guard words.count == 2 else { return nil }
                return inParentheses(words[1], depth: depth).map { !$0 }
            }
            guard !words.count.isMultiple(of: 2) else { return nil }
            if words.count == 1 { return inParentheses(first, depth: depth) }
            let join = words[1]
            guard join == "and" || join == "or" && allowsOr,
                  stride(from: 1, to: words.count, by: 2).allSatisfy({ words[$0] == join }) else { return nil }
            let decisive = join == "or"
            var unknown = false
            for index in stride(from: 0, to: words.count, by: 2) {
                guard words[index].first == "(" else { return nil }
                if let result = inParentheses(words[index], depth: depth) {
                    if result == decisive { return result }
                } else { unknown = true }
            }
            return unknown ? nil : !decisive
        }

        /**
         * @brief 求值括号包裹的嵌套媒体条件或单个媒体特性表达式。
         *
         * @param text 以 `(` 开头的括号表达式子串。
         * @param depth 当前递归深度。
         * @return 三值逻辑求值结果。
         */
        private func inParentheses(_ text: Substring, depth: Int) -> Bool? {
            guard text.first == "(" else { return nil }
            let rest = text.dropFirst()
            guard let end = CSSSyntax.endOfFunction(rest), rest.index(after: end) == rest.endIndex else { return nil }
            let inner = rest[..<end].trimmingCharacters(in: .whitespacesAndNewlines)
            let words = CSSSyntax.words(in: inner[...])
            if words.first?.hasPrefix("(") == true || words.first == "not" {
                return condition(words, depth: depth + 1)
            }
            return feature(inner[...])
        }

        /**
         * @brief 求值单个媒体特性表达式（如 `min-width: 600px`、`orientation: landscape` 或区间比较）。
         *
         * @param text 去掉外层括号后的媒体特性子串。
         * @return 特性求值结果；不受支持或视口缺失时返回 `nil`。
         */
        private func feature(_ text: Substring) -> Bool? {
            let parts = CSSSyntax.components(text, separatedBy: ":")
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            if parts.count == 2 {
                let name = parts[0]
                let value = parts[1]
                if name == "orientation", let viewport {
                    guard value == "portrait" || value == "landscape" else { return nil }
                    return (viewport.width > viewport.height) == (value == "landscape")
                }
                let hasBound = name.hasPrefix("min-") || name.hasPrefix("max-")
                let key = hasBound ? String(name.dropFirst(4)) : name
                guard let actual = measure(key), let expected = threshold(value, for: key) else { return nil }
                if name.hasPrefix("min-") { return actual >= expected }
                if name.hasPrefix("max-") { return actual <= expected }
                return actual == expected
            }
            guard parts.count == 1 else { return nil }
            if parts[0] == "orientation" { return viewport.map { _ in true } }
            if let actual = measure(parts[0]) { return actual > 0 }
            return range(text)
        }

        /**
         * @brief 读取当前视口对应媒体特性的实际数值。
         *
         * @param name 特性名（支持 `width`、`height`、`aspect-ratio`）。
         * @return 对应的度量值；视口缺失或特性不支持时返回 `nil`。
         */
        private func measure(_ name: String) -> Double? {
            guard let viewport, viewport.width.isFinite, viewport.height.isFinite,
                  viewport.width > 0, viewport.height > 0 else { return nil }
            switch name {
            case "width": return viewport.width
            case "height": return viewport.height
            case "aspect-ratio": return viewport.width / viewport.height
            default: return nil
            }
        }

        /**
         * @brief 将媒体查询中声明的阈值字符串解析为与 `measure(_:)` 同量纲的数值。
         *
         * @param input 阈值字符串（长度或宽高比分数）。
         * @param name 对应媒体特性名。
         * @return 解析得到的阈值；语法非法时返回 `nil`。
         */
        private func threshold(_ input: String, for name: String) -> Double? {
            if name == "aspect-ratio" {
                let parts = input.split(separator: "/", omittingEmptySubsequences: false)
                guard parts.count <= 2, let first = parts.first,
                      let width = Double(first.trimmingCharacters(in: .whitespaces)), width.isFinite, width >= 0 else { return nil }
                if parts.count == 1 { return Double(width) }
                guard let height = Double(parts[1].trimmingCharacters(in: .whitespaces)), height.isFinite, height > 0 else { return nil }
                return Double(width / height)
            }
            guard !input.contains("%") else { return nil }
            return CSSNumeric(input, dimension: .length, allowsViewportUnits: true)?
                .resolve(relative: 0, em: 16, viewport: viewport)
        }

        /**
         * @brief 求值媒体查询区间语法（如 `400px <= width <= 800px`）。
         *
         * @param text 区间表达式子串。
         * @return 比较结果；表达式非法或特性不可度量时返回 `nil`。
         */
        private func range(_ text: Substring) -> Bool? {
            var values: [String] = []
            var operators: [String] = []
            var start = text.startIndex
            for index in CSSSyntax.boundaries(in: text, for: ["<", ">", "="]) where index >= start {
                guard operators.count < 2 else { return nil }
                var end = text.index(after: index)
                if text[index] != "=", end < text.endIndex, text[end] == "=" { text.formIndex(after: &end) }
                values.append(text[start..<index].trimmingCharacters(in: .whitespacesAndNewlines))
                operators.append(String(text[index..<end]))
                start = end
            }
            values.append(text[start...].trimmingCharacters(in: .whitespacesAndNewlines))
            guard !operators.isEmpty, let axis = values.firstIndex(where: { measure($0) != nil }),
                  let actual = measure(values[axis]) else { return nil }
            if operators.count == 2 {
                guard axis == 1, operators[0].first == operators[1].first, operators[0] != "=" else { return nil }
            }
            let limits = values.enumerated().compactMap { index, value in index == axis ? actual : threshold(value, for: values[axis]) }
            guard limits.count == values.count else { return nil }
            return operators.enumerated().allSatisfy { index, op in
                let left = limits[index]
                let right = limits[index + 1]
                switch op {
                case "=": return left == right
                case "<": return left < right
                case ">": return left > right
                case "<=": return left <= right
                default: return left >= right
                }
            }
        }
    }
}
