/**
 * @file MarkupScanner.swift
 * @brief 实现面向原始字节流的零改写 HTML/XML 标记与原样文本扫描器。
 */

import Foundation

/**
 * @brief 在不重写底层字节缓冲区的前提下，顺序定位 HTML/XML 标签与原样文本（注释、CDATA、脚本/样式等）的字节范围。
 *
 * 用于 KF8 字节级文本对齐与 MOBI6 解码前分页/锚点索引，所有返回的偏移均直接指向原始字节流。
 */
public struct MarkupScanner {
    /**
     * @brief 扫描器产出的单个标记或非结构化区块描述。
     */
    public struct Tag {
        /// @brief 小写化的标签名称（长度超过 24 字节或注释/声明/CDATA 等节点时为空字符串）。
        public let name: String
        /// @brief 该标记（或整段不透明元素）在输入字节流中的半开字节范围。
        public let range: Range<Int>
        /// @brief 指示当前标签是否为闭合标签（如 `</p>`）。
        public let closing: Bool
        /// @brief 指示当前节点是否为不透明区域（注释、CDATA、声明、未闭合标签或 `script`/`style`/`textarea`/`title`）。
        public let opaque: Bool
        /// @brief 当启用 `links` 且为 `<a>` 或 `<reference>` 开始标签时提取的关键属性字典（`filepos`/`href`/`type`）。
        public let attributes: [String: String]
        /// @brief 不透明区块内部的原样文本字节范围（如 CDATA 内容或 `script`/`style`/`textarea`/`title` 内部文本）。
        public var verbatimText: Range<Int>? = nil
    }

    /// @brief 待扫描的原始输入字节只读缓冲指针。
    public let bytes: UnsafeBufferPointer<UInt8>
    /// @brief 是否为 `<a>` 与 `<reference>` 开始标签提取链接相关属性。
    public let links: Bool
    /// @brief 当前扫描游标在 `bytes` 中的字节偏移。
    private var cursor = 0
    /// @brief 下一次执行 `Task.checkCancellation()` 检查的字节偏移阈值。
    private var nextCancellationCheck = 0

    /**
     * @brief 使用指定的原始字节缓冲区与链接属性提取开关初始化扫描器。
     *
     * @param bytes 原始标记字节流缓冲区。
     * @param links 为 `true` 时解析 `<a>` 与 `<reference>` 开始标签的 `filepos`/`href`/`type` 属性。
     */
    public init(bytes: UnsafeBufferPointer<UInt8>, links: Bool) {
        self.bytes = bytes
        self.links = links
    }

    /**
     * @brief 扫描并返回输入字节流中的下一个标签或不透明标记区块。
     *
     * @return 下一个 `Tag` 描述；若已到达字节流末尾则返回 `nil`。
     * @throws CancellationError 当任务被取消时抛出取消错误。
     */
    public mutating func next() throws -> Tag? {
        while cursor < bytes.count {
            try checkCancellation()
            let start = cursor
            cursor += 1
            guard bytes[start] == 60 else { continue }
            if matches("<!--", at: start) {
                cursor = try find("-->", from: start + 4).map { $0 + 3 } ?? bytes.count
                return Tag(name: "", range: start..<cursor, closing: false, opaque: true, attributes: [:])
            }
            if matches("<![CDATA[", at: start) {
                let content = start + 9
                let end = try find("]]>", from: content)
                cursor = end.map { $0 + 3 } ?? bytes.count
                return Tag(name: "", range: start..<cursor, closing: false, opaque: true, attributes: [:],
                           verbatimText: content..<(end ?? bytes.count))
            }
            if matches("<!", at: start) || matches("<?", at: start) {
                cursor = try tagEnd(startingAt: start + 2) ?? bytes.count
                return Tag(name: "", range: start..<cursor, closing: false, opaque: true, attributes: [:])
            }
            skipWhitespace()
            let closing = cursor < bytes.count && bytes[cursor] == 47
            if closing { cursor += 1; skipWhitespace() }
            let nameStart = cursor
            guard nameStart < bytes.count, Self.isLetter(bytes[nameStart]) else { continue }
            while cursor < bytes.count, Self.isNameByte(bytes[cursor]) { cursor += 1 }
            let name = cursor - nameStart <= 24 ? String(decoding: bytes[nameStart..<cursor], as: UTF8.self).lowercased() : ""
            let body = cursor
            guard let end = try tagEnd(startingAt: body) else {
                return Tag(name: "", range: start..<cursor, closing: false, opaque: true, attributes: [:])
            }
            if !closing, ["script", "style", "textarea", "title"].contains(name) {
                cursor = try find("</" + name, from: end, closing: true) ?? bytes.count
                return Tag(name: name, range: start..<cursor, closing: false, opaque: true, attributes: [:],
                           verbatimText: end..<cursor)
            }
            let attributes = links && !closing && (name == "a" || name == "reference")
                ? self.attributes(in: body..<(end - 1)) : [:]
            return Tag(name: name, range: start..<end, closing: closing, opaque: false, attributes: attributes)
        }
        return nil
    }

    /**
     * @brief 跳过当前游标处连续的 ASCII 空白字节。
     */
    private mutating func skipWhitespace() {
        while cursor < bytes.count, Self.isWhitespace(bytes[cursor]) { cursor += 1 }
    }

    /**
     * @brief 从指定位置起查找标签结束符 `>` 的后一位偏移，期间正确忽略引号包裹的属性值。
     *
     * 若在遇到 `>` 前先遇到未加引号的 `<`，则回退游标并返回 `nil` 以标识未闭合的畸形标签。
     *
     * @param index 开始查找的字节偏移。
     * @return 找到 `>` 时返回其后的字节偏移；未找到闭合 `>` 时返回 `nil`。
     * @throws CancellationError 当任务被取消时抛出取消错误。
     */
    private mutating func tagEnd(startingAt index: Int) throws -> Int? {
        cursor = index
        var quote: UInt8?
        while cursor < bytes.count {
            try checkCancellation()
            let byte = bytes[cursor]
            cursor += 1
            if let active = quote {
                if byte == active { quote = nil }
            } else if byte == 34 || byte == 39 {
                quote = byte
            } else if byte == 62 {
                return cursor
            } else if byte == 60 {
                cursor -= 1
                return nil
            }
        }
        return nil
    }

    /**
     * @brief 从标签体字节范围内提取关注的属性（`filepos`、`href` 与 `type`）。
     *
     * @param range 标签名之后至闭合 `>` 之前的字节范围。
     * @return 小写属性名到属性值字符串的映射字典（仅保留值长度不超过 128 字节的目标属性）。
     */
    private func attributes(in range: Range<Int>) -> [String: String] {
        var result: [String: String] = [:]
        var index = range.lowerBound
        while index < range.upperBound {
            let start = index
            while index < range.upperBound, Self.isNameByte(bytes[index]) { index += 1 }
            if index == start { index += 1; continue }
            let name = index - start <= 7 ? String(decoding: bytes[start..<index], as: UTF8.self).lowercased() : ""
            while index < range.upperBound, Self.isWhitespace(bytes[index]) { index += 1 }
            guard index < range.upperBound, bytes[index] == 61 else { continue }
            index += 1
            while index < range.upperBound, Self.isWhitespace(bytes[index]) { index += 1 }
            guard index < range.upperBound else { break }
            let quote: UInt8? = [34, 39].contains(bytes[index]) ? bytes[index] : nil
            if quote != nil { index += 1 }
            let value = index
            while index < range.upperBound, quote.map({ bytes[index] != $0 }) ?? !Self.isWhitespace(bytes[index]) {
                index += 1
            }
            if index - value <= 128, name == "filepos" || name == "href" || name == "type" {
                result[name] = String(decoding: bytes[value..<index], as: UTF8.self)
            }
            if quote != nil, index < range.upperBound { index += 1 }
        }
        return result
    }

    /**
     * @brief 从指定偏移开始按 ASCII 大小写不敏感方式搜索目标字面模式。
     *
     * @param pattern 待匹配的小写 ASCII 模式字符串（如 `"-->"`、`"]]>"` 或 `"</script"`）。
     * @param start 起始搜索字节偏移。
     * @param closing 为 `true` 时要求匹配末尾紧跟缓冲区结尾、`>` 或空白字符，用于匹配闭合标签。
     * @return 找到时返回模式起始字节偏移，否则返回 `nil`。
     * @throws CancellationError 当任务被取消时抛出取消错误。
     */
    private mutating func find(_ pattern: String, from start: Int, closing: Bool = false) throws -> Int? {
        let key = Array(pattern.utf8)
        cursor = start
        while cursor <= bytes.count - key.count {
            try checkCancellation()
            let end = cursor + key.count
            if bytes[cursor] == key[0], zip(bytes[cursor..<end], key).allSatisfy({ Self.lowercase($0) == $1 }),
               !closing || end == bytes.count || bytes[end] == 62 || Self.isWhitespace(bytes[end]) {
                return cursor
            }
            cursor += 1
        }
        return nil
    }

    /**
     * @brief 检查指定偏移处的字节是否与给定字符串精确匹配。
     *
     * @param pattern 期望匹配的模式字符串。
     * @param start 起始比较偏移。
     * @return 匹配返回 `true`，否则返回 `false`。
     */
    private func matches(_ pattern: String, at start: Int) -> Bool {
        let key = pattern.utf8
        return key.count <= bytes.count - start && bytes[start..<(start + key.count)].elementsEqual(key)
    }

    /**
     * @brief 按每 16 KiB 步长周期性检查当前协程任务是否已被取消。
     *
     * @throws CancellationError 当任务被取消时抛出取消错误。
     */
    private mutating func checkCancellation() throws {
        if cursor >= nextCancellationCheck {
            try Task.checkCancellation()
            nextCancellationCheck = cursor + 16 * 1024
        }
    }

    /// @brief 判断字节是否为 ASCII 空白字符（HT/LF/VT/FF/CR 或空格）。
    private static func isWhitespace(_ byte: UInt8) -> Bool { (9...13).contains(byte) || byte == 32 }
    /// @brief 将 ASCII 大写字母字节转换为对应小写字母，其它字节保持不变。
    private static func lowercase(_ byte: UInt8) -> UInt8 { (65...90).contains(byte) ? byte + 32 : byte }
    /// @brief 判断字节是否为 ASCII 英文字母。
    private static func isLetter(_ byte: UInt8) -> Bool { (97...122).contains(lowercase(byte)) }
    /// @brief 判断字节是否可作为标签名或属性名的后续字符（字母、数字、`-`、`:`、`_`）。
    private static func isNameByte(_ byte: UInt8) -> Bool {
        isLetter(byte) || (48...57).contains(byte) || byte == 45 || byte == 58 || byte == 95
    }
}
