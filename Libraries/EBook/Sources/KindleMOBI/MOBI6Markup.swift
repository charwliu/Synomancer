/**
 * @file MOBI6Markup.swift
 * @brief 在字符解码前对 Mobipocket（MOBI6）原始解压字节流执行分页符、可读节与 `filepos` 锚点索引。
 */

import EBookStyles
import PublicationCore
import KindleCore
import Foundation

/**
 * @brief Mobipocket（MOBI6）解码前标记索引器命名空间。
 *
 * 由于分页标签（`<mbp:pagebreak>`/`<pagebreak>`）和 `filepos` 偏移量均指向解压并拼接后的原始字节流
 * 而非解码后的 Unicode 文本，本类型直接在字节流层面扫描定位分页边界与锚点插入位置。
 */
enum MOBI6Markup {
    /**
     * @brief 解析并对齐到安全字节边界的 `filepos` 锚点描述。
     */
    struct Anchor: Sendable {
        /// @brief 原始链接中声明的 `filepos` 字符串（保留前导零以匹配链接键）。
        let filepos: String
        /// @brief 经标签边界与 HTML 实体边界修正后的原始字节流插入偏移。
        let byte: Int

        /// @brief 注入到 HTML 标记中的锚点元素 `id`（形如 `"filepos0000012345"`）。
        var id: String { "filepos" + filepos }
    }

    /**
     * @brief 对整本 MOBI6 原始字节流扫描后产出的结构索引。
     */
    struct Index {
        /// @brief 所有 `<mbp:pagebreak>` 与 `<pagebreak>` 标签在原始字节流中的字节范围。
        var breaks: [Range<Int>] = []
        /// @brief 与各分页区间一一对应的布尔标记，指示该节是否包含可见文本或图像内容。
        var readableSections: [Bool] = []
        /// @brief 按最终安全插入字节偏移升序排列的全部去重 `filepos` 锚点。
        var anchors: [Anchor] = []
        /// @brief 来自 `<reference type="toc">` 的目录起始 `filepos` 值；未声明时为 `nil`。
        var contents: String?
    }

    /**
     * @brief 扫描整本 MOBI6 解压字节流，提取分页范围、可读节标记、目录入口及安全对齐的锚点列表。
     *
     * @param data 解压并拼接完成的整本 MOBI6 原始字节数据。
     * @param encoding 书籍声明的字符编码（UTF-8 下会过滤落在多字节续字节上的锚点）。
     * @param fixed 是否为固定版式书籍（为 `true` 时将 `<svg>` 视作可见内容）。
     * @return 构建完成的 `Index` 索引结果。
     * @throws KindleFailure 当分页数（20,000）或锚点数（100,000）超出安全资源上限时抛出错误。
     * @throws CancellationError 当任务被取消时抛出取消错误。
     */
    static func index(_ data: Data, encoding: KindleFile.Encoding, fixed: Bool = false) throws -> Index {
        try data.withUnsafeBytes { raw in
            let bytes = raw.bindMemory(to: UInt8.self)
            var scanner = MarkupScanner(bytes: bytes, links: true)
            var index = Index()
            var seen: Set<String> = []
            var requested: [(filepos: String, byte: Int)] = []
            var pendingBreak: String?
            var previousEnd = 0
            var insideHead = false
            var hasVisibleContent = false
            while let tag = try scanner.next() {
                // Kindle generators use both self-closing and paired page breaks.
                // Keep the opening byte as the spine ID, but never pass a dangling
                // closing tag to the HTML parser at the start of the next section.
                if let name = pendingBreak {
                    pendingBreak = nil
                    if tag.closing, tag.name == name,
                       bytes[previousEnd..<tag.range.lowerBound].allSatisfy({ $0 == 32 || (9...13).contains($0) }) {
                        let i = index.breaks.count - 1
                        index.breaks[i] = index.breaks[i].lowerBound..<tag.range.upperBound
                    }
                }
                if !insideHead, !hasVisibleContent {
                    hasVisibleContent = bytes[previousEnd..<tag.range.lowerBound].contains { $0 > 32 }
                }
                previousEnd = tag.range.upperBound
                if tag.name == "head" { insideHead = !tag.closing }
                guard !tag.closing, !tag.opaque else { continue }
                if tag.name == "mbp:pagebreak" || tag.name == "pagebreak" {
                    guard index.breaks.count < 20_000 else { throw KindleFailure.publicationResourceLimit }
                    index.breaks.append(tag.range)
                    pendingBreak = tag.name
                    index.readableSections.append(hasVisibleContent)
                    hasVisibleContent = false
                }
                if !insideHead, tag.name == "img" || tag.name == "image" || (fixed && tag.name == "svg") {
                    hasVisibleContent = true
                }
                guard let filepos = filepos(tag.attributes), let byte = decimal(filepos), byte < bytes.count else { continue }
                if tag.name == "reference", index.contents == nil,
                   tag.attributes["type"]?.lowercased().split(whereSeparator: \.isWhitespace).contains("toc") == true {
                    index.contents = filepos
                }
                if seen.insert(filepos).inserted {
                    guard requested.count < 100_000 else { throw KindleFailure.publicationResourceLimit }
                    requested.append((filepos, byte))
                }
            }
            if !insideHead, !hasVisibleContent {
                hasVisibleContent = bytes[previousEnd..<bytes.count].contains { $0 > 32 }
            }
            index.readableSections.append(hasVisibleContent)
            guard !requested.isEmpty else { return index }

            // An author can reference a tag boundary, text, or an offset inside
            // an opening tag. Move the latter to the start of the same tag.
            scanner = MarkupScanner(bytes: bytes, links: false)
            var tag = try scanner.next()
            for (filepos, byte) in requested.sorted(by: { $0.byte < $1.byte }) {
                try Task.checkCancellation()
                while let current = tag, current.range.upperBound <= byte { tag = try scanner.next() }
                let position: Int
                if let tag, tag.range.contains(byte) {
                    guard !tag.opaque else { continue }
                    position = tag.closing ? tag.range.upperBound : tag.range.lowerBound
                } else {
                    position = entityEnd(containing: byte, in: bytes) ?? byte
                }
                guard position < bytes.count, encoding != .utf8 || bytes[position] & 0xC0 != 0x80 else { continue }
                index.anchors.append(Anchor(filepos: filepos, byte: position))
            }
            index.anchors.sort { $0.byte < $1.byte }
            return index
        }
    }

    /**
     * @brief 从标签属性字典中提取 `filepos` 目标值（支持 `filepos="..."` 与 `href="filepos:..."`）。
     *
     * @param attributes 扫描器提取的小写属性键值对。
     * @return 提取出的原始 `filepos` 字符串；不存在时返回 `nil`。
     */
    static func filepos(_ attributes: [String: String]) -> String? {
        if let direct = attributes["filepos"] { return direct }
        guard let href = attributes["href"], href.lowercased().hasPrefix("filepos:") else { return nil }
        return String(href.dropFirst("filepos:".count))
    }

    /**
     * @brief 严格解析非空纯 ASCII 十进制整数字符串（最多 12 位数字）。
     *
     * @param value 待解析的十进制数字字符串。
     * @return 对应的非负整数值；为空、超长或含非数字字符时返回 `nil`。
     */
    static func decimal(_ value: String) -> Int? {
        guard !value.isEmpty, value.utf8.count <= 12, value.utf8.allSatisfy({ (48...57).contains($0) }) else { return nil }
        return Int(value)
    }

    /**
     * @brief 检查指定字节偏移是否位于某个 HTML 字符实体（`&...;`）内部，若是则返回该实体结束分号之后的偏移。
     *
     * @param byte 原始字节流中的候选锚点插入偏移。
     * @param bytes 原始字节缓冲区。
     * @return 若落在字符实体内部则返回实体末尾后的字节偏移，否则返回 `nil`。
     */
    private static func entityEnd(containing byte: Int, in bytes: UnsafeBufferPointer<UInt8>) -> Int? {
        func entityCharacter(_ value: UInt8) -> Bool {
            (48...57).contains(value) || (65...90).contains(value) || (97...122).contains(value) || value == 35
        }
        var start = byte
        while start > max(0, byte - 33), entityCharacter(bytes[start - 1]) { start -= 1 }
        guard start > 0, bytes[start - 1] == 38 else { return nil }
        var end = byte
        while end < min(bytes.count, start + 33), entityCharacter(bytes[end]) { end += 1 }
        return end < bytes.count && end > start && bytes[end] == 59 ? end + 1 : nil
    }
}
