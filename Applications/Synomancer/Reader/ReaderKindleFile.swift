import CoreFoundation
import Foundation

/// The Palm database table is kept in memory. Payloads are read from the original
/// file by record number using a handle scoped to each read operation.
struct ReaderKindleFile: Sendable {
    struct KF8Records: Sendable {
        let skeleton: Int?
        let fragments: Int?
        let navigation: Int?
        let flowTable: Int?
        let flowCount: Int
    }

    enum Encoding: Int, Sendable {
        case windows1252 = 1252
        case utf8 = 65001

        func decode(_ bytes: Data) -> String {
            switch self {
            case .utf8:
                return String(decoding: bytes, as: UTF8.self)
            case .windows1252:
                if let decoded = String(data: bytes, encoding: .windowsCP1252) { return decoded }
                // The five unassigned values are retained as control characters, as in the web reader.
                let scalars = bytes.map(Self.windowsScalar)
                return String(String.UnicodeScalarView(scalars))
            }
        }

        static func windowsScalar(_ byte: UInt8) -> Unicode.Scalar {
            Unicode.Scalar((0x80...0x9F).contains(byte) ? windowsExtensions[Int(byte) - 0x80] : UInt32(byte))!
        }

        private static let windowsExtensions: [UInt32] = [
            0x20AC, 0x0081, 0x201A, 0x0192, 0x201E, 0x2026, 0x2020, 0x2021,
            0x02C6, 0x2030, 0x0160, 0x2039, 0x0152, 0x008D, 0x017D, 0x008F,
            0x0090, 0x2018, 0x2019, 0x201C, 0x201D, 0x2022, 0x2013, 0x2014,
            0x02DC, 0x2122, 0x0161, 0x203A, 0x0153, 0x009D, 0x017E, 0x0178
        ]
    }

    private struct Header: Sendable {
        let version: Int
        let encoding: Encoding
        let compression: ReaderKindleCompression.Kind
        let textLength: Int
        let textRecordCount: Int
        let trailingFlags: Int
        let huffmanRecord: Int
        let huffmanRecordCount: Int
        let resourceStart: Int?
        let secondHeader: Int?
        let title: String?
        let authors: [String]
        let language: String?
        let coverOffsets: [Int]
        let kf8Records: KF8Records?
        let isFixedLayout: Bool
        let originalResolution: CGSize?
        let readingDirection: String?

        init(_ bytes: Data, expectsKF8: Bool = false) throws {
            guard bytes.count >= 40, bytes.kindleMatches("MOBI", at: 16) else { throw ReaderFailure.damagedKindleBook }
            guard bytes.kindleUInt16(at: 12) == 0 else { throw ReaderFailure.protectedBook }
            let headerEnd = 16 + bytes.kindleUInt32(at: 20)
            let version = bytes.kindleUInt32(at: 36)
            guard (40...bytes.count).contains(headerEnd),
                  !expectsKF8 || version == 8, version != 8 || headerEnd >= 256 else {
                throw ReaderFailure.damagedKindleBook
            }
            guard (1...8).contains(version) else { throw ReaderFailure.unsupportedKindleVersion }
            guard let encoding = Encoding(rawValue: bytes.kindleUInt32(at: 28)) else {
                throw ReaderFailure.unsupportedKindleEncoding
            }
            guard let compression = ReaderKindleCompression.Kind(rawValue: bytes.kindleUInt16(at: 0)) else {
                throw ReaderFailure.unsupportedKindleCompression
            }
            self.version = version
            self.encoding = encoding
            self.compression = compression
            textLength = bytes.kindleUInt32(at: 4)
            textRecordCount = bytes.kindleUInt16(at: 8)
            guard textRecordCount > 0 else { throw ReaderFailure.damagedKindleBook }

            func field(_ offset: Int) -> Int? {
                offset + 4 <= headerEnd ? bytes.kindleUInt32(at: offset) : nil
            }
            trailingFlags = field(240) ?? 0
            huffmanRecord = field(112) ?? 0
            huffmanRecordCount = field(116) ?? 0
            resourceStart = field(108).flatMap(Self.recordIndex)
            kf8Records = version == 8 ? KF8Records(skeleton: field(252).flatMap(Self.recordIndex),
                                                  fragments: field(248).flatMap(Self.recordIndex),
                                                  navigation: field(244).flatMap(Self.recordIndex),
                                                  flowTable: field(192).flatMap(Self.recordIndex),
                                                  flowCount: field(196) ?? 0) : nil

            let titleStart = field(84) ?? 0
            let titleLength = field(88) ?? 0
            guard titleStart <= bytes.count, titleLength <= bytes.count - titleStart else {
                throw ReaderFailure.damagedKindleBook
            }
            let metadata = try Self.extendedMetadata(in: bytes, at: headerEnd, encoding: encoding,
                                                     enabled: (field(128) ?? 0) & 0x40 != 0)
            secondHeader = metadata.boundary.flatMap(Self.recordIndex)
            title = metadata.title ?? Self.metadataText(bytes, at: titleStart, length: titleLength, encoding: encoding)
            authors = metadata.authors
            language = metadata.language ?? field(92).flatMap(Self.languageIdentifier)
            coverOffsets = [metadata.cover, metadata.thumbnail].compactMap { $0.flatMap(Self.recordIndex) }
            isFixedLayout = metadata.fixedLayout?.lowercased() == "true"
            originalResolution = metadata.originalResolution.flatMap(Self.resolution)
            readingDirection = metadata.readingDirection?.lowercased()
        }

        private static func resolution(_ value: String) -> CGSize? {
            let fields = value.lowercased().split(separator: "x", omittingEmptySubsequences: false)
            guard fields.count == 2,
                  let width = Double(fields[0].trimmingCharacters(in: .whitespaces)),
                  let height = Double(fields[1].trimmingCharacters(in: .whitespaces)),
                  (1...32_768).contains(width), (1...32_768).contains(height) else { return nil }
            return CGSize(width: width, height: height)
        }

        private struct ExtendedMetadata {
            var boundary: Int?
            var title: String?
            var authors: [String] = []
            var language: String?
            var cover: Int?
            var thumbnail: Int?
            var fixedLayout: String?
            var originalResolution: String?
            var readingDirection: String?
        }

        private static func extendedMetadata(in bytes: Data, at start: Int, encoding: Encoding,
                                             enabled: Bool) throws -> ExtendedMetadata {
            var metadata = ExtendedMetadata()
            guard enabled else { return metadata }
            guard bytes.count - start >= 12, bytes.kindleMatches("EXTH", at: start) else {
                throw ReaderFailure.damagedKindleBook
            }
            let size = bytes.kindleUInt32(at: start + 4)
            let count = bytes.kindleUInt32(at: start + 8)
            guard (12...(bytes.count - start)).contains(size), count <= (size - 12) / 8 else {
                throw ReaderFailure.damagedKindleBook
            }
            let end = start + size
            var offset = start + 12
            for entry in 0..<count {
                if entry.isMultiple(of: 1024) { try Task.checkCancellation() }
                guard end - offset >= 8 else { throw ReaderFailure.damagedKindleBook }
                let type = bytes.kindleUInt32(at: offset)
                let length = bytes.kindleUInt32(at: offset + 4)
                guard (8...(end - offset)).contains(length) else { throw ReaderFailure.damagedKindleBook }
                let payload = offset + 8
                switch type {
                case 121:
                    guard length == 12, metadata.boundary == nil else { throw ReaderFailure.damagedKindleBook }
                    metadata.boundary = bytes.kindleUInt32(at: payload)
                case 201 where length == 12:
                    metadata.cover = bytes.kindleUInt32(at: payload)
                case 202 where length == 12:
                    metadata.thumbnail = bytes.kindleUInt32(at: payload)
                case 100, 122, 126, 503, 524, 527:
                    if let value = metadataText(bytes, at: payload, length: length - 8, encoding: encoding) {
                        if type == 100, metadata.authors.count < 64 { metadata.authors.append(value) }
                        if type == 122 { metadata.fixedLayout = value }
                        if type == 126 { metadata.originalResolution = value }
                        if type == 503 { metadata.title = value }
                        if type == 524, metadata.language == nil { metadata.language = String(value.prefix(128)) }
                        if type == 527 { metadata.readingDirection = value }
                    }
                default: break
                }
                offset += length
            }
            return metadata
        }

        private static func metadataText(_ bytes: Data, at offset: Int, length: Int, encoding: Encoding) -> String? {
            guard length > 0 else { return nil }
            var value = encoding.decode(bytes.subdata(in: offset..<(offset + min(length, 4096))))
            if value.contains("&") {
                // Decode references without interpreting markup in the metadata as elements.
                let escaped = value.replacingOccurrences(of: "<", with: "&lt;")
                let wrapped = Data("<html><body>\(escaped)</body></html>".utf8)
                value = (try? ReaderEPUBMarkup.readChapter(wrapped, mediaType: "text/html").rawText) ?? value
            }
            let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines.union(.controlCharacters))
            return trimmed.isEmpty ? nil : trimmed
        }

        private static func recordIndex(_ value: Int) -> Int? {
            value == Int(UInt32.max) ? nil : value
        }

        private static func languageIdentifier(_ code: Int) -> String? {
            let lcid = UInt32(code & 0xFFFF)
            guard lcid != 0 else { return nil }
            let isPrimaryOnly = lcid < 0x400
            guard let identifier = CFLocaleCreateLocaleIdentifierFromWindowsLocaleCode(kCFAllocatorDefault,
                                                                                       isPrimaryOnly ? lcid | 0x400 : lcid)
            else { return nil }
            let locale = Locale(identifier: identifier.rawValue as String)
            return isPrimaryOnly ? locale.language.languageCode?.identifier : locale.identifier.replacingOccurrences(of: "_", with: "-")
        }
    }

    private static let recordLimit = 48 * 1024 * 1024
    private static let expandedKF8Limit = 1536 * 1024 * 1024

    private let file: URL
    private let offsets: [UInt64]
    private let header: Header
    private let resourceStart: Int?
    let format: ReaderFormat
    let headerRecord: Int
    var usesKF8: Bool { header.version == 8 }
    var encoding: Encoding { header.encoding }
    var language: String? { header.language }
    var readingDirection: String? { header.readingDirection }
    var isFixedLayout: Bool { header.isFixedLayout }
    var originalResolution: CGSize? { header.originalResolution }
    var kf8Records: KF8Records? { header.kf8Records }
    var recordCount: Int { offsets.count - 1 - headerRecord }

    @concurrent
    static func validateForImport(file: URL, format: ReaderFormat) async throws -> ReaderPublicationMetadata {
        let book = try Self(file: file)
        guard book.format == format else { throw ReaderFailure.damagedKindleBook }
        if book.usesKF8 {
            let publication = try ReaderKF8Publication(file: book)
            guard let first = publication.sections.firstIndex(where: \.isLinear) ?? publication.sections.indices.first else {
                throw ReaderFailure.damagedKindleBook
            }
            _ = try publication.chapter(at: first).markup()
        } else {
            let publication = try ReaderMOBI6Publication(file: book)
            _ = try publication.chapter(at: publication.spine.firstIndex(where: \.isLinear) ?? 0)
        }
        try Task.checkCancellation()
        return try book.metadata()
    }

    init(file: URL) throws {
        self.file = file
        let input = try FileHandle(forReadingFrom: file)
        defer { try? input.close() }
        let end = try input.seekToEnd()
        let prefix = try Self.read(input, at: 0, count: 78)
        guard prefix.kindleMatches("BOOKMOBI", at: 60) else { throw ReaderFailure.damagedKindleBook }
        let count = prefix.kindleUInt16(at: 76)
        let tableEnd = UInt64(78 + count * 8)
        guard count > 1, tableEnd <= end else { throw ReaderFailure.damagedKindleBook }
        let table = try Self.read(input, at: 78, count: count * 8)
        var offsets: [UInt64] = []
        offsets.reserveCapacity(count + 1)
        for index in 0..<count {
            let position = UInt64(table.kindleUInt32(at: index * 8))
            guard position >= (offsets.last ?? tableEnd), position <= end else { throw ReaderFailure.damagedKindleBook }
            offsets.append(position)
        }
        offsets.append(end)
        self.offsets = offsets

        let primary = try Header(Self.record(0, from: input, offsets: offsets))
        guard primary.textRecordCount < count else { throw ReaderFailure.damagedKindleBook }
        format = primary.version == 8 ? .azw3 : .mobi
        resourceStart = primary.resourceStart
        if primary.version != 8, let secondary = primary.secondHeader {
            guard secondary > primary.textRecordCount, secondary < count else { throw ReaderFailure.damagedKindleBook }
            let selected = try Header(Self.record(secondary, from: input, offsets: offsets), expectsKF8: true)
            guard selected.textRecordCount < count - secondary else { throw ReaderFailure.damagedKindleBook }
            headerRecord = secondary
            header = selected
        } else {
            headerRecord = 0
            header = primary
        }
    }

    /// The reported ranges are offsets in the decoded original, before character decoding.
    /// A UTF-8 sequence may span several records.
    func readTextRecords(_ consume: (Range<Int>, Data) throws -> Void) throws {
        let limit = usesKF8 ? Self.expandedKF8Limit : Self.recordLimit
        guard header.textLength <= limit else { throw ReaderFailure.publicationResourceLimit }
        var end = 0
        try withTextRecordReader { read in
            for index in 0..<header.textRecordCount {
                let decoded = try read(index)
                guard decoded.count <= limit - end else { throw ReaderFailure.publicationResourceLimit }
                let next = end + decoded.count
                try consume(end..<next, decoded)
                end = next
            }
        }
        guard end > 0, end >= header.textLength else { throw ReaderFailure.damagedKindleBook }
    }

    func withTextRecordReader<T>(_ operation: ((Int) throws -> Data) throws -> T) throws -> T {
        let input = try FileHandle(forReadingFrom: file)
        defer { try? input.close() }
        let compression = try ReaderKindleCompression(header.compression, dictionaryCount: header.huffmanRecordCount) { index in
            try Self.record(headerRecord + header.huffmanRecord + index, from: input, offsets: offsets)
        }
        return try operation { index in
            try Task.checkCancellation()
            guard (0..<header.textRecordCount).contains(index) else { throw ReaderFailure.damagedKindleBook }
            let record = try Self.record(headerRecord + index + 1, from: input, offsets: offsets)
            return try compression.decode(try Self.textPayload(in: record, flags: header.trailingFlags))
        }
    }

    func record(at index: Int) throws -> Data {
        try Task.checkCancellation()
        guard (0..<recordCount).contains(index) else { throw ReaderFailure.damagedKindleBook }
        let input = try FileHandle(forReadingFrom: file)
        defer { try? input.close() }
        return try Self.record(headerRecord + index, from: input, offsets: offsets)
    }

    func resource(at index: Int, limit: Int) throws -> Data {
        try Task.checkCancellation()
        guard let resourceStart, index >= 0, index < offsets.count - 1 - resourceStart else {
            throw ReaderFailure.damagedKindleBook
        }
        let input = try FileHandle(forReadingFrom: file)
        defer { try? input.close() }
        return try Self.record(resourceStart + index, from: input, offsets: offsets, limit: min(limit, Self.recordLimit))
    }

    func fixedLayoutSpineRecord() throws -> Data? {
        let input = try FileHandle(forReadingFrom: file)
        defer { try? input.close() }
        let start = max(headerRecord + 1, resourceStart ?? headerRecord + 1)
        guard start < offsets.count - 1 else { return nil }
        for index in start..<(offsets.count - 1) {
            try Task.checkCancellation()
            guard offsets[index + 1] - offsets[index] >= 16 else { continue }
            let prefix = try Self.read(input, at: offsets[index], count: 4)
            if prefix.kindleMatches("RESC", at: 0) {
                return try Self.record(index, from: input, offsets: offsets, limit: 4 * 1024 * 1024)
            }
        }
        return nil
    }

    func metadata() throws -> ReaderPublicationMetadata {
        var cover: Data?
        if let resourceStart {
            let input = try FileHandle(forReadingFrom: file)
            defer { try? input.close() }
            for offset in header.coverOffsets {
                try Task.checkCancellation()
                let resource = try? Self.record(resourceStart + offset, from: input, offsets: offsets, limit: 8 * 1024 * 1024)
                if let preview = resource.flatMap(ReaderPublicationMetadata.makeCoverPreview) {
                    cover = preview
                    break
                }
            }
        }
        return ReaderPublicationMetadata(title: header.title, author: header.authors.joined(separator: ", "),
                                         language: header.language, coverPreview: cover)
    }

    private static func record(_ index: Int, from file: FileHandle, offsets: [UInt64],
                               limit: Int = recordLimit) throws -> Data {
        guard index >= 0, index < offsets.count - 1 else { throw ReaderFailure.damagedKindleBook }
        let length = offsets[index + 1] - offsets[index]
        guard length <= UInt64(limit) else { throw ReaderFailure.publicationResourceLimit }
        return try read(file, at: offsets[index], count: Int(length))
    }

    private static func read(_ file: FileHandle, at offset: UInt64, count: Int) throws -> Data {
        guard count > 0 else { return Data() }
        try file.seek(toOffset: offset)
        guard let data = try file.read(upToCount: count), data.count == count else { throw ReaderFailure.damagedKindleBook }
        return data
    }

    private static func textPayload(in record: Data, flags: Int) throws -> Data {
        var end = record.count
        for _ in 0..<(flags >> 1).nonzeroBitCount {
            var length = 0
            var width = 0
            for index in stride(from: end - 1, through: max(0, end - 4), by: -1) {
                let byte = record[index]
                length |= Int(byte & 0x7F) << (width * 7)
                width += 1
                if byte & 0x80 != 0 { break }
            }
            guard width > 0, length >= width, length <= end else { throw ReaderFailure.damagedKindleBook }
            end -= length
        }
        if flags & 1 != 0 {
            guard end > 0 else { throw ReaderFailure.damagedKindleBook }
            let length = 1 + Int(record[end - 1] & 3)
            guard length <= end else { throw ReaderFailure.damagedKindleBook }
            end -= length
        }
        return record.prefix(end)
    }
}

extension Data {
    // Callers validate the enclosing table or header before reading fixed-width fields.
    fileprivate func kindleInteger(at offset: Int, width: Int) -> Int {
        (offset..<(offset + width)).reduce(0) { ($0 << 8) | Int(self[$1]) }
    }

    func kindleUInt16(at offset: Int) -> Int { kindleInteger(at: offset, width: 2) }
    func kindleUInt32(at offset: Int) -> Int { kindleInteger(at: offset, width: 4) }

    func kindleMatches(_ marker: String, at offset: Int) -> Bool {
        let bytes = marker.utf8
        return startIndex <= offset && offset <= endIndex && bytes.count <= endIndex - offset
            && self[offset..<(offset + bytes.count)].elementsEqual(bytes)
    }
}
