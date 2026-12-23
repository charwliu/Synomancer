/**
 * @file KindleCompression.swift
 * @brief 实现 Kindle/Mobipocket 文本记录的解压解码（无压缩、PalmDOC LZ77 与 HUFF/CDIC 霍夫曼编码）。
 */

import Foundation

/**
 * @brief Kindle 文本记录解压器。
 *
 * 根据 MOBI 文件头声明的压缩类型，对单条文本记录负载进行无压缩直通、
 * PalmDOC（LZ77 变体）或 HUFF/CDIC 字典霍夫曼解码，并强制校验记录大小上限与任务取消状态。
 */
public struct KindleCompression {
    /**
     * @brief Kindle 容器支持的文本压缩算法类型。
     */
    public enum Kind: Int, Sendable {
        /// @brief 无压缩原始字节流（编码值 `1`）。
        case uncompressed = 1
        /// @brief PalmDOC LZ77 压缩算法（编码值 `2`）。
        case palmDOC = 2
        /// @brief HUFF/CDIC 霍夫曼字典压缩算法（编码值 `0x4448`，即 `"DH"`）。
        case huffman = 0x4448
    }

    /**
     * @brief 内部绑定的具体解码后端状态。
     */
    private enum Decoder {
        /// @brief 无压缩直通模式。
        case uncompressed
        /// @brief PalmDOC 解码模式。
        case palmDOC
        /// @brief 持有已解析 HUFF/CDIC 字典表的霍夫曼解码器。
        case huffman(Huffman)
    }

    /// @brief 单条文本记录解压后允许的最大字节数（4 MiB）。
    private static let textRecordLimit = 4 * 1024 * 1024
    /// @brief 当前实例绑定的解码后端。
    private let decoder: Decoder

    /**
     * @brief 使用指定的压缩类型与字典读取闭包初始化解压器。
     *
     * 当 `kind` 为 `.huffman` 时，会立即通过 `readDictionary` 读取 HUFF 表与全部 CDIC 字典记录并校验其结构。
     *
     * @param kind MOBI 文件头声明的压缩类型。
     * @param dictionaryCount HUFF/CDIC 字典记录总数（仅 `.huffman` 模式使用）。
     * @param readDictionary 按相对索引读取字典记录原始字节的闭包。
     * @throws KindleFailure 当字典记录损坏或超过资源上限时抛出错误。
     * @throws CancellationError 当任务被取消时抛出取消错误。
     */
    public init(_ kind: Kind, dictionaryCount: Int, readDictionary: (Int) throws -> Data) throws {
        switch kind {
        case .uncompressed: decoder = .uncompressed
        case .palmDOC: decoder = .palmDOC
        case .huffman: decoder = .huffman(try Huffman(recordCount: dictionaryCount, readRecord: readDictionary))
        }
    }

    /**
     * @brief 解压单条文本记录的负载数据。
     *
     * @param input 去除尾部附加字节后的文本记录负载。
     * @return 解压后的原始文本字节流。
     * @throws KindleFailure 当压缩流损坏或解压结果超出单条记录大小上限时抛出错误。
     * @throws CancellationError 当任务被取消时抛出取消错误。
     */
    public func decode(_ input: Data) throws -> Data {
        switch decoder {
        case .uncompressed:
            guard input.count <= Self.textRecordLimit else { throw KindleFailure.publicationResourceLimit }
            return input
        case .palmDOC:
            return try Self.decodePalmDOC(input)
        case .huffman(let table):
            return try table.decode(input)
        }
    }

    /**
     * @brief 使用 PalmDOC（LZ77 变体）算法解压输入字节流。
     *
     * 支持字面字节、`1...8` 长度原样拷贝、`128...191` 双字节距离-长度回溯引用，
     * 以及 `192...255` 空格加低位字符的压缩编码。
     *
     * @param input 压缩后的 PalmDOC 字节流。
     * @return 解压后的字节数据。
     * @throws KindleFailure 当回溯距离非法、字节截断或输出超过 `textRecordLimit` 时抛出错误。
     * @throws CancellationError 当任务被取消时抛出取消错误。
     */
    private static func decodePalmDOC(_ input: Data) throws -> Data {
        var output: [UInt8] = []
        output.reserveCapacity(min(textRecordLimit, input.count * 2))
        var index = 0
        var nextCancellationCheck = 0
        while index < input.count {
            if index >= nextCancellationCheck {
                try Task.checkCancellation()
                nextCancellationCheck = index + 16 * 1024
            }
            let byte = input[index]
            index += 1
            switch byte {
            case 0, 9...127:
                output.append(byte)
            case 1...8:
                let end = index + Int(byte)
                guard end <= input.count else { throw KindleFailure.damagedKindleBook }
                output.append(contentsOf: input[index..<end])
                index = end
            case 128...191:
                guard index < input.count else { throw KindleFailure.damagedKindleBook }
                let pair = (Int(byte) << 8) | Int(input[index])
                index += 1
                let distance = (pair & 0x3FFF) >> 3
                guard distance > 0, distance <= output.count else { throw KindleFailure.damagedKindleBook }
                let length = (pair & 7) + 3
                for _ in 0..<length { output.append(output[output.count - distance]) }
            default:
                output.append(0x20)
                output.append(byte ^ 0x80)
            }
            guard output.count <= textRecordLimit else { throw KindleFailure.publicationResourceLimit }
        }
        return Data(output)
    }

    /**
     * @brief HUFF/CDIC 霍夫曼字典解压器。
     *
     * 解析一条 `HUFF` 码表记录与多条 `CDIC` 词典记录，并在解码期间按需递归展开非字面词条并缓存展开结果。
     */
    private final class Huffman {
        /**
         * @brief 8 位前缀查找表条目（对应 `HUFF` 表 1）。
         */
        private struct Prefix {
            /// @brief 指示当前 8 位前缀是否可直接唯一确定码字，无需继续查边界表。
            let final: Bool
            /// @brief 该前缀对应的初始或最终码字比特长度。
            let length: Int
            /// @brief 该前缀映射的最大码字基准值（用于计算词典索引）。
            let maximum: UInt32
        }

        /**
         * @brief 按码字比特长度索引的最小/最大码字边界（对应 `HUFF` 表 2）。
         */
        private struct CodeBounds {
            /// @brief 当前码长下的最小有效码字。
            let minimum: UInt32
            /// @brief 当前码长下的最大有效码字基准值。
            let maximum: UInt32
        }

        /**
         * @brief CDIC 词典中的单个词条。
         */
        private struct Entry {
            /// @brief 词条原始字节（若 `isLiteral` 为 `false` 则为待递归解码的霍夫曼比特流）。
            var bytes: Data
            /// @brief 指示 `bytes` 是否已经是最终解压后的字面字节。
            var isLiteral: Bool
        }

        /// @brief 整个词典（含缓存展开结果）允许占用的最大总字节数（48 MiB）。
        private static let dictionaryLimit = 48 * 1024 * 1024
        /// @brief CDIC 词典允许的最大词条总数。
        private static let entryLimit = 1_048_576

        /// @brief 256 项 8 位快速前缀查找表。
        private let prefixes: [Prefix]
        /// @brief 32 项按码长划分的码字上下界表。
        private let bounds: [CodeBounds]
        /// @brief 全部 CDIC 词典词条列表（按需就地缓存展开后的字面值）。
        private var entries: [Entry] = []
        /// @brief 当前词典内容累计占用的字节数。
        private var dictionaryBytes = 0
        /// @brief 正在递归展开中的词条索引集合，用于检测环路与限制递归深度。
        private var expanding: Set<Int> = []

        /**
         * @brief 解析 HUFF 码表与全部 CDIC 词典记录。
         *
         * @param recordCount 字典记录总数（至少包含 1 条 `HUFF` 与 1 条 `CDIC`）。
         * @param readRecord 按相对索引读取字典记录的闭包。
         * @throws KindleFailure 当记录头标识、偏移、条目数量非法或超过资源上限时抛出错误。
         * @throws CancellationError 当任务被取消时抛出取消错误。
         */
        init(recordCount: Int, readRecord: (Int) throws -> Data) throws {
            guard recordCount >= 2, recordCount <= Int(UInt16.max) else { throw KindleFailure.damagedKindleBook }
            let table = try readRecord(0)
            guard table.count >= 16, table.kindleMatches("HUFF", at: 0) else { throw KindleFailure.damagedKindleBook }
            let headerLength = table.kindleUInt32(at: 4)
            let prefixStart = table.kindleUInt32(at: 8)
            let boundsStart = table.kindleUInt32(at: 12)
            guard (16...table.count).contains(headerLength), prefixStart >= headerLength, boundsStart >= headerLength,
                  prefixStart + 256 * 4 <= table.count, boundsStart + 32 * 8 <= table.count else {
                throw KindleFailure.damagedKindleBook
            }
            prefixes = (0..<256).map { index in
                let value = table.kindleUInt32(at: prefixStart + 4 * index)
                return Prefix(final: value & 0x80 != 0, length: value & 0x1F, maximum: UInt32(value >> 8))
            }
            bounds = (0..<32).map { index in
                let offset = boundsStart + 8 * index
                return CodeBounds(minimum: UInt32(table.kindleUInt32(at: offset)),
                                  maximum: UInt32(table.kindleUInt32(at: offset + 4)))
            }
            var expectedCount: Int?
            var expectedWidth: Int?
            for index in 1..<recordCount {
                try Task.checkCancellation()
                let table = try readRecord(index)
                guard table.count >= 16, table.kindleMatches("CDIC", at: 0) else { throw KindleFailure.damagedKindleBook }
                let start = table.kindleUInt32(at: 4)
                let total = table.kindleUInt32(at: 8)
                let width = table.kindleUInt32(at: 12)
                guard (16...table.count).contains(start), width <= 24, total > entries.count,
                      total == (expectedCount ?? total), width == (expectedWidth ?? width) else {
                    throw KindleFailure.damagedKindleBook
                }
                guard total <= Self.entryLimit else { throw KindleFailure.publicationResourceLimit }
                expectedCount = total
                expectedWidth = width
                let count = min(1 << width, total - entries.count)
                guard start + 2 * count <= table.count else { throw KindleFailure.damagedKindleBook }
                for entry in 0..<count {
                    if entry.isMultiple(of: 1024) { try Task.checkCancellation() }
                    let offset = start + table.kindleUInt16(at: start + 2 * entry)
                    guard offset >= start + 2 * count, offset + 2 <= table.count else {
                        throw KindleFailure.damagedKindleBook
                    }
                    let definition = table.kindleUInt16(at: offset)
                    let size = definition & 0x7FFF
                    guard offset + 2 + size <= table.count else { throw KindleFailure.damagedKindleBook }
                    dictionaryBytes += size
                    guard dictionaryBytes <= Self.dictionaryLimit else { throw KindleFailure.publicationResourceLimit }
                    entries.append(Entry(bytes: table.subdata(in: (offset + 2)..<(offset + 2 + size)),
                                         isLiteral: definition & 0x8000 != 0))
                }
            }
            guard entries.count == expectedCount else { throw KindleFailure.damagedKindleBook }
        }

        /**
         * @brief 将霍夫曼编码的比特流解码为原始字节数据。
         *
         * @param bytes 霍夫曼压缩字节数据。
         * @return 解码后的字节流。
         * @throws KindleFailure 当码字非法、词典索引越界或输出超出记录上限时抛出错误。
         * @throws CancellationError 当任务被取消时抛出取消错误。
         */
        func decode(_ bytes: Data) throws -> Data {
            var output = Data()
            var offset = 0
            let length = bytes.count * 8
            var nextCancellationCheck = 0
            while offset < length {
                if offset >= nextCancellationCheck {
                    try Task.checkCancellation()
                    nextCancellationCheck = offset + 16 * 1024
                }
                let bits = Self.lookahead(in: bytes, at: offset)
                let prefix = prefixes[Int(bits >> 24)]
                var width = prefix.length
                guard width > 0 else { throw KindleFailure.damagedKindleBook }
                var maximum = prefix.maximum
                if !prefix.final {
                    while bits >> (32 - width) < bounds[width - 1].minimum {
                        guard width < 32 else { throw KindleFailure.damagedKindleBook }
                        width += 1
                    }
                    maximum = bounds[width - 1].maximum
                }
                offset += width
                if offset > length { break } // The final byte can contain padding shorter than a code.
                let value = bits >> (32 - width)
                guard maximum >= value, Int(maximum - value) < entries.count else {
                    throw KindleFailure.damagedKindleBook
                }
                let entry = try expand(Int(maximum - value))
                guard entry.count <= KindleCompression.textRecordLimit - output.count else {
                    throw KindleFailure.publicationResourceLimit
                }
                output.append(entry)
            }
            return output
        }

        /**
         * @brief 展开指定索引的 CDIC 词条，并在首次展开后将其缓存为字面条目。
         *
         * @param index 目标词条在 `entries` 中的索引。
         * @return 展开后的字面字节数据。
         * @throws KindleFailure 当检测到循环引用、递归深度达到上限（64）或词典缓存超限时抛出错误。
         */
        private func expand(_ index: Int) throws -> Data {
            let entry = entries[index]
            if entry.isLiteral { return entry.bytes }
            guard expanding.count < 64, expanding.insert(index).inserted else { throw KindleFailure.damagedKindleBook }
            defer { expanding.remove(index) }
            let expanded = try decode(entry.bytes)
            dictionaryBytes += expanded.count - entry.bytes.count
            guard dictionaryBytes <= Self.dictionaryLimit else { throw KindleFailure.publicationResourceLimit }
            entries[index] = Entry(bytes: expanded, isLiteral: true)
            return expanded
        }

        /**
         * @brief 从指定比特偏移处向前窥视最多 32 位大端无符号整数（不足高位右侧补零）。
         *
         * @param bytes 输入字节缓冲区。
         * @param offset 起始比特偏移量。
         * @return 左对齐的 32 位窥视窗口值。
         */
        private static func lookahead(in bytes: Data, at offset: Int) -> UInt32 {
            let start = offset / 8
            let end = min(start + 5, bytes.count)
            var window: UInt64 = 0
            for index in start..<end { window = (window << 8) | UInt64(bytes[index]) }
            window <<= (start + 5 - end) * 8
            return UInt32(truncatingIfNeeded: window >> (8 - offset % 8))
        }
    }
}
