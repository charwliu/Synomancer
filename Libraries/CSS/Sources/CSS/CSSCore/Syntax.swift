/**
 * @file Syntax.swift
 * @brief CSS 核心词法工具、自定义属性（CSS 变量）求解器以及分隔符与块边界扫描实现。
 */

import Foundation

/**
 * @brief 提供 CSS 词法扫描、自定义属性求值及分隔边界匹配功能的命名空间。
 */
@_spi(Parsing) public enum CSSSyntax {
    /// @brief CSS 自定义属性名到属性值的字典类型别名。
    private typealias Variables = [String: String]

    /**
     * @brief 计算元素在合并本地与继承自定义属性后的最终变量表（异常时回退为父级变量表）。
     *
     * @param local 当前元素本地声明的自定义属性字典。
     * @param parent 从父元素继承的自定义属性字典。
     * @return 求值完成后的自定义属性字典；若超出预算或任务取消则返回 `parent`。
     */
    public static func variables(_ local: [String: String], inheriting parent: [String: String]) -> [String: String] {
        (try? checkedVariables(local, inheriting: parent)) ?? parent
    }

    /**
     * @brief 计算元素最终自定义属性表，并在超出字节预算或任务取消时抛出错误。
     *
     * @param local 当前元素本地声明的自定义属性字典。
     * @param parent 从父元素继承的自定义属性字典。
     * @return 合并并展开所有合法自定义属性后的结果字典。
     * @throws CSSError.limitExceeded 当变量展开累计结果超出 UTF-8 字节预算时抛出。
     * @throws CancellationError 当当前并发任务被取消时抛出。
     */
    static func checkedVariables(_ local: [String: String], inheriting parent: [String: String]) throws -> [String: String] {
        if local.isEmpty { return parent }
        let resolver = VariableResolver(declarations: local, inherited: parent)
        let result = resolver.values()
        try Task.checkCancellation()
        guard resolver.remaining >= 0 else { throw CSSError.limitExceeded }
        return result
    }

    /**
     * @brief 判断属性名是否为合法的 CSS 自定义属性（以 `--` 开头且后续均为标识符字符）。
     *
     * @param name 属性名。
     * @return 合法自定义属性返回 `true`。
     */
    public static func isCustomProperty(_ name: String) -> Bool {
        name.hasPrefix("--") && name.count > 2 && name.allSatisfy(isIdentifierCharacter)
    }

    /**
     * @brief 判断字符是否可出现在 CSS 标识符中（字母、数字、`-` 或 `_`）。
     *
     * @param character 待检测字符。
     * @return 合法标识符字符返回 `true`。
     */
    public static func isIdentifierCharacter(_ character: Character) -> Bool {
        character.isLetter || character.isNumber || character == "-" || character == "_"
    }

    /**
     * @brief 快速检测属性值字符串中是否可能包含 `var(` 引用（大小写不敏感）。
     *
     * @param value 属性值字符串。
     * @return 包含 `var(` 时返回 `true`。
     */
    public static func mayUseVariables(_ value: String) -> Bool {
        value.range(of: "var(", options: .caseInsensitive) != nil
    }

    /**
     * @brief 描述属性值中单次顶层 `var(--name[, fallback])` 函数调用的位置与参数。
     */
    private struct VariableCall {
        /// @brief 整个 `var(...)` 在原字符串中的范围。
        let range: Range<String.Index>
        /// @brief 被引用的自定义属性名称。
        let name: String
        /// @brief 可选的逗号后回退值子串。
        let fallback: Substring?
    }

    /**
     * @brief 扫描属性值子串并提取全部顶层 `var(...)` 调用，自动跳过字符串字面量与 `url(...)`。
     *
     * @param source 待扫描的属性值子串。
     * @return 提取出的 `VariableCall` 列表；括号未闭合、变量名非法或调用数达上限（1024）时返回 `nil`。
     */
    private static func variableCalls(in source: Substring) -> [VariableCall]? {
        var result: [VariableCall] = []
        var index = source.startIndex
        var quote: Character?
        var escaped = false
        while index < source.endIndex {
            let start = index
            let character = source[index]
            source.formIndex(after: &index)
            if escaped { escaped = false; continue }
            if character == "\\" { escaped = true; continue }
            if let active = quote {
                if character == active { quote = nil }
                continue
            }
            if character == "'" || character == "\"" { quote = character; continue }
            guard character == "v" || character == "V" || character == "u" || character == "U",
                  start == source.startIndex || !isIdentifierCharacter(source[source.index(before: start)]) else { continue }
            let prefix = source[start...].prefix(4).lowercased()
            guard prefix == "var(" || prefix == "url(",
                  let body = source.index(start, offsetBy: 4, limitedBy: source.endIndex) else { continue }
            guard let end = endOfFunction(source[body...]) else { return nil }
            index = source.index(after: end)
            if prefix == "url(" { continue }
            let argument = source[body..<end]
            let comma = boundaries(in: argument, for: [","]).first(where: { _ in true })
            let name = argument[..<(comma ?? argument.endIndex)].trimmingCharacters(in: .whitespacesAndNewlines)
            guard isCustomProperty(name), result.count < 1024 else { return nil }
            result.append(VariableCall(range: start..<index, name: name, fallback: comma.map { argument[argument.index(after: $0)...] }))
        }
        return result
    }

    /**
     * @brief 查找函数参数体中与起始 `(` 匹配的右括号 `)` 索引（忽略引号及转义字符）。
     *
     * @param source 紧跟在左括号 `(` 之后的子串。
     * @return 匹配的右括号 `)` 索引；未找到时返回 `nil`。
     */
    public static func endOfFunction(_ source: Substring) -> String.Index? {
        var depth = 1
        var quote: Character?
        var escaped = false
        for index in source.indices {
            let character = source[index]
            if escaped { escaped = false; continue }
            if character == "\\" { escaped = true; continue }
            if let active = quote {
                if character == active { quote = nil }
            } else if character == "\"" || character == "'" {
                quote = character
            } else if character == "(" { depth += 1 }
            else if character == ")" {
                depth -= 1
                if depth == 0 { return index }
            }
        }
        return nil
    }

    /// @brief 单次变量展开结果的 UTF-8 字节长度上限（64 KiB），防止指数级展开攻击。
    private static let variableLengthLimit = 64 * 1024
    /// @brief 嵌套 `var()` 展开与回退的最大递归深度上限（64 层）。
    private static let variableDepthLimit = 64

    /**
     * @brief 递归展开属性值中的所有 `var()` 引用，并在缺失时尝试展开回退表达式。
     *
     * @param value 待展开的原始属性值。
     * @param depth 当前递归深度。
     * @param lookup 按变量名查找已解析值的闭包。
     * @return 展开并去除首尾空白后的字符串；超出深度/长度限制或任一引用无有效值且无有效回退时返回 `nil`。
     */
    public static func expandVariables(_ value: String, depth: Int = 0, lookup: (String) -> String?) -> String? {
        guard depth < variableDepthLimit, value.utf8.count <= variableLengthLimit,
              let calls = variableCalls(in: value[...]) else { return nil }
        if calls.isEmpty { return value }
        var output = ""
        var length = 0
        var cursor = value.startIndex
        for call in calls {
            let literal = value[cursor..<call.range.lowerBound]
            guard let replacement = lookup(call.name) ?? call.fallback.flatMap({
                expandVariables(String($0), depth: depth + 1, lookup: lookup)
            }) else { return nil }
            length += literal.utf8.count + replacement.utf8.count + 2
            guard length <= variableLengthLimit else { return nil }
            output += literal
            // Substitution operates on tokens. Keep adjacent literals from becoming new dimensions or identifiers.
            output += " " + replacement + " "
            cursor = call.range.upperBound
        }
        let tail = value[cursor...]
        guard length + tail.utf8.count <= variableLengthLimit else { return nil }
        output += tail
        return output.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /**
     * @brief 单个元素范围内 CSS 自定义属性的依赖环检测与求值求解器。
     */
    private final class VariableResolver {
        /// @brief 当前元素本地声明的自定义属性表。
        private let declarations: Variables
        /// @brief 从父元素或 `<use>` 宿主继承的自定义属性表。
        private let inherited: Variables
        /// @brief 已完成求值的自定义属性缓存。
        private var complete: Variables = [:]
        /// @brief 当前元素全部自定义属性展开结果的剩余 UTF-8 字节预算（初始 2 MiB）。
        var remaining = 2_097_152
        /// @brief 因环路、深度超限或求值失败而被标记为无效的变量名集合。
        private var invalid = Set<String>()

        /**
         * @brief 使用本地声明与继承变量初始化求解器。
         *
         * @param declarations 当前元素本地声明的 `--*` 变量。
         * @param inherited 继承的 `--*` 变量。
         */
        init(declarations: Variables, inherited: Variables) {
            self.declarations = declarations
            self.inherited = inherited
        }

        /**
         * @brief 递归提取变量值及其回退表达式中引用的全部自定义属性名。
         *
         * @param value 变量声明值子串。
         * @param depth 当前递归深度。
         * @return 依赖的自定义属性名列表。
         */
        private func dependencies(_ value: Substring, depth: Int = 0) -> [String] {
            guard depth < variableDepthLimit, value.utf8.count <= variableLengthLimit,
                  let calls = variableCalls(in: value) else { return [] }
            return calls.flatMap { call in [call.name] + (call.fallback.map { dependencies($0, depth: depth + 1) } ?? []) }
        }

        /**
         * @brief 执行有向依赖图环检测并计算元素最终全部自定义属性的值。
         *
         * @return 合并继承与本地求值结果后的变量字典（无效变量会被移除）。
         */
        func values() -> Variables {
            var stack: [String] = []
            var positions: [String: Int] = [:]
            var visited = Set<String>()
            func detectCycles(_ name: String) {
                if let position = positions[name] {
                    invalid.formUnion(stack[position...])
                    return
                }
                guard let value = declarations[name], visited.insert(name).inserted else { return }
                guard stack.count < variableDepthLimit else { invalid.insert(name); return }
                positions[name] = stack.count
                stack.append(name)
                for dependency in dependencies(value[...]) { detectCycles(dependency) }
                stack.removeLast()
                positions.removeValue(forKey: name)
            }
            let names = declarations.keys.sorted()
            for name in names where !Task.isCancelled { detectCycles(name) }
            var result = inherited
            for name in names {
                if Task.isCancelled || remaining < 0 { break }
                result[name] = value(for: name, depth: 0)
            }
            return result
        }

        /**
         * @brief 按需递归求值单个自定义属性并缓存结果（支持 `initial`/`inherit`/`unset`/`revert`）。
         *
         * @param name 自定义属性名。
         * @param depth 当前递归深度。
         * @return 计算得到的字符串值；无效或为 `initial` 时返回 `nil`。
         */
        private func value(for name: String, depth: Int) -> String? {
            if let value = complete[name] { return value }
            guard !invalid.contains(name), depth < variableDepthLimit else { return nil }
            guard let raw = declarations[name] else { return inherited[name] }
            let value: String?
            switch raw.lowercased() {
            case "initial": value = nil
            case "inherit", "unset", "revert", "revert-layer": value = inherited[name]
            default:
                value = expandVariables(raw, depth: depth) { [self] in self.value(for: $0, depth: depth + 1) }
            }
            if let value {
                remaining -= value.utf8.count
                guard remaining >= 0 else { return nil }
                complete[name] = value
            } else { invalid.insert(name) }
            return value
        }
    }

    /**
     * @brief 解析 CSS 单引号或双引号字符串字面量，处理换行续行与十六进制 Unicode 转义序列。
     *
     * @param value 以引号开头的 CSS 子串。
     * @return 元组 `(decoded, rest)`，分别为解码后的字符串内容与闭合引号后的剩余文本；格式非法时返回 `nil`。
     */
    public static func quotedCSSString(_ value: Substring) -> (String, String)? {
        quotedSlice(value).map { ($0.0, String($0.1)) }
    }

    /**
     * @brief 解析 CSS 单引号或双引号字符串字面量，并保留调用方原始索引的剩余子串切片。
     *
     * @param value 以引号开头的 CSS 子串。
     * @return 元组 `(decoded, rest)`，分别为解码后的字符串内容与共享原索引空间的剩余 `Substring`；格式非法时返回 `nil`。
     * @note 保留原始 `Substring` 索引，便于调用方直接对已消费的词元进行切片或计算偏移。
     */
    static func quotedSlice(_ value: Substring) -> (String, Substring)? {
        guard let quote = value.unicodeScalars.first, quote == "\"" || quote == "'" else { return nil }
        var rest = value.unicodeScalars.dropFirst()
        var data = String.UnicodeScalarView()
        let newlines: Set<Unicode.Scalar> = ["\n", "\r", "\u{c}"]
        while let scalar = rest.popFirst() {
            if scalar == quote { return (String(data), value[rest.startIndex...]) }
            if newlines.contains(scalar) { return nil }
            guard scalar == "\\" else {
                data.append(scalar)
                continue
            }
            guard let escaped = rest.first else { return nil }
            if newlines.contains(escaped) {
                rest.removeFirst()
                if escaped == "\r", rest.first == "\n" { rest.removeFirst() }
                continue
            }
            let hex = rest.prefix(6).prefix(while: { "0123456789abcdefABCDEF".unicodeScalars.contains($0) })
            if hex.isEmpty {
                data.append(rest.removeFirst())
            } else {
                rest.removeFirst(hex.count)
                guard let codePoint = UInt32(String(hex), radix: 16), codePoint != 0,
                      let decoded = Unicode.Scalar(codePoint) else { return nil }
                if let next = rest.first, next == " " || next == "\t" || newlines.contains(next) {
                    rest.removeFirst()
                    if next == "\r", rest.first == "\n" { rest.removeFirst() }
                }
                data.append(decoded)
            }
        }
        return nil
    }

    /**
     * @brief 按顶层分隔符拆分 CSS 子串，自动忽略引号、转义、圆括号（及可选方括号）内部的分隔符。
     *
     * @param source 待拆分的 CSS 子串。
     * @param separator 顶层分隔字符（如 `,`、`;`、`:`）。
     * @param skippingBrackets 是否跳过方括号 `[...]` 内部内容，默认为 `false`。
     * @return 拆分得到的子串数组。
     */
    public static func components(_ source: Substring, separatedBy separator: Character, skippingBrackets: Bool = false) -> [Substring] {
        var start = source.startIndex
        var components: [Substring] = []
        for index in boundaries(in: source, for: [separator], skippingBrackets: skippingBrackets) {
            components.append(source[start..<index])
            start = source.index(after: index)
        }
        components.append(source[start...])
        return components
    }

    /**
     * @brief 按顶层 CSS 空白字符拆分非空词元，自动保持引号与圆括号内的表达式完整。
     *
     * @param source 待拆分的 CSS 子串。
     * @return 拆分出的非空词元子串数组。
     */
    public static func words(in source: Substring) -> [Substring] {
        var start = source.startIndex
        var words: [Substring] = []
        for index in boundaries(in: source, for: [" ", "\t", "\r", "\n", "\r\n", "\u{000C}"]) {
            if start < index { words.append(source[start..<index]) }
            start = source.index(after: index)
        }
        if start < source.endIndex { words.append(source[start...]) }
        return words
    }

    /**
     * @brief 判断字符是否属于 CSS 语法定义的空白字符（空格、制表、换行、回车、换页）。
     *
     * @param character 待检测字符。
     * @return 为 CSS 空白字符时返回 `true`。
     */
    public static func isCSSWhitespace(_ character: Character) -> Bool {
        switch character {
        case " ", "\t", "\n", "\r", "\r\n", "\u{c}": return true
        default: return false
        }
    }

    /**
     * @brief 生成 CSS 子串中所有位于顶层（非引号、非转义、非圆括号及可选非方括号内）的分隔符索引序列。
     *
     * @param source 待扫描子串。
     * @param separators 目标分隔字符集合。
     * @param skippingBrackets 是否追踪方括号嵌套深度，默认为 `false`。
     * @return 满足条件的顶层字符索引懒序列。
     */
    public static func boundaries(in source: Substring, for separators: Set<Character>,
                                   skippingBrackets: Bool = false) -> some Sequence<String.Index> {
        var depth = 0
        var bracketDepth = 0
        var quote: Character?
        var cursor = source.startIndex
        return AnyIterator {
            while cursor < source.endIndex {
                let index = cursor
                let character = source[index]
                if character == "\\" {
                    _ = escape(source, at: &cursor)
                    continue
                }
                source.formIndex(after: &cursor)
                if let active = quote {
                    if character == active { quote = nil }
                } else if character == "\"" || character == "'" {
                    quote = character
                } else if character == "(" {
                    depth += 1
                } else if character == ")" {
                    depth = max(0, depth - 1)
                } else if skippingBrackets, character == "[" {
                    bracketDepth += 1
                } else if skippingBrackets, character == "]" {
                    bracketDepth = max(0, bracketDepth - 1)
                } else if depth == 0, bracketDepth == 0, separators.contains(character) {
                    return index
                }
            }
            return nil
        }
    }

    /**
     * @brief 查找规则块内与起始 `{` 匹配的闭合 `}` 索引（自动忽略引号、转义与嵌套 `{}`）。
     *
     * @param text 紧跟在开大括号 `{` 之后的子串。
     * @return 匹配的闭大括号 `}` 索引；块未闭合时返回 `nil`。
     */
    public static func endOfBlock(_ text: Substring) -> String.Index? {
        var depth = 1
        var quote: Character?
        var escaped = false
        for index in text.indices {
            let character = text[index]
            if escaped { escaped = false; continue }
            if character == "\\" { escaped = true; continue }
            if let active = quote {
                if character == active { quote = nil }
            } else if character == "\"" || character == "'" {
                quote = character
            } else if character == "{" {
                depth += 1
            } else if character == "}" {
                depth -= 1
                if depth == 0 { return index }
            }
        }
        return nil
    }
}
