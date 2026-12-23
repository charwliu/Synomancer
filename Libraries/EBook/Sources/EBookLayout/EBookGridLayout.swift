/**
 * @file EBookGridLayout.swift
 * @brief 实现 CSS Grid 网格布局的简写属性展开、轨道解析、自动放置与轨道尺寸求解算法。
 */

import EBookStyles
import Foundation

/**
 * @brief CSS 网格（Grid）布局引擎。
 *
 * 在网格的逻辑行内轴与块轴坐标系中完成轨道定义解析、网格项显式/自动放置以及轨道尺寸分配。
 */
struct EBookGridLayout {
    /// @brief 支持展开的 CSS 网格布局简写属性名集合。
    static let shorthands: Set<String> = ["grid", "grid-column", "grid-row", "grid-area", "grid-template", "place-items", "place-self", "place-content"]
    /// @brief 网格布局识别并参与计算的 CSS 属性名集合（含简写属性及完整属性）。
    static let properties = shorthands.union([
        "grid-column-start", "grid-column-end", "grid-row-start", "grid-row-end",
        "grid-template-columns", "grid-template-rows", "grid-template-areas",
        "grid-auto-columns", "grid-auto-rows", "grid-auto-flow", "justify-items", "justify-self"
    ])
    /// @brief 单个维度允许的最大轨道数量上限，防止恶意或异常样式造成内存膨胀。
    private static let trackLimit = 256

    /**
     * @brief 网格容器的外部盒显示类型。
     */
    enum Display {
        /// @brief 块级网格容器（`display: grid` 或 `block grid`）。
        case block
        /// @brief 行内级网格容器（`display: inline-grid` 或 `inline grid`）。
        case inline

        /**
         * @brief 从 CSS `display` 属性值解析网格显示类型。
         *
         * @param css `display` 声明取值字符串。
         * @return 匹配的网格显示类型；非网格显示值时返回 `nil`。
         */
        init?(_ css: String?) {
            switch css?.lowercased() {
            case "grid": self = .block
            case "inline-grid": self = .inline
            case let value?:
                let parts = EBookCSS.words(in: value[...])
                guard parts.count == 2, parts.contains("grid") else { return nil }
                if parts.contains("block") { self = .block }
                else if parts.contains("inline") { self = .inline }
                else { return nil }
            case nil: return nil
            }
        }
    }

    /**
     * @brief 将 CSS 网格简写属性展开为对应的标准长属性映射。
     *
     * 支持 `grid`、`grid-template`、`grid-area`、`grid-row`、`grid-column`
     * 以及 `place-items`、`place-self`、`place-content`。
     *
     * @param property 简写属性名。
     * @param value 属性原始取值字符串。
     * @param pending 是否处于待定解析阶段（如包含 CSS 变量，需透传给全部子属性）。
     * @return 展开后的属性名到取值字典；语法无效时返回空字典。
     */
    static func abbreviation(_ property: String, value: String, pending: Bool) -> [String: String] {
        let keys: [String]
        switch property {
        case "grid": keys = ["grid-template-rows", "grid-template-columns", "grid-template-areas",
                             "grid-auto-rows", "grid-auto-columns", "grid-auto-flow"]
        case "grid-area": keys = ["grid-row-start", "grid-column-start", "grid-row-end", "grid-column-end"]
        case "grid-template": keys = ["grid-template-rows", "grid-template-columns", "grid-template-areas"]
        case "grid-row", "grid-column": keys = [property + "-start", property + "-end"]
        default:
            let suffix = String(property.dropFirst("place-".count))
            keys = ["align-" + suffix, "justify-" + suffix]
        }
        if pending || ["inherit", "initial", "unset", "revert", "revert-layer"].contains(value.lowercased()) {
            return Dictionary(uniqueKeysWithValues: keys.map { ($0, value) })
        }
        if property == "grid" {
            let initial = ["grid-template-rows": "none", "grid-template-columns": "none", "grid-template-areas": "none",
                           "grid-auto-rows": "auto", "grid-auto-columns": "auto", "grid-auto-flow": "row"]
            let sides = EBookCSS.components(value[...], separatedBy: "/")
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            if sides.count == 2, sides.allSatisfy({ !$0.isEmpty }) {
                let words = sides.map { EBookCSS.words(in: $0[...]) }
                let markers = words.indices.filter { words[$0].contains { $0.lowercased() == "auto-flow" } }
                if let implicit = markers.first {
                    guard markers.count == 1 else { return [:] }
                    let terms = words[implicit]
                    let prefix = terms.prefix { ["auto-flow", "dense"].contains($0.lowercased()) }.map { $0.lowercased() }
                    let sizes = terms.dropFirst(prefix.count)
                    guard Set(prefix).count == prefix.count, prefix.contains("auto-flow"),
                          !sizes.contains(where: { ["auto-flow", "dense"].contains($0.lowercased()) }) else { return [:] }
                    var values = initial
                    let byRow = implicit == 0
                    let direction = byRow ? "row" : "column"
                    values[byRow ? "grid-template-columns" : "grid-template-rows"] = sides[1 - implicit]
                    values[byRow ? "grid-auto-rows" : "grid-auto-columns"] = sizes.isEmpty ? "auto" : sizes.joined(separator: " ")
                    values["grid-auto-flow"] = prefix.contains("dense") ? direction + " dense" : direction
                    return values
                }
            }
            let template = abbreviation("grid-template", value: value, pending: false)
            return template.isEmpty ? [:] : initial.merging(template) { _, declared in declared }
        }
        if property == "grid-template" {
            if value == "none" { return Dictionary(uniqueKeysWithValues: keys.map { ($0, value) }) }
            let sides = EBookCSS.components(value[...], separatedBy: "/")
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            guard (1...2).contains(sides.count), sides.allSatisfy({ !$0.isEmpty }) else { return [:] }
            let words = EBookCSS.words(in: sides[0][...])
            let columns = sides.count == 2 ? sides[1] : "none"
            func quoted(_ word: Substring) -> Bool { word.first == "\"" || word.first == "'" }
            guard words.contains(where: quoted) else {
                return sides.count == 2 ? [keys[0]: sides[0], keys[1]: columns, keys[2]: "none"] : [:]
            }
            var tracks: [Substring] = []
            var areas: [Substring] = []
            var needsTrack = false
            var inLineNames = false
            for word in words {
                if inLineNames || word.hasPrefix("[") {
                    if needsTrack { tracks.append("auto"); needsTrack = false }
                    inLineNames = !word.hasSuffix("]")
                    tracks.append(word)
                } else if quoted(word) {
                    if needsTrack { tracks.append("auto") }
                    areas.append(word)
                    needsTrack = true
                } else if needsTrack {
                    tracks.append(word)
                    needsTrack = false
                } else { return [:] }
            }
            if needsTrack { tracks.append("auto") }
            guard !inLineNames else { return [:] }
            return [keys[0]: tracks.joined(separator: " "), keys[1]: columns, keys[2]: areas.joined(separator: " ")]
        }
        if property.hasPrefix("place-") {
            var components = EBookCSS.words(in: value[...]).map(String.init)
            if components.count >= 2, ["safe", "unsafe", "first", "last"].contains(components[0]) {
                components.replaceSubrange(0...1, with: [components[0] + " " + components[1]])
            }
            if components.count == 3, ["safe", "unsafe", "first", "last"].contains(components[1]) {
                components.replaceSubrange(1...2, with: [components[1] + " " + components[2]])
            }
            guard (1...2).contains(components.count) else { return [:] }
            let single = property == "place-content" && components[0].hasSuffix("baseline") ? "start" : components[0]
            return [keys[0]: components[0], keys[1]: components.count == 2 ? components[1] : single]
        }
        let components = value.split(separator: "/", omittingEmptySubsequences: false)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        guard (1...keys.count).contains(components.count), components.allSatisfy({ !$0.isEmpty }) else { return [:] }
        var result = components
        while result.count < keys.count {
            let corresponding = result.count >= 2 ? result.count - 2 : 0
            let candidate = result[corresponding]
            let kind = Line(candidate)
            if case .named(_, nil) = kind { result.append(candidate) } else { result.append("auto") }
        }
        return Dictionary(uniqueKeysWithValues: zip(keys, result))
    }

    /**
     * @brief 网格轨道最小或最大尺寸函数所表示的宽度语义。
     */
    enum Breadth {
        /// @brief 固定确定长度值。
        case fixed(CGFloat)
        /// @brief 弹性权重值（`fr` 单位）。
        case flex(CGFloat)
        /// @brief 按最小内容尺寸收缩（`min-content`）。
        case minContent
        /// @brief 按最大内容尺寸伸展（`max-content`）。
        case maxContent
        /// @brief 自动尺寸（`auto` 或不可定值的百分比回退）。
        case auto
    }

    /**
     * @brief 单条网格轨道的尺寸约束描述（由最小、最大尺寸及可选 `fit-content()` 上限构成）。
     */
    struct Track {
        /// @brief 轨道最小尺寸函数，默认为 `.auto`。
        var minimum: Breadth = .auto
        /// @brief 轨道最大尺寸函数，默认为 `.auto`。
        var maximum: Breadth = .auto
        /// @brief 当轨道由 `fit-content(...)` 定义时记录的上限长度；否则为 `nil`。
        var fitContentLimit: CGFloat?

        /**
         * @brief 将单个 CSS 轨道尺寸词元解析为 `Breadth`。
         *
         * @param token CSS 轨道宽度词元（如 `auto`、`1fr`、`100px`）。
         * @param length 将长度或百分比词元解析为点值的回调。
         * @return 解析得到的 `Breadth`；无法识别时返回 `nil`。
         */
        private static func breadth(_ token: String, length: (String) -> CGFloat?) -> Breadth? {
            switch token.lowercased() {
            case "auto": return .auto
            case "min-content": return .minContent
            case "max-content": return .maxContent
            default:
                if token.lowercased().hasSuffix("fr"), let value = Double(token.dropLast(2)), value.isFinite, value >= 0 {
                    return .flex(min(100_000, value))
                }
                if let value = length(token), value.isFinite, value >= 0 { return .fixed(min(32_768, value)) }
                return token.contains("%") ? .auto : nil
            }
        }

        /**
         * @brief 创建一个默认自动尺寸轨道（`minimum = .auto`，`maximum = .auto`）。
         */
        init() {}

        /// @brief 已折叠为空的轨道常量（最小与最大尺寸均为 `0`，用于 `auto-fit` 闲置轨道）。
        static let collapsed = Track(minimum: .fixed(0), maximum: .fixed(0))

        /**
         * @brief 使用指定的最小和最大尺寸函数构造轨道。
         *
         * @param minimum 最小尺寸函数。
         * @param maximum 最大尺寸函数。
         */
        private init(minimum: Breadth, maximum: Breadth) {
            self.minimum = minimum
            self.maximum = maximum
        }

        /// @brief 若轨道包含确定的固定长度（用于估算 `auto-fill`/`auto-fit` 重复次数），返回其确定宽度；否则返回 `nil`。
        var definiteBreadth: CGFloat? {
            switch (minimum, maximum) {
            case let (.fixed(min), .fixed(max)): return Swift.max(min, max)
            case let (.fixed(value), _), let (_, .fixed(value)): return value
            default: return nil
            }
        }

        /**
         * @brief 从单个轨道尺寸表达式（含 `minmax()`、`fit-content()` 或基础宽度词元）初始化轨道。
         *
         * @param token CSS 轨道定义词元。
         * @param length 解析绝对或相对长度的回调。
         */
        init?(_ token: String, length: (String) -> CGFloat?) {
            if token.lowercased().hasPrefix("minmax("), token.hasSuffix(")") {
                let args = EBookCSS.components(token.dropFirst(7).dropLast(), separatedBy: ",")
                    .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                guard args.count == 2, let min = Self.breadth(args[0], length: length),
                      let max = Self.breadth(args[1], length: length) else { return nil }
                if case .flex = min { return nil }
                minimum = min
                maximum = max
            } else if token.lowercased().hasPrefix("fit-content("), token.hasSuffix(")") {
                guard let value = length(String(token.dropFirst(12).dropLast())), value.isFinite, value >= 0 else { return nil }
                fitContentLimit = min(32_768, value)
                maximum = .maxContent
            } else if let value = Self.breadth(token, length: length) {
                maximum = value
                if case .flex = value { minimum = .auto } else { minimum = value }
            } else { return nil }
        }
    }

    /**
     * @brief 解析后的显式轨道列表，包含轨道序列、命名网格线索引与可选的 `auto-fit` 范围。
     */
    struct TrackList {
        /**
         * @brief 轨道模板片段，记录局部轨道序列及其附带的命名网格线位置。
         */
        private struct Pattern {
            /// @brief 片段包含的轨道列表。
            var tracks: [Track] = []
            /// @brief 网格线名称到局部线索引列表的映射。
            var lines: [String: [Int]] = [:]

            /**
             * @brief 在指定局部网格线位置记录一个线名（自动去重连续重复索引）。
             *
             * @param name 网格线名称。
             * @param line 局部零基网格线索引。
             */
            mutating func nameLine(_ name: String, at line: Int) {
                if lines[name]?.last != line { lines[name, default: []].append(line) }
            }

            /**
             * @brief 将另一个轨道片段拼接到当前片段末尾，并偏移其命名线索引。
             *
             * @param other 待追加的轨道片段。
             */
            mutating func append(_ other: Pattern) {
                for (name, positions) in other.lines {
                    for index in positions { nameLine(name, at: tracks.count + index) }
                }
                tracks += other.tracks
            }

            /// @brief 若片段内每条轨道均有确定宽度，返回用于计算重复次数的总宽度（每条至少按 1 点计）；否则为 `nil`。
            var countingBreadth: CGFloat? {
                var sum: CGFloat = 0
                for track in tracks {
                    guard let size = track.definiteBreadth else { return nil }
                    sum += max(1, size)
                }
                return sum
            }
        }

        /**
         * @brief `repeat()` 表达式的重复模式。
         */
        private enum Repetition {
            /// @brief 固定重复次数。
            case count(Int)
            /// @brief 按可用空间自动填充（`auto-fill`）。
            case fill
            /// @brief 按可用空间自动填充并折叠空闲轨道（`auto-fit`）。
            case fit
        }

        /**
         * @brief 轨道列表中的一个顺序分片，由模板片段及其重复模式组成。
         */
        private struct Part {
            /// @brief 轨道模板片段。
            var pattern: Pattern
            /// @brief 重复模式，默认为重复一次。
            var repetition: Repetition = .count(1)
        }

        /// @brief 展开后的显式轨道数组。
        var tracks: [Track] = []
        /// @brief 网格线名称到显式零基线索引数组的映射。
        var lines: [String: [Int]] = [:]
        /// @brief 若存在 `repeat(auto-fit, ...)`，记录其展开后的轨道索引范围；否则为 `nil`。
        var autoFit: Range<Int>?

        /**
         * @brief 解析 CSS 轨道列表声明（如 `grid-template-columns` 或 `grid-auto-rows`）。
         *
         * @param value CSS 属性取值字符串；为 `nil` 或 `"none"` 时得到空轨道列表。
         * @param available 容器在该轴上的可用空间，用于求解 `auto-fill`/`auto-fit` 重复次数。
         * @param gap 相邻轨道间的沟槽间距。
         * @param permitsRepeat 是否允许包含 `repeat()` 函数。
         * @param length 将 CSS 长度词元转换为点值的回调。
         */
        init(_ value: String?, available: CGFloat? = nil, gap: CGFloat = 0, permitsRepeat: Bool = true,
             length: (String) -> CGFloat?) {
            guard let value, value.lowercased() != "none",
                  let parts = Self.parse(value[...], length: length, permitsRepeat: permitsRepeat) else { return }
            var fixedCount = 0
            var fixedBreadth: CGFloat? = 0
            var automatic: Pattern?
            for part in parts {
                switch part.repetition {
                case .count(let count):
                    fixedCount += part.pattern.tracks.count * count
                    guard fixedCount <= trackLimit else { return }
                    if let sum = fixedBreadth, let width = part.pattern.countingBreadth {
                        fixedBreadth = sum + width * CGFloat(count)
                    } else { fixedBreadth = nil }
                case .fill, .fit:
                    guard automatic == nil else { return }
                    automatic = part.pattern
                }
            }
            var repetitions = 1
            if let automatic {
                let limit = (trackLimit - fixedCount) / automatic.tracks.count
                guard limit > 0 else { return }
                if let available, let fixedBreadth, let width = automatic.countingBreadth {
                    let remaining = available + gap - fixedBreadth - CGFloat(fixedCount) * gap
                    let increment = width + CGFloat(automatic.tracks.count) * gap
                    repetitions = Int(min(CGFloat(limit), max(1, floor((remaining + 0.000001) / increment))))
                }
            }
            var combined = Pattern()
            for part in parts {
                let count: Int
                switch part.repetition {
                case .count(let authored): count = authored
                case .fill: count = repetitions
                case .fit:
                    count = repetitions
                    let start = combined.tracks.count
                    autoFit = start..<start + part.pattern.tracks.count * count
                }
                for _ in 0..<count { combined.append(part.pattern) }
            }
            tracks = combined.tracks
            lines = combined.lines
        }

        /**
         * @brief 将轨道列表源码词法切分为若干 `Part`（支持命名线 `[name]` 与非嵌套 `repeat()`）。
         *
         * @param source 原始轨道列表子串。
         * @param length 长度解析回调。
         * @param permitsRepeat 是否允许解析 `repeat()`。
         * @return 解析得到的分片数组；语法错误或超出轨道上限时返回 `nil`。
         */
        private static func parse(_ source: Substring, length: (String) -> CGFloat?, permitsRepeat: Bool) -> [Part]? {
            var pattern = Pattern()
            var parts: [Part] = []
            var inNames = false
            for word in EBookCSS.words(in: spacedLineNames(source)[...]) {
                if word == "[" {
                    guard !inNames else { return nil }
                    inNames = true
                } else if word == "]" {
                    guard inNames else { return nil }
                    inNames = false
                } else if inNames {
                    pattern.nameLine(String(word), at: pattern.tracks.count)
                } else if permitsRepeat, word.lowercased().hasPrefix("repeat("), word.hasSuffix(")") {
                    let args = EBookCSS.components(word.dropFirst(7).dropLast(), separatedBy: ",")
                        .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                    guard args.count == 2, let contents = parse(args[1][...], length: length, permitsRepeat: false)?.first?.pattern,
                          !contents.tracks.isEmpty else { return nil }
                    let repetition: Repetition
                    switch args[0].lowercased() {
                    case "auto-fill": repetition = .fill
                    case "auto-fit": repetition = .fit
                    default:
                        guard let count = Int(args[0]), (1...trackLimit).contains(count) else { return nil }
                        repetition = .count(count)
                    }
                    parts.append(Part(pattern: pattern))
                    parts.append(Part(pattern: contents, repetition: repetition))
                    pattern = Pattern()
                } else {
                    guard pattern.tracks.count < trackLimit, let track = Track(String(word), length: length) else { return nil }
                    pattern.tracks.append(track)
                }
            }
            guard !inNames else { return nil }
            parts.append(Part(pattern: pattern))
            return parts
        }

        /**
         * @brief 在顶层方括号 `[` 与 `]` 两侧补齐空格，便于按空白分割命名网格线标记。
         *
         * @param source 原始轨道列表字符串。
         * @return 规范化空格后的字符串。
         */
        private static func spacedLineNames(_ source: Substring) -> String {
            var result = ""
            var parentheses = 0
            var escaped = false
            for character in source {
                if escaped {
                    result.append(character)
                    escaped = false
                    continue
                }
                switch character {
                case "\\": escaped = true
                case "(": parentheses += 1
                case ")": parentheses = max(0, parentheses - 1)
                case "[", "]":
                    if parentheses == 0 {
                        result += " \(character) "
                        continue
                    }
                default: break
                }
                result.append(character)
            }
            return result
        }
    }

    /**
     * @brief 表示网格项单侧边界线声明（如 `grid-column-start` 或 `grid-row-end`）。
     */
    enum Line {
        /// @brief 自动定位（`auto`）。
        case auto
        /// @brief 基于正负 1-based 编号的显式网格线索引。
        case index(Int)
        /// @brief 按名称及可选序数引用的命名网格线。
        case named(String, Int?)
        /// @brief 相对另一侧锚点跨越指定轨道数或命名线的跨度声明（`span`）。
        case span(Int, String?)

        /**
         * @brief 解析 CSS 网格线声明值。
         *
         * @param value 属性取值字符串；非法或 `auto` 时退化为 `.auto`。
         */
        init(_ value: String?) {
            let words = (value ?? "").split(whereSeparator: \.isWhitespace)
            let values = words.filter { $0.lowercased() != "span" }
            let spans = words.count != values.count
            let numbers = values.compactMap { Int($0) }
            let names = values.filter { Int($0) == nil }
            guard !values.isEmpty, words.count - values.count <= 1, numbers.count <= 1, names.count <= 1,
                  names.first.map({ !["auto", "inherit", "initial", "unset", "revert", "revert-layer"].contains($0.lowercased()) }) != false,
                  numbers.first != 0 else { self = .auto; return }
            // The outer explicit line can be one greater than the maximum track count.
            let limit = 2 * EBookGridLayout.trackLimit + 1
            let number = numbers.first.map { max(-limit, min(limit, $0)) }
            let name = names.first.map(String.init)
            if spans, number.map({ $0 > 0 }) != false {
                self = .span(number ?? 1, name)
            } else if !spans, let name {
                self = .named(name, number)
            } else if !spans, let number {
                self = .index(number)
            } else { self = .auto }
        }

        /**
         * @brief 将确定型网格线声明（`.index` 或 `.named`）解析为零基网格线索引。
         *
         * @param names 命名网格线映射表。
         * @param explicit 显式轨道总数。
         * @param start 当前解析的是否为起始边（用于查找 `<area>-start` / `<area>-end` 隐式线名）。
         * @return 零基网格线索引；若为 `.auto` 或 `.span` 则返回 `nil`。
         */
        func resolve(in names: [String: [Int]], explicit: Int, start: Bool) -> Int? {
            switch self {
            case .index(let number): return number > 0 ? number - 1 : explicit + 1 + number
            case .named(let name, let ordinal):
                if ordinal == nil, let edge = names[name + (start ? "-start" : "-end")]?.first { return edge }
                let matches = names[name] ?? []
                let index = ordinal ?? 1
                if index > 0 {
                    return index <= matches.count ? matches[index - 1] : explicit + index - matches.count
                }
                return -index <= matches.count ? matches[matches.count + index] : index + matches.count
            default: return nil
            }
        }

        /**
         * @brief 从已知锚点网格线出发，按 `.span` 声明计算另一侧边界线的零基索引。
         *
         * @param anchor 已知的锚点网格线索引。
         * @param towardStart 是否向起点方向（索引递减方向）搜索。
         * @param names 命名网格线映射表。
         * @param explicit 显式轨道总数。
         * @return 目标边界线索引；若当前声明并非 `.span` 则返回 `nil`。
         */
        func spannedLine(from anchor: Int, towardStart: Bool, in names: [String: [Int]], explicit: Int) -> Int? {
            guard case .span(let count, let name) = self else { return nil }
            guard let name else { return anchor + (towardStart ? -count : count) }
            let candidates = names[name] ?? []
            if towardStart {
                let matches = candidates.prefix { $0 < anchor }
                if count <= matches.count { return matches[matches.count - count] }
                return min(anchor, 0) - (count - matches.count)
            }
            let matches = candidates.drop { $0 <= anchor }
            if count <= matches.count { return matches[matches.startIndex + count - 1] }
            return max(anchor, explicit) + (count - matches.count)
        }

        /// @brief 当网格项两端均未定锚时用于自动放置的跨度值（命名 span 按 1 条轨道计）。
        var autoSpan: Int? {
            if case .span(let count, let name) = self { return name == nil ? count : 1 }
            return nil
        }
    }

    /**
     * @brief 网格项在单个轴上的解析放置约束（确定起点或仅指定跨度）。
     */
    struct AxisPlacement {
        /// @brief 已确定的起始轨道零基索引；需自动放置时为 `nil`。
        var start: Int?
        /// @brief 跨越的轨道数量，默认为 `1`。
        var count = 1

        /**
         * @brief 根据单轴的起止网格线声明构造轴向放置约束。
         *
         * @param first 起始边界线声明。
         * @param last 结束边界线声明。
         * @param explicit 该轴显式轨道数量。
         * @param names 该轴命名网格线映射表。
         */
        init(_ first: Line, _ last: Line, explicit: Int, names: [String: [Int]]) {
            let lines = Self.lines(first, last, explicit: explicit, names: names)
            if let a = lines.start, let b = lines.end {
                start = a
                count = b - a
            } else if let a = lines.start {
                start = a
            } else if let b = lines.end {
                start = b - 1
            } else { count = first.autoSpan ?? last.autoSpan ?? 1 }
        }

        /**
         * @brief 解析起止网格线声明对应的零基网格线索引对。
         *
         * @param first 起始边界线声明。
         * @param last 结束边界线声明。
         * @param explicit 该轴显式轨道数量。
         * @param names 该轴命名网格线映射表。
         * @return 包含解析后起点线 `start` 与终点线 `end` 的元组。
         */
        static func lines(_ first: Line, _ last: Line, explicit: Int, names: [String: [Int]]) -> (start: Int?, end: Int?) {
            let a = first.resolve(in: names, explicit: explicit, start: true)
            let b = last.resolve(in: names, explicit: explicit, start: false)
            if let a, let b {
                // Equal explicit boundaries still cover the adjacent track, as in existing book layouts.
                return (min(a, b), a == b ? a + 1 : max(a, b))
            }
            if let a { return (a, last.spannedLine(from: a, towardStart: false, in: names, explicit: explicit)) }
            if let b { return (first.spannedLine(from: b, towardStart: true, in: names, explicit: explicit), b) }
            return (nil, nil)
        }
    }

    /**
     * @brief 参与网格放置算法的单个网格项描述。
     */
    struct Item {
        /// @brief 列轴（行内轴）上的放置约束。
        var columns: AxisPlacement
        /// @brief 行轴（块轴）上的放置约束。
        var rows: AxisPlacement
    }

    /**
     * @brief 表示网格中被占据的二维矩形轨道区域。
     */
    struct Area {
        /// @brief 占据的列索引范围。
        var columns: Range<Int>
        /// @brief 占据的行索引范围。
        var rows: Range<Int>

        /// @brief 交换行、列范围后的转置区域（用于列优先自动流转算法）。
        var transpose: Area { Area(columns: rows, rows: columns) }
    }

    /**
     * @brief 解析自 `grid-template-areas` 的命名区域模板。
     */
    struct Template {
        /// @brief 模板定义的显式列数；无效模板时为 `0`。
        let columns: Int
        /// @brief 模板定义的显式行数；无效模板时为 `0`。
        let rows: Int
        /// @brief 区域名称到其对应矩形轨道范围的映射。
        let areas: [String: Area]

        /**
         * @brief 解析 `grid-template-areas` 字符串并校验各命名区域是否为合法矩形。
         *
         * @param value `grid-template-areas` 声明值。
         */
        init(_ value: String?) {
            let labels = EBookCSS.words(in: (value ?? "")[...]).map { word -> [String] in
                guard let quote = word.first, (quote == "\"" || quote == "'"), word.last == quote else { return [] }
                return word.dropFirst().dropLast().split(whereSeparator: \.isWhitespace).map(String.init)
            }
            let count = labels.first?.count ?? 0
            guard count > 0, count <= trackLimit, labels.count <= trackLimit,
                  labels.allSatisfy({ $0.count == count }) else {
                columns = 0
                rows = 0
                areas = [:]
                return
            }
            var byName: [String: Area] = [:]
            var totals: [String: Int] = [:]
            for (row, names) in labels.enumerated() {
                for (column, name) in names.enumerated() where !name.allSatisfy({ $0 == "." }) {
                    let old = byName[name]
                    byName[name] = Area(columns: min(column, old?.columns.lowerBound ?? column)..<max(column + 1, old?.columns.upperBound ?? 0),
                                        rows: min(row, old?.rows.lowerBound ?? row)..<max(row + 1, old?.rows.upperBound ?? 0))
                    totals[name, default: 0] += 1
                }
            }
            let valid = byName.allSatisfy { totals[$0.key] == $0.value.columns.count * $0.value.rows.count }
            columns = valid ? count : 0
            rows = valid ? labels.count : 0
            areas = valid ? byName : [:]
        }

        /**
         * @brief 将模板中各命名区域的 `<name>-start` 与 `<name>-end` 隐式线名合并到既有线名表中。
         *
         * @param lines 既有的显式命名网格线映射表。
         * @param inColumns 为 `true` 时导出列方向边界线，为 `false` 时导出行方向边界线。
         * @return 合并后的命名网格线映射表（各线索引有序去重）。
         */
        func addingLines(to lines: [String: [Int]], inColumns: Bool) -> [String: [Int]] {
            var result = lines
            for (name, area) in areas {
                let range = inColumns ? area.columns : area.rows
                for (edge, index) in [("-start", range.lowerBound), ("-end", range.upperBound)] {
                    result[name + edge] = Set(result[name + edge, default: []] + [index]).sorted()
                }
            }
            return result
        }
    }

    /**
     * @brief 网格项放置算法的最终结果，包含各子项区域以及扩展后的隐式总轨道范围。
     */
    struct Placement {
        /// @brief 与输入网格项一一对应的放置区域列表。
        var areas: [Area]
        /// @brief 包含隐式轨道在内的完整列索引范围（起点可为负值）。
        var columns: Range<Int>
        /// @brief 包含隐式轨道在内的完整行索引范围（起点可为负值）。
        var rows: Range<Int>
    }

    /**
     * @brief 按 CSS Grid 放置规范将全部网格项排入显式与隐式轨道网格中。
     *
     * 依次放置双轴确定项、单轴确定行（或列）项以及完全自动流转项，支持 `row`/`column` 方向与 `dense` 紧凑回填。
     *
     * @param items 待放置的网格项列表。
     * @param columns 显式列数。
     * @param rows 显式行数。
     * @param flow `grid-auto-flow` 声明值（如 `"row"`、`"column dense"`）。
     * @return 放置结果；当所需轨道超出 `trackLimit` 限制时返回 `nil`。
     * @throws 当任务被取消时抛出 `CancellationError`。
     */
    static func place(_ items: [Item], columns: Int, rows: Int, flow: String?) throws -> Placement? {
        let keywords = (flow ?? "").split(whereSeparator: \.isWhitespace)
        let byColumn = keywords.contains("column")
        let dense = keywords.contains("dense")
        let pairs = byColumn ? items.map { Item(columns: $0.rows, rows: $0.columns) } : items
        let explicitColumns = byColumn ? rows : columns
        let explicitRows = byColumn ? columns : rows
        let firstColumn = min(0, pairs.compactMap(\.columns.start).min() ?? 0)
        let firstRow = min(0, pairs.compactMap(\.rows.start).min() ?? 0)
        var endColumn = max(explicitColumns, firstColumn + (pairs.map(\.columns.count).max() ?? 0))
        let lastColumn = firstColumn + trackLimit
        let lastRow = firstRow + trackLimit
        for item in pairs {
            if let column = item.columns.start { endColumn = max(endColumn, column + item.columns.count) }
        }
        guard endColumn <= lastColumn, explicitRows <= lastRow else { return nil }
        var endRow = max(firstRow, explicitRows)
        var occupied = [Bool](repeating: false, count: trackLimit * trackLimit)
        var result = [Area?](repeating: nil, count: pairs.count)

        func fits(column: Int, row: Int, columns: Int, rows: Int) -> Bool {
            guard column + columns <= lastColumn, row + rows <= lastRow else { return false }
            return (row..<row + rows).allSatisfy { r in
                let offset = (r - firstRow) * trackLimit - firstColumn
                return (column..<column + columns).allSatisfy { !occupied[offset + $0] }
            }
        }

        func put(_ index: Int, column: Int, row: Int) {
            let item = pairs[index]
            let area = Area(columns: column..<column + item.columns.count, rows: row..<row + item.rows.count)
            for r in area.rows {
                let offset = (r - firstRow) * trackLimit - firstColumn
                for c in area.columns { occupied[offset + c] = true }
            }
            result[index] = area
            endRow = max(endRow, area.rows.upperBound)
        }

        for (index, item) in pairs.enumerated() {
            guard let column = item.columns.start, let row = item.rows.start else { continue }
            guard row + item.rows.count <= lastRow else { return nil }
            put(index, column: column, row: row)
        }
        var rowCursors: [Int: Int] = [:]
        for (index, item) in pairs.enumerated() where result[index] == nil {
            try Task.checkCancellation()
            guard let row = item.rows.start else { continue }
            guard row + item.rows.count <= lastRow else { return nil }
            var column = dense ? firstColumn : rowCursors[row, default: firstColumn]
            while column + item.columns.count <= lastColumn,
                  !fits(column: column, row: row, columns: item.columns.count, rows: item.rows.count) { column += 1 }
            endColumn = max(endColumn, column + item.columns.count)
            guard endColumn <= lastColumn else { return nil }
            put(index, column: column, row: row)
            rowCursors[row] = column + item.columns.count
        }
        var cursor = (column: firstColumn, row: firstRow)
        for (index, item) in pairs.enumerated() where result[index] == nil {
            try Task.checkCancellation()
            var (column, row) = dense ? (firstColumn, firstRow) : cursor
            if let fixedColumn = item.columns.start {
                if fixedColumn < column { row += 1 }
                column = fixedColumn
                while row + item.rows.count <= lastRow,
                      !fits(column: column, row: row, columns: item.columns.count, rows: item.rows.count) { row += 1 }
            } else {
                while row + item.rows.count <= lastRow {
                    if column + item.columns.count > endColumn { row += 1; column = firstColumn }
                    else if fits(column: column, row: row, columns: item.columns.count, rows: item.rows.count) { break }
                    else { column += 1 }
                }
            }
            guard row + item.rows.count <= lastRow else { return nil }
            put(index, column: column, row: row)
            cursor = (column, row)
        }
        let placed = result.compactMap { $0 }
        return byColumn ? Placement(areas: placed.map(\.transpose), columns: firstRow..<endRow, rows: firstColumn..<endColumn)
            : Placement(areas: placed, columns: firstColumn..<endColumn, rows: firstRow..<endRow)
    }

    /**
     * @brief 单个网格项对所跨轨道集合产生的固有尺寸贡献。
     */
    struct Contribution {
        /// @brief 网格项跨越的轨道索引范围。
        var span: Range<Int>
        /// @brief 最小内容尺寸贡献（`min-content`）。
        var minimum: CGFloat
        /// @brief 首选最大内容尺寸贡献（`max-content`）。
        var preferred: CGFloat
    }

    /**
     * @brief 单个维度轨道尺寸求解后的坐标布局结果。
     */
    struct Axis {
        /// @brief 各轨道起点相对于容器内容区起点的偏移数组。
        var offsets: [CGFloat]
        /// @brief 各轨道最终计算得到的尺寸数组。
        var sizes: [CGFloat]
        /// @brief 轨道索引偏移基址（对应 `offsets[0]` 的网格轨道编号，可为负值）。
        var start: Int
        /// @brief 该轴最终总跨度（包含轨道尺寸与沟槽间距，或等于指定可用空间）。
        var extent: CGFloat

        /**
         * @brief 计算连续轨道范围在该轴上的起始坐标与总跨度。
         *
         * @param range 网格轨道索引范围。
         * @return 包含起点偏移 `origin` 与总尺寸 `size` 的元组。
         */
        func bounds(_ range: Range<Int>) -> (origin: CGFloat, size: CGFloat) {
            let first = range.lowerBound - start
            let last = range.upperBound - start - 1
            return (offsets[first], offsets[last] + sizes[last] - offsets[first])
        }

        /**
         * @brief 为绝对定位子项计算由网格线或容器内边距框界定的包含块单轴范围。
         *
         * @param first 起始网格线声明。
         * @param last 结束网格线声明。
         * @param explicit 该轴显式轨道数量。
         * @param names 该轴命名网格线映射表。
         * @param paddingEdges 未指定网格线时回退使用的容器内边距框起止坐标。
         * @return 包含起点偏移 `origin` 与非负跨度 `size` 的元组。
         */
        func positionedBounds(_ first: Line, _ last: Line, explicit: Int, names: [String: [Int]],
                              paddingEdges: ClosedRange<CGFloat>) -> (origin: CGFloat, size: CGFloat) {
            let lines = AxisPlacement.lines(first, last, explicit: explicit, names: names)
            func edge(_ line: Int?, leading: Bool) -> CGFloat? {
                guard let line else { return nil }
                let index = line - start
                guard (0...sizes.count).contains(index) else { return nil }
                // Across a gutter, the start edge belongs to the following track and the end edge to the previous track.
                if index == 0 { return offsets.first ?? 0 }
                if leading, index < offsets.count { return offsets[index] }
                return offsets[index - 1] + sizes[index - 1]
            }
            let a = edge(lines.start, leading: true) ?? paddingEdges.lowerBound
            let b = edge(lines.end, leading: false) ?? paddingEdges.upperBound
            return (a, max(0, b - a))
        }
    }

    /**
     * @brief 求解网格单个维度上所有轨道的最终尺寸与坐标偏移。
     *
     * 依次处理 `auto-fit` 空轨道折叠、固有内容尺寸增长、剩余空间扩展、弹性 `fr` 权重分配
     * 以及轨道内容对齐（`justify-content`/`align-content`）。
     *
     * @param range 该轴需要求解的完整轨道索引范围（含隐式轨道）。
     * @param explicit 显式轨道模板列表。
     * @param explicitCount 显式轨道总数（包含仅由 `grid-template-areas` 引入的轨道）。
     * @param automatic 隐式自动轨道模板列表（`grid-auto-columns`/`grid-auto-rows`）。
     * @param gap 相邻有效轨道之间的基础间距。
     * @param available 容器在该轴上的可用尺寸；为 `nil` 时按固有尺寸确定。
     * @param alignment 轨道在容器中的对齐分布关键字。
     * @param contributions 各网格项对该轴产生的尺寸贡献列表。
     * @param autoFit 可选的 `repeat(auto-fit, ...)` 轨道索引范围，默认为 `nil`。
     * @param minimumContent 是否仅按最小内容尺寸求解（用于外部最小宽度测算），默认为 `false`。
     * @return 求解完成的 `Axis` 坐标与尺寸结果。
     */
    static func size(_ range: Range<Int>, explicit: [Track], explicitCount: Int, automatic: [Track], gap: CGFloat,
                     available: CGFloat?, alignment: String?, contributions: [Contribution],
                     autoFit: Range<Int>? = nil, minimumContent: Bool = false) -> Axis {
        // Auto-fit preserves every explicit line. Only the sizes and adjoining gutters collapse.
        var unused = Set(autoFit ?? 0..<0)
        if let autoFit {
            for item in contributions where item.span.overlaps(autoFit) {
                unused.subtract(item.span.clamped(to: autoFit))
            }
        }
        let collapsed = range.map { unused.contains($0) }
        let activeCount = collapsed.count { !$0 }
        let trackGap = gap * CGFloat(max(0, activeCount - 1))
        let tracks = range.map { index -> Track in
            if unused.contains(index) { return .collapsed }
            if explicit.indices.contains(index) { return explicit[index] }
            if (0..<explicitCount).contains(index) || automatic.isEmpty { return Track() }
            let position = index < 0 ? (index % automatic.count + automatic.count) % automatic.count : (index - explicitCount) % automatic.count
            return automatic[position]
        }
        let sorted = contributions.sorted { $0.span.count < $1.span.count }
        var bases = tracks.map { track -> CGFloat in
            if case .fixed(let value) = track.minimum { return value }
            return 0
        }

        func grow(_ values: inout [CGFloat], for item: Contribution, preferred: Bool) {
            let indices = item.span.map { $0 - range.lowerBound }
            let requested = indices.reduce(0.0) { amount, index in
                switch preferred ? tracks[index].maximum : tracks[index].minimum {
                case .maxContent: return max(amount, item.preferred)
                case .minContent: return max(amount, item.minimum)
                case .auto: return max(amount, preferred ? item.preferred : item.minimum)
                case .flex: return max(amount, available == nil ? item.preferred : 0)
                case .fixed: return amount
                }
            }
            var candidates = indices.filter { index in
                switch preferred ? tracks[index].maximum : tracks[index].minimum {
                case .fixed: return false
                case .flex: return available == nil
                default: return true
                }
            }
            let gaps = gap * CGFloat(max(0, indices.count { !collapsed[$0] } - 1))
            var missing = requested - gaps - indices.reduce(0) { $0 + values[$1] }
            while missing > 0.001, !candidates.isEmpty {
                let share = missing / CGFloat(candidates.count)
                var open: [Int] = []
                for index in candidates {
                    let limit: CGFloat
                    if case .fixed(let max) = tracks[index].maximum { limit = max }
                    else if preferred, let cap = tracks[index].fitContentLimit { limit = cap }
                    else { limit = .infinity }
                    let increase = min(share, max(0, limit - values[index]))
                    values[index] += increase
                    missing -= increase
                    if values[index] < limit { open.append(index) }
                }
                candidates = open
            }
        }

        for item in sorted { grow(&bases, for: item, preferred: false) }
        var preferred = bases
        if !minimumContent {
            for index in tracks.indices {
                if case .fixed(let limit) = tracks[index].maximum { preferred[index] = max(preferred[index], limit) }
            }
            for item in sorted { grow(&preferred, for: item, preferred: true) }
        }
        var sizes = bases
        if !minimumContent, let available {
            var extra = max(0, available - trackGap - sizes.reduce(0, +))
            var grows = sizes.indices.filter { preferred[$0] > sizes[$0] }
            while extra > 0.001, !grows.isEmpty {
                let share = extra / CGFloat(grows.count)
                for index in grows {
                    let addition = min(share, preferred[index] - sizes[index])
                    sizes[index] += addition
                    extra -= addition
                }
                grows.removeAll { preferred[$0] <= sizes[$0] }
            }
            let weights = tracks.map { track -> CGFloat in
                if case .flex(let weight) = track.maximum { return weight }
                return 0
            }
            var flexible = Set(weights.indices.filter { weights[$0] > 0 })
            var leftover = extra + flexible.reduce(0) { $0 + sizes[$1] }
            while !flexible.isEmpty {
                let fraction = leftover / max(1, flexible.reduce(0) { $0 + weights[$1] })
                let frozen = flexible.filter { sizes[$0] > weights[$0] * fraction }
                if frozen.isEmpty {
                    for index in flexible { sizes[index] = weights[index] * fraction }
                    break
                }
                for index in frozen { leftover -= sizes[index] }
                flexible.subtract(frozen)
            }
        } else if !minimumContent {
            sizes = preferred
            var fraction: CGFloat = 0
            for index in tracks.indices {
                if case .flex(let weight) = tracks[index].maximum, weight > 0 {
                    fraction = max(fraction, sizes[index] / weight)
                }
            }
            for index in tracks.indices {
                if case .flex(let weight) = tracks[index].maximum { sizes[index] = max(sizes[index], fraction * weight) }
            }
        }
        let size = sizes.reduce(0, +) + trackGap
        let free = activeCount > 0 ? max(0, (available ?? size) - size) : 0
        var origin: CGFloat = 0
        var gutter = gap
        switch alignment ?? "normal" {
        case "normal", "stretch":
            let stretch = tracks.indices.filter { if case .auto = tracks[$0].maximum { return true }; return false }
            if !stretch.isEmpty {
                for index in stretch { sizes[index] += free / CGFloat(stretch.count) }
            }
        case "end", "flex-end": origin = free
        case "center": origin = free / 2
        case "space-between":
            if activeCount > 1 { gutter += free / CGFloat(activeCount - 1) }
        case "space-around":
            if activeCount > 0 {
                origin = free / CGFloat(activeCount) / 2
                gutter += origin * 2
            }
        case "space-evenly":
            origin = free / CGFloat(activeCount + 1)
            gutter += origin
        default: break
        }
        var offsets: [CGFloat] = []
        var seenTrack = false
        for index in sizes.indices {
            if !collapsed[index] {
                if seenTrack { origin += gutter }
                seenTrack = true
            }
            offsets.append(origin)
            origin += sizes[index]
        }
        return Axis(offsets: offsets, sizes: sizes, start: range.lowerBound, extent: available ?? size)
    }
}
