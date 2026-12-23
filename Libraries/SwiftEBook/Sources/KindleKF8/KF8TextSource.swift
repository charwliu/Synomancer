/**
 * @file KF8TextSource.swift
 * @brief 建立 KF8 章节 DOM 文本节点 UTF-16 偏移与重组章节原始字节流之间的精确双向映射。
 */

import EBookStyles
import PublicationCore
import KindleCore
import Foundation
import libxml2

/**
 * @brief KF8 章节 DOM 文本节点 UTF-16 边界到重组章节字节偏移的双向映射表。
 *
 * 仅当从原始字节流独立扫描解码出的 `<body>` 文本标量序列与已解析的 DOM 文本完全一致时才接受该映射，
 * 从而保证书签、选区与跨片段字节定位的严格一致性。
 */
public struct KF8TextSource: ByteSource {
    /**
     * @brief 同一 DOM 文本节点内具有恒定 UTF-16 步长与原始字节步长的连续标量游程。
     */
    private struct Run: Sendable {
        /// @brief 目标文本节点在 DOM 树中的 CFI 风格偶数/奇数路径序列。
        let path: [Int]
        /// @brief 本游程在该文本节点中的起始 UTF-16 偏移。
        let textStart: Int
        /// @brief 本游程在重组章节字节流中的起始字节偏移。
        let byteStart: Int
        /// @brief 每个 Unicode 标量占用的 UTF-16 码元步长（1 或 2）。
        let textStride: Int
        /// @brief 每个 Unicode 标量在原始字节流中占用的字节步长（含实体编码长度）。
        let byteStride: Int
        /// @brief 当前游程包含的连续标量个数。
        var count: Int = 1

        /// @brief 本游程的结束 UTF-16 偏移（开区间）。
        var textEnd: Int { textStart + textStride * count }
        /// @brief 本游程的结束字节偏移（开区间）。
        var byteEnd: Int { byteStart + byteStride * count }
    }

    /**
     * @brief 从 `<body>` 字节流切分出的单个纯文本片段范围。
     */
    private struct Part {
        /// @brief 该文本片段在原始章节字节流中的半开字节范围。
        let bytes: Range<Int>
        /// @brief 是否应对该片段内的 `&...;` HTML 字符实体执行解码。
        let entities: Bool
    }

    /// @brief 按文档阅读顺序合并存储的全部文本-字节映射游程。
    private let runs: [Run]
    /// @brief 每个 DOM 文本节点路径到其在 `runs` 数组中对应切片范围的索引表。
    private let paths: [[Int]: Range<Int>]

    /**
     * @brief 将已解析的 `<html>`/`<body>` DOM 树与重组章节原始字节流逐标量对齐，构建双向映射表。
     *
     * @param root 已解析的章节 DOM 根节点（应为 `html`）。
     * @param data 重组后的章节完整原始字节数据。
     * @param encoding 章节字节流使用的字符编码。
     * @return 当原始字节流与 DOM 正文完全一致且未超限时返回 `KF8TextSource`，否则返回 `nil`。
     * @throws CancellationError 当任务被取消时抛出取消错误。
     */
    public static func read(bodyIn root: EBookMarkup.Node, bytes data: Data,
                     encoding: KindleFile.Encoding) throws -> Self? {
        guard root.name == "html", let bodyIndex = root.children.firstIndex(where: { $0.name == "body" }) else { return nil }
        let body = root.children[bodyIndex]
        return try data.withUnsafeBytes { raw in
            let bytes = raw.bindMemory(to: UInt8.self)
            guard let parts = try bodyParts(in: bytes) else { return nil }
            var source = Cursor(bytes: bytes, parts: parts, encoding: encoding)
            var runs: [Run] = []
            var paths: [[Int]: Range<Int>] = [:]

            func visit(_ node: EBookMarkup.Node, path: [Int]) throws -> Bool {
                try Task.checkCancellation()
                var child = 0
                var textOffset = 0
                for content in node.content {
                    switch content {
                    case .element(let element):
                        child += 1
                        guard try visit(element, path: path + [2 * child]) else { return false }
                        textOffset = 0
                    case .text(let text):
                        let textPath = path + [2 * child + 1]
                        let firstRun = paths[textPath]?.lowerBound ?? runs.count
                        for scalar in text.unicodeScalars {
                            guard let token = try source.next(), token.scalar == scalar else { return false }
                            let textStride = scalar.value > 0xFFFF ? 2 : 1
                            let byteStride = token.bytes.count
                            if let previous = runs.last, previous.path == textPath, previous.textEnd == textOffset,
                               previous.byteEnd == token.bytes.lowerBound, previous.byteStride == byteStride,
                               previous.textStride == textStride {
                                runs[runs.count - 1].count += 1
                            } else {
                                guard runs.count < 400_000 else { return false }
                                runs.append(Run(path: textPath, textStart: textOffset, byteStart: token.bytes.lowerBound,
                                                textStride: textStride, byteStride: byteStride))
                            }
                            textOffset += textStride
                        }
                        paths[textPath] = firstRun..<runs.count
                    }
                }
                return true
            }

            guard try visit(body, path: [2 * (bodyIndex + 1)]), !runs.isEmpty, try source.next() == nil else { return nil }
            return Self(runs: runs, paths: paths)
        }
    }

    /**
     * @brief 将 DOM 文本位置（节点路径与 UTF-16 偏移）转换为重组章节字节流中的对应字节偏移。
     *
     * @param point 目标 DOM 文本位置。
     * @param affinity 处于相邻游程边界时的归属倾向（`.before` 偏向左侧游程末尾）。
     * @return 对应的字节偏移；路径未知或偏移未落在合法标量边界上时返回 `nil`。
     */
    public func byte(at point: EBookPoint, affinity: TextAffinity) -> Int? {
        guard let indices = paths[point.path], !indices.isEmpty else { return nil }
        let next = first(in: indices) {
            runs[$0].textEnd > point.offset || (affinity == .before && runs[$0].textEnd == point.offset)
        }
        let run = runs[min(next, indices.upperBound - 1)]
        let offset = point.offset - run.textStart
        guard (0...(run.count * run.textStride)).contains(offset), offset.isMultiple(of: run.textStride) else { return nil }
        return run.byteStart + offset / run.textStride * run.byteStride
    }

    /**
     * @brief 将重组章节中的字节偏移反向映射为 DOM 文本位置（节点路径与 UTF-16 偏移）。
     *
     * @param byte 重组章节字节流中的字节偏移。
     * @param affinity 处于相邻游程边界时的归属倾向。
     * @return 对应的 `EBookPoint`；无映射游程或字节偏移未对齐标量边界时返回 `nil`。
     */
    public func point(at byte: Int, affinity: TextAffinity) -> EBookPoint? {
        guard !runs.isEmpty else { return nil }
        let next = first(in: runs.indices) {
            runs[$0].byteEnd > byte || (affinity == .before && runs[$0].byteEnd == byte)
        }
        let index = min(next, runs.count - 1)
        // At the far side of a markup gap the boundary still belongs to the preceding character.
        let run = byte < runs[index].byteStart && index > 0 ? runs[index - 1] : runs[index]
        let offset = byte - run.byteStart
        guard (0...(run.count * run.byteStride)).contains(offset), offset.isMultiple(of: run.byteStride) else { return nil }
        return EBookPoint(path: run.path, offset: run.textStart + offset / run.byteStride * run.textStride)
    }

    /**
     * @brief 在有序区间内二分查找首个满足谓词条件的索引（lower bound）。
     *
     * @param range 待检索的半开索引范围。
     * @param matches 单调谓词闭包。
     * @return 首个满足 `matches` 的索引；若全不满足则返回 `range.upperBound`。
     */
    private func first(in range: Range<Int>, where matches: (Int) -> Bool) -> Int {
        var lower = range.lowerBound
        var upper = range.upperBound
        while lower < upper {
            let middle = lower + (upper - lower) / 2
            if matches(middle) { upper = middle } else { lower = middle + 1 }
        }
        return lower
    }

    /**
     * @brief 使用 `MarkupScanner` 扫描原始字节流，提取 `<body>` 内部全部可见与原样文本分段。
     *
     * @param bytes 重组章节原始字节缓冲指针。
     * @return `<body>` 内的有序文本片段列表；未找到 `<body>` 或片段数超过 200,000 时返回 `nil`。
     * @throws CancellationError 当任务被取消时抛出取消错误。
     */
    private static func bodyParts(in bytes: UnsafeBufferPointer<UInt8>) throws -> [Part]? {
        var scanner = MarkupScanner(bytes: bytes, links: false)
        var start: Int?
        var parts: [Part] = []
        while let tag = try scanner.next() {
            if let previous = start {
                if previous < tag.range.lowerBound {
                    parts.append(Part(bytes: previous..<tag.range.lowerBound, entities: true))
                }
                if tag.closing, tag.name == "body" || tag.name == "html" { return parts }
                if let range = tag.verbatimText, !range.isEmpty {
                    parts.append(Part(bytes: range, entities: tag.name == "title" || tag.name == "textarea"))
                }
                guard parts.count <= 200_000 else { return nil }
                start = tag.range.upperBound
            } else if tag.name == "body", !tag.closing {
                start = tag.range.upperBound
            }
        }
        guard let start else { return nil }
        if start < bytes.count { parts.append(Part(bytes: start..<bytes.count, entities: true)) }
        return parts
    }

    /**
     * @brief 遍历 `bodyParts` 并按与 libxml2 兼容的规则逐一解码 Unicode 标量及其原始字节范围的游标。
     *
     * 处理 HTML 字符实体、`\r\n`/`\r` 换行规范化、Windows-1252 映射以及 UTF-8 合法性与替换字符（U+FFFD）。
     */
    private struct Cursor {
        /// @brief 重组章节的原始字节缓冲区。
        private let bytes: UnsafeBufferPointer<UInt8>
        /// @brief `<body>` 内待顺序读取的文本分段列表。
        private let parts: [Part]
        /// @brief 文本解码使用的字符编码。
        private let encoding: KindleFile.Encoding
        /// @brief 当前正在读取的 `parts` 索引。
        private var index = 0
        /// @brief 当前在 `bytes` 中的字节游标偏移。
        private var byte: Int
        /// @brief 下一次执行任务取消检查的字节偏移阈值。
        private var nextCheck = 0

        /**
         * @brief 使用原始字节流、文本分段列表和字符编码初始化解码游标。
         *
         * @param bytes 原始章节字节缓冲区。
         * @param parts `bodyParts(in:)` 提取出的文本分段数组。
         * @param encoding 章节字符编码。
         */
        init(bytes: UnsafeBufferPointer<UInt8>, parts: [Part], encoding: KindleFile.Encoding) {
            self.bytes = bytes
            self.parts = parts
            self.encoding = encoding
            byte = parts.first?.bytes.lowerBound ?? 0
        }

        /**
         * @brief 读取并返回下一个 Unicode 标量及其在原始字节流中占据的精确字节范围。
         *
         * @return 标量与字节范围组成的二元组；全部文本分段消费完毕后返回 `nil`。
         * @throws CancellationError 当任务被取消时抛出取消错误。
         */
        mutating func next() throws -> (scalar: Unicode.Scalar, bytes: Range<Int>)? {
            while index < parts.count, byte >= parts[index].bytes.upperBound {
                index += 1
                if index < parts.count { byte = parts[index].bytes.lowerBound }
            }
            guard index < parts.count else { return nil }
            if byte >= nextCheck {
                try Task.checkCancellation()
                nextCheck = byte + 16 * 1024
            }
            let start = byte
            let limit = parts[index].bytes.upperBound
            let first = bytes[byte]
            byte += 1
            let scalar: Unicode.Scalar
            if first == 38, parts[index].entities, let (entity, end) = entity(endingBefore: limit) {
                scalar = entity
                byte = end
            } else if first == 13 {
                scalar = "\n"
                if byte < limit, bytes[byte] == 10 { byte += 1 }
            } else if first < 0x80 {
                scalar = Unicode.Scalar(first)
            } else if encoding == .windows1252 {
                scalar = KindleFile.Encoding.windowsScalar(first)
            } else {
                let count: Int
                let minimum: UInt32
                var value: UInt32
                switch first {
                case 0xC2...0xDF: count = 1; minimum = 0x80; value = UInt32(first & 0x1F)
                case 0xE0...0xEF: count = 2; minimum = 0x800; value = UInt32(first & 0x0F)
                case 0xF0...0xF4: count = 3; minimum = 0x10000; value = UInt32(first & 7)
                default: return ("\u{fffd}", start..<byte)
                }
                guard byte + count <= limit else { return ("\u{fffd}", start..<byte) }
                for continuation in bytes[byte..<(byte + count)] {
                    guard continuation & 0xC0 == 0x80 else { return ("\u{fffd}", start..<byte) }
                    value = (value << 6) | UInt32(continuation & 0x3F)
                }
                guard value >= minimum, let decoded = Unicode.Scalar(value) else { return ("\u{fffd}", start..<byte) }
                byte += count
                scalar = decoded
            }
            return (scalar, start..<byte)
        }

        /**
         * @brief 尝试解析从当前 `&` 之后起始的十进制、十六进制或命名 HTML 字符实体。
         *
         * @param limit 当前文本分段的右边界偏移（开区间）。
         * @return 解析成功时返回对应 Unicode 标量与分号之后的字节偏移，否则返回 `nil`。
         */
        private func entity(endingBefore limit: Int) -> (Unicode.Scalar, Int)? {
            let upper = min(limit, byte + 33)
            var end = byte
            while end < upper {
                let value = bytes[end]
                if value == 59 { break }
                guard value == 35 || (48...57).contains(value) || (65...90).contains(value) || (97...122).contains(value) else {
                    return nil
                }
                end += 1
            }
            guard end < upper, end > byte else { return nil }
            let name = String(decoding: bytes[byte..<end], as: UTF8.self)
            let value: UInt32?
            if name.hasPrefix("#x") || name.hasPrefix("#X") {
                value = UInt32(name.dropFirst(2), radix: 16)
            } else if name.hasPrefix("#") {
                value = UInt32(name.dropFirst())
            } else if name == "apos" {
                value = 39
            } else {
                value = name.utf8CString.withUnsafeBufferPointer { string in
                    string.baseAddress?.withMemoryRebound(to: xmlChar.self, capacity: string.count) {
                        htmlEntityLookup($0)?.pointee.value
                    }
                }
            }
            guard let value, let scalar = Unicode.Scalar(value) else { return nil }
            return (scalar, end + 1)
        }
    }
}
