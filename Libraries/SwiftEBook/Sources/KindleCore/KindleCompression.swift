import Foundation

public struct KindleCompression {
    public enum Kind: Int, Sendable {
        case uncompressed = 1
        case palmDOC = 2
        case huffman = 0x4448
    }

    private enum Decoder {
        case uncompressed
        case palmDOC
        case huffman(Huffman)
    }

    private static let textRecordLimit = 4 * 1024 * 1024
    private let decoder: Decoder

    public init(_ kind: Kind, dictionaryCount: Int, readDictionary: (Int) throws -> Data) throws {
        switch kind {
        case .uncompressed: decoder = .uncompressed
        case .palmDOC: decoder = .palmDOC
        case .huffman: decoder = .huffman(try Huffman(recordCount: dictionaryCount, readRecord: readDictionary))
        }
    }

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

    private final class Huffman {
        private struct Prefix {
            let final: Bool
            let length: Int
            let maximum: UInt32
        }

        private struct CodeBounds {
            let minimum: UInt32
            let maximum: UInt32
        }

        private struct Entry {
            var bytes: Data
            var isLiteral: Bool
        }

        private static let dictionaryLimit = 48 * 1024 * 1024
        private static let entryLimit = 1_048_576

        private let prefixes: [Prefix]
        private let bounds: [CodeBounds]
        private var entries: [Entry] = []
        private var dictionaryBytes = 0
        private var expanding: Set<Int> = []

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
