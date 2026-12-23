/**
 * @file KindleIndex.swift
 * @brief 解析 Kindle 通用的 `INDX` 索引记录（含 `TAGX` 模式、`IDXT` 条目偏移与可选 `CNCX` 字符串池）。
 */

import Foundation

/**
 * @brief Kindle `INDX` 索引表解析结果。
 *
 * 共享的 `INDX` 记录承载 `TAGX` 标签模式定义、各子表中的 `IDXT` 条目偏移表，
 * 以及可选的 `CNCX` 扩展字符串记录，广泛用于 KF8 骨架（SKEL）、片段（FRAG）和目录（NCX）索引。
 */
public struct KindleIndex {
    /**
     * @brief 索引表中的单条解码记录。
     */
    public struct Entry {
        /// @brief 条目键名字符串（按索引表字符编码解码）。
        public let name: String
        /// @brief 按 TAGX 标签编号归类的变长整数值列表。
        public let tags: [Int: [Int]]

        /**
         * @brief 获取指定标签编号对应的首个整数值。
         *
         * @param tag TAGX 定义的标签编号。
         * @return 标签存在且非空时返回首个值，否则返回 `nil`。
         */
        public func value(_ tag: Int) -> Int? { tags[tag]?.first }
    }

    /**
     * @brief `TAGX` 模式表中的单个标签字段描述符。
     */
    private struct Tag {
        /// @brief 标签编号。
        let number: Int
        /// @brief 每个控制位计数单位对应的数值个数。
        let width: Int
        /// @brief 对应控制字节中的位掩码。
        let mask: Int
        /// @brief 该标签所属控制字节在控制字节区中的零基索引。
        let control: Int
    }

    /**
     * @brief 从主 `INDX` 记录的 `TAGX` 区块解析出的条目解码模式。
     */
    private struct Schema {
        /// @brief 每条索引记录携带的控制字节数量。
        let controlCount: Int
        /// @brief 全部有序的标签描述符列表。
        let tags: [Tag]

        /**
         * @brief 从主 `INDX` 记录的指定偏移处解析 `TAGX` 模式表。
         *
         * @param header 主 `INDX` 记录原始字节数据。
         * @param start `TAGX` 区块在记录中的起始字节偏移。
         * @throws KindleFailure 当 `TAGX` 魔数、长度、控制字节数或标签定义非法时抛出错误。
         */
        init(_ header: Data, at start: Int) throws {
            guard header.count - start >= 12, header.kindleMatches("TAGX", at: start) else {
                throw KindleFailure.damagedKindleBook
            }
            let length = header.kindleUInt32(at: start + 4)
            controlCount = header.kindleUInt32(at: start + 8)
            guard (12...(header.count - start)).contains(length), (length - 12).isMultiple(of: 4),
                  (1...64).contains(controlCount), (length - 12) / 4 <= 256 else {
                throw KindleFailure.damagedKindleBook
            }
            var tags: [Tag] = []
            var control = 0
            for offset in stride(from: start + 12, to: start + length, by: 4) {
                if header[offset + 3] & 1 != 0 {
                    control += 1
                    continue
                }
                let number = Int(header[offset])
                let width = Int(header[offset + 1])
                let mask = Int(header[offset + 2])
                guard control < controlCount, mask > 0, width > 0 else { throw KindleFailure.damagedKindleBook }
                tags.append(Tag(number: number, width: width, mask: mask, control: control))
            }
            self.tags = tags
        }

        /**
         * @brief 依据当前 `TAGX` 模式从子表字节切片中解码单条索引记录。
         *
         * @param bytes 所属 `INDX` 子表的完整字节数据。
         * @param start 当前条目在子表中的起始字节偏移。
         * @param end 当前条目在子表中的结束字节偏移（开区间）。
         * @param encoding 条目键名使用的字符编码。
         * @return 解码得到的索引条目。
         * @throws KindleFailure 当条目边界越界或变长整数解码失败时抛出错误。
         */
        func decode(from bytes: Data, start: Int, end: Int, encoding: KindleFile.Encoding) throws -> Entry {
            guard start < end else { throw KindleFailure.damagedKindleBook }
            let nameStart = start + 1
            let controlStart = nameStart + Int(bytes[start])
            guard controlStart + controlCount <= end else { throw KindleFailure.damagedKindleBook }
            let name = encoding.decode(bytes.subdata(in: nameStart..<controlStart))
            var cursor = controlStart + controlCount
            var counts: [(Tag, count: Int, byteCount: Bool)] = []
            for tag in tags {
                let value = Int(bytes[controlStart + tag.control]) & tag.mask
                guard value != 0 else { continue }
                if value == tag.mask, tag.mask.nonzeroBitCount > 1 {
                    let size = try KindleIndex.number(in: bytes, cursor: &cursor, end: end)
                    counts.append((tag, size, true))
                } else {
                    let count = value >> tag.mask.trailingZeroBitCount
                    counts.append((tag, count * tag.width, false))
                }
            }
            var values: [Int: [Int]] = [:]
            for (tag, count, isByteCount) in counts {
                guard count <= end - cursor else { throw KindleFailure.damagedKindleBook }
                var decoded: [Int] = []
                if isByteCount {
                    let limit = cursor + count
                    while cursor < limit {
                        decoded.append(try KindleIndex.number(in: bytes, cursor: &cursor, end: limit))
                    }
                } else {
                    for _ in 0..<count {
                        decoded.append(try KindleIndex.number(in: bytes, cursor: &cursor, end: end))
                    }
                }
                values[tag.number] = decoded
            }
            return Entry(name: name, tags: values)
        }
    }

    /// @brief 单个索引表允许的最大条目数与 CNCX 字符串数上限。
    private static let entryLimit = 250_000
    /// @brief 解析整个索引及其关联子表与 CNCX 记录允许消耗的最大累计字节数（48 MiB）。
    private static let byteLimit = 48 * 1024 * 1024

    /// @brief 按子表顺序解码得到的全部索引条目列表。
    public let entries: [Entry]
    /// @brief 从关联 `CNCX` 记录解析出的偏移键到字符串的映射表。
    public let strings: [Int: String]

    /**
     * @brief 从指定的 Kindle 文件和主索引记录偏移处解析完整的 `INDX` 索引结构。
     *
     * @param index 主 `INDX` 记录相对于 `file.headerRecord` 的零基索引。
     * @param file 底层 Kindle 文件读取器。
     * @throws KindleFailure 当主记录、子表 `INDX`/`IDXT`、条目数量或 `CNCX` 记录损坏或超限时抛出错误。
     * @throws CancellationError 当任务被取消时抛出取消错误。
     */
    public init(at index: Int, in file: KindleFile) throws {
        let main = try file.record(at: index)
        guard main.count >= 56, main.kindleMatches("INDX", at: 0) else { throw KindleFailure.damagedKindleBook }
        let headerOffset = main.kindleUInt32(at: 4)
        let tableCount = main.kindleUInt32(at: 24)
        let encoding = KindleFile.Encoding(rawValue: main.kindleUInt32(at: 28)) ?? file.encoding
        let total = main.kindleUInt32(at: 36)
        let stringCount = main.kindleUInt32(at: 52)
        guard (56...main.count).contains(headerOffset), index + 1 + tableCount + stringCount <= file.recordCount else {
            throw KindleFailure.damagedKindleBook
        }
        guard total <= Self.entryLimit else { throw KindleFailure.publicationResourceLimit }
        let schema = try Schema(main, at: headerOffset)
        var entries: [Entry] = []
        entries.reserveCapacity(total)
        var remainingBytes = Self.byteLimit - main.count
        for table in 0..<tableCount {
            let bytes = try file.record(at: index + 1 + table)
            guard bytes.count <= remainingBytes else { throw KindleFailure.publicationResourceLimit }
            remainingBytes -= bytes.count
            guard bytes.count >= 28, bytes.kindleMatches("INDX", at: 0) else { throw KindleFailure.damagedKindleBook }
            let floor = bytes.kindleUInt32(at: 4)
            let idxt = bytes.kindleUInt32(at: 20)
            let count = bytes.kindleUInt32(at: 24)
            guard floor >= 28, floor <= idxt, bytes.kindleMatches("IDXT", at: idxt),
                  count <= (bytes.count - idxt - 4) / 2, count <= total - entries.count else {
                throw KindleFailure.damagedKindleBook
            }
            var start = count == 0 ? idxt : bytes.kindleUInt16(at: idxt + 4)
            guard start >= floor else { throw KindleFailure.damagedKindleBook }
            for entry in 0..<count {
                if entry.isMultiple(of: 1024) { try Task.checkCancellation() }
                let end = entry + 1 < count ? bytes.kindleUInt16(at: idxt + 4 + 2 * (entry + 1)) : idxt
                guard end <= idxt else { throw KindleFailure.damagedKindleBook }
                entries.append(try schema.decode(from: bytes, start: start, end: end, encoding: encoding))
                start = end
            }
        }
        guard entries.count == total else { throw KindleFailure.damagedKindleBook }
        self.entries = entries

        var strings: [Int: String] = [:]
        for record in 0..<stringCount {
            let bytes = try file.record(at: index + 1 + tableCount + record)
            guard bytes.count <= min(0x10000, remainingBytes) else { throw KindleFailure.publicationResourceLimit }
            remainingBytes -= bytes.count
            var cursor = 0
            while cursor < bytes.count {
                let key = record * 0x10000 + cursor
                // Writers can pad the end of a CNCX record with zero bytes.
                if bytes[cursor] == 0, bytes[cursor...].allSatisfy({ $0 == 0 }) { break }
                let length = try Self.number(in: bytes, cursor: &cursor, end: bytes.count)
                guard length <= bytes.count - cursor else { throw KindleFailure.damagedKindleBook }
                guard strings.count < Self.entryLimit else { throw KindleFailure.publicationResourceLimit }
                strings[key] = encoding.decode(bytes.subdata(in: cursor..<(cursor + length)))
                cursor += length
            }
        }
        self.strings = strings
    }

    /**
     * @brief 读取 Kindle 前向变长整数（VWI，每字节低 7 位为数据，最高位 `0x80` 标记末字节）。
     *
     * @param bytes 输入字节数据。
     * @param cursor 输入输出游标位置，成功返回时指向该整数之后的下一个字节。
     * @param end 允许读取的右边界偏移（开区间）。
     * @return 解码得到的 32 位以内非负整数。
     * @throws KindleFailure 当未遇到终止位、超出 5 字节或数值超过 `UInt32.max` 时抛出错误。
     */
    private static func number(in bytes: Data, cursor: inout Int, end: Int) throws -> Int {
        var number = 0
        for _ in 0..<5 {
            guard cursor < end else { break }
            let byte = Int(bytes[cursor])
            cursor += 1
            number = (number << 7) | (byte & 0x7F)
            if byte & 0x80 != 0, number <= Int(UInt32.max) { return number }
        }
        throw KindleFailure.damagedKindleBook
    }
}
