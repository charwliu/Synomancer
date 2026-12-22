import Foundation

/// Shared INDX records carry a TAGX schema, IDXT entry offsets and optional CNCX strings.
public struct KindleIndex {
    public struct Entry {
        public let name: String
        public let tags: [Int: [Int]]

        public func value(_ tag: Int) -> Int? { tags[tag]?.first }
    }

    private struct Tag {
        let number: Int
        let width: Int
        let mask: Int
        let control: Int
    }

    private struct Schema {
        let controlCount: Int
        let tags: [Tag]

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

    private static let entryLimit = 250_000
    private static let byteLimit = 48 * 1024 * 1024

    public let entries: [Entry]
    public let strings: [Int: String]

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
