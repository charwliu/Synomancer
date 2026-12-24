/**
 * @file Declarations.swift
 * @brief CSS 注释剔除、转义解码、URL 地址解析与声明块解析扩展。
 */

import Foundation

/**
 * @brief 提供 CSS 注释清理、词法转义、地址与声明列表解析的内部扩展。
 */
@_spi(Parsing) extension CSSSyntax {
    /**
     * @brief 表示单条已解析的 CSS 声明（属性名、属性值、优先级标记及源码偏移）。
     */
    public struct Declaration: Sendable {
        /// @brief 规范化后的属性名（自定义属性保留大小写，标准属性转为小写）。
        public let name: String
        /// @brief 去除首尾空白与 `!important` 后的属性值文本。
        public let value: String
        /// @brief 声明是否标记为 `!important`。
        public let important: Bool
        /// @brief 声明起始位置在原始样式表中的 UTF-8 字节偏移量。
        let offset: Int
    }

    /**
     * @brief 移除 CSS 文本中位于字符串字面量外部的块注释，并以等量 ASCII 空格占位。
     *
     * @param text 原始 CSS 文本。
     * @return 清除注释且保持原有 UTF-8 字节偏移不变的字符串。
     * @note 位于单引号或双引号字符串内的注释起始标记不会被当作注释处理；未闭合注释会替换至文本末尾。
     */
    public static func withoutComments(_ text: String) -> String {
        guard text.contains("/*") else { return text }
        var bytes = Array(text.utf8)
        var quote: UInt8?
        var i = 0
        while i < bytes.count {
            let c = bytes[i]
            if c == 92 { i += 2; continue }
            if let active = quote {
                if c == active { quote = nil }
            } else if c == 34 || c == 39 {
                quote = c
            } else if c == 47, i + 1 < bytes.count, bytes[i+1] == 42 {
                let start = i
                i += 2
                while i + 1 < bytes.count && !(bytes[i] == 42 && bytes[i+1] == 47) { i += 1 }
                i = min(i + 2, bytes.count)
                for index in start..<i { bytes[index] = 32 }
                continue
            }
            i += 1
        }
        return String(decoding: bytes, as: UTF8.self)
    }

    /**
     * @brief 解码 CSS 反斜杠转义序列（支持 1 至 6 位十六进制码点或单字符转义）并推进游标。
     *
     * @param text 待解析的 CSS 子串，调用时 `i` 应指向反斜杠 `\`。
     * @param i 输入输出游标，返回时指向转义序列结束后的下一个位置。
     * @return 解码后的字符；若反斜杠位于末尾或紧跟换行符则返回 `nil`；零或非法码点返回替换字符 `U+FFFD`。
     */
    static func escape(_ text: Substring, at i: inout String.Index) -> Character? {
        text.formIndex(after: &i)
        guard i < text.endIndex, !text[i].isNewline else { return nil }
        let start = i
        while i < text.endIndex, text[i].isASCII, text[i].isHexDigit, text.distance(from: start, to: i) < 6 {
            text.formIndex(after: &i)
        }
        if i == start {
            defer { text.formIndex(after: &i) }
            return text[i]
        }
        let number = UInt32(text[start..<i], radix: 16) ?? 0
        if i < text.endIndex, isCSSWhitespace(text[i]) { text.formIndex(after: &i) }
        return number == 0 ? "�" : Character(Unicode.Scalar(number) ?? "�")
    }

    /**
     * @brief 从当前位置解析一个 CSS 标识符（支持转义序列与非 ASCII 字符，不允许以 ASCII 数字开头）。
     *
     * @param text 待解析的 CSS 子串。
     * @param i 输入输出游标，返回时推进至标识符末尾之后的位置。
     * @return 解码后的标识符字符串；若无有效字符或转义序列非法则返回 `nil`。
     */
    static func identifier(_ text: Substring, at i: inout String.Index) -> String? {
        var result = ""
        while i < text.endIndex {
            let ch = text[i]
            if ch == "\\" {
                guard let decoded = escape(text, at: &i) else { return nil }
                result.append(decoded)
            } else if isIdentifierCharacter(ch) || !ch.isASCII {
                if result.isEmpty && ch.isASCII && ch.isNumber { return nil }
                result.append(ch)
                text.formIndex(after: &i)
            } else { break }
        }
        return result.isEmpty ? nil : result
    }

    /**
     * @brief 解析 CSS 地址表达式，支持 `url(...)` 包裹形式及可选的纯引号字符串形式。
     *
     * @param source 待解析的源子串。
     * @param quoted 是否允许不带 `url(...)` 包裹的引号字符串，默认为 `true`。
     * @return 元组 `(url, rest)`，分别为解码后的地址字符串与去除前导空白后的剩余子串；语法非法或地址为空时返回 `nil`。
     */
    public static func address(_ source: Substring, quoted: Bool = true) -> (url: String, rest: Substring)? {
        var body = source.drop(while: isCSSWhitespace)
        let wrapped = body.prefix(4).lowercased() == "url("
        if wrapped { body = body.dropFirst(4).drop(while: isCSSWhitespace) }
        guard wrapped || quoted else { return nil }
        var value = ""
        if body.first == "'" || body.first == "\"" {
            guard let (url, rest) = quotedSlice(body) else { return nil }
            value = url
            body = rest.drop(while: isCSSWhitespace)
        } else {
            guard wrapped else { return nil }
            var i = body.startIndex
            while i < body.endIndex, body[i] != ")", !isCSSWhitespace(body[i]) {
                if body[i] == "\\" {
                    guard let ch = escape(body, at: &i) else { return nil }
                    value.append(ch)
                } else {
                    guard !"'\"(".contains(body[i]) else { return nil }
                    value.append(body[i])
                    body.formIndex(after: &i)
                }
            }
            body = body[i...].drop(while: isCSSWhitespace)
        }
        guard !value.isEmpty, !wrapped || body.first == ")" else { return nil }
        return (value, (wrapped ? body.dropFirst() : body).drop(while: isCSSWhitespace))
    }

    public static func svgPaintOrder(_ value: String) -> [String]? {
        let standard = ["fill", "stroke", "markers"]
        let items = words(in: value.lowercased()[...]).map(String.init)
        if items == ["normal"] { return standard }
        guard !items.isEmpty, items.count <= standard.count, Set(items).count == items.count,
              items.allSatisfy(standard.contains) else { return nil }
        return items + standard.filter { !items.contains($0) }
    }

    public static func svgDashValues(_ value: String) -> [Substring]? {
        if value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "none" { return [] }
        var lengths: [Substring] = []
        for group in components(value[...], separatedBy: ",") {
            let parts = words(in: group)
            guard !parts.isEmpty else { return nil }
            lengths.append(contentsOf: parts)
        }
        return lengths
    }

    /// Extracts the SVG 1.1 fallback color when no ICC profile is loaded.
    public static func svgColorFallback(_ value: String) -> String {
        guard value.range(of: "icc-color(", options: .caseInsensitive) != nil else { return value }
        let items = words(in: value[...])
        guard items.count == 2, items[1].prefix(10).lowercased() == "icc-color(", items[1].last == ")" else {
            return value
        }
        let arguments = components(items[1].dropFirst(10).dropLast(), separatedBy: ",").map {
            $0.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        guard arguments.count >= 2, !arguments[0].isEmpty,
              arguments[0].allSatisfy(isIdentifierCharacter),
              arguments.dropFirst().allSatisfy({ Double($0)?.isFinite == true }) else { return value }
        let fallback = String(items[0])
        return CSSColorParser.isCurrent(fallback) || CSSColorParser.resolve(fallback) != nil ? fallback : value
    }

    /**
     * @brief 校验简写属性词元列表的数量上限及 CSS 全局关键字组合合法性。
     *
     * @param words 按顶层空白拆分后的属性值词元数组。
     * @param limit 该属性允许的最大词元个数。
     * @return 词元非空、未超出数量上限，且多词元时不混用全局关键字时返回 `true`。
     * @note 格式错误的字面量不得覆盖已有的合法声明；而包含 `var()` 的声明仅在层叠选中并展开后才判定是否失效。
     */
    static func validComponents(_ words: [Substring], limit: Int) -> Bool {
        guard !words.isEmpty, words.count <= limit else { return false }
        return words.count == 1 || !words.contains {
            ["inherit", "initial", "unset", "revert", "revert-layer"].contains($0.lowercased())
        }
    }

    /**
     * @brief 检查常见简写属性的值是否符合词元数量约束或包含 CSS 变量引用。
     *
     * @param property 已规范化为小写的标准属性名。
     * @param tokens 属性值文本。
     * @return 校验通过或不属于受检简写属性时返回 `true`。
     */
    private static func validShorthand(_ property: String, _ tokens: String) -> Bool {
        let limit: Int
        switch property {
        case "margin", "padding", "inset", "border-width", "border-style", "border-color": limit = 4
        case "overflow", "gap": limit = 2
        default: return true
        }
        return mayUseVariables(tokens) || validComponents(words(in: tokens[...]), limit: limit)
    }

    /**
     * @brief 解析以分号分隔的 CSS 声明块文本，提取有效声明并回调报告无效声明的字节偏移。
     *
     * @param text 声明块内部文本（不含外层花括号）。
     * @param offset `text` 起始位置在原始样式表中的 UTF-8 字节偏移基准，默认为 `0`。
     * @param invalid 遇到非法声明时触发的诊断回调，传入该声明的 UTF-8 字节偏移量。
     * @return 成功解析的 `Declaration` 数组；若当前任务被取消则提前结束并返回已解析结果。
     */
    public static func declarations(_ text: Substring, offset: Int = 0,
                                    invalid: (Int) -> Void = { _ in }) -> [Declaration] {
        let input = withoutComments(String(text))[...]
        var output: [Declaration] = []
        for entry in components(input, separatedBy: ";", skippingBrackets: true) {
            if Task.isCancelled { break }
            let field = entry.drop(while: isCSSWhitespace)
            if field.isEmpty { continue }
            let position = offset + input.utf8.distance(from: input.startIndex, to: field.startIndex)
            var i = field.startIndex
            guard let name = identifier(field, at: &i), name != "-", name != "--" else {
                invalid(position)
                continue
            }
            let tail = field[i...].drop(while: isCSSWhitespace)
            guard tail.first == ":" else { invalid(position); continue }
            var value = tail.dropFirst()
            var important = false
            if let bang = boundaries(in: value, for: ["!"], skippingBrackets: true).first(where: { _ in true }) {
                let flag = value[value.index(after: bang)...].trimmingCharacters(in: .whitespacesAndNewlines)
                guard flag.lowercased() == "important" else { invalid(position); continue }
                important = true
                value = value[..<bang]
            }
            let tokens = value.trimmingCharacters(in: .whitespacesAndNewlines)
            let custom = name.hasPrefix("--")
            let property = custom ? name : name.lowercased()
            guard custom || (!tokens.isEmpty && validShorthand(property, tokens)) else {
                invalid(position)
                continue
            }
            output.append(Declaration(name: property, value: tokens,
                                      important: important, offset: position))
        }
        return output
    }
}
