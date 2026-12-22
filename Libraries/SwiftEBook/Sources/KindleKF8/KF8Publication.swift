import BookCompression
import EBookStyles
import PublicationCore
import KindleCore
import Foundation

/// Reconstructs the reading order directly from KF8 records and retains the
/// byte ranges from which each part of a chapter was assembled.
public struct KF8Publication: Sendable {
    public struct Location: Equatable, Sendable {
        public init(section: Int, byte: Int) {
            self.section = section
            self.byte = byte
        }

        public let section: Int
        public let byte: Int
    }

    public struct OutlineItem: Sendable {
        public let id: Int
        public let parent: Int?
        public let title: String
        public let location: Location?
    }

    public struct Section: Sendable {
        public let id: String
        public let isLinear: Bool
        public let byteCount: Int
        fileprivate let source: Range<Int>
        fileprivate let segments: [Segment]
    }

    public struct Chapter: FragmentSource {
        public let bytes: Data
        public let encoding: KindleFile.Encoding
        public let spineID: String
        fileprivate let skeletonStart: Int
        fileprivate let segments: [Segment]

        public var text: String { encoding.decode(bytes) }

        public func fragmentMarkup(from offset: Int) -> String? {
            guard offset >= 0, let segment = segments.first(where: {
                $0.reconstructedStart <= offset && offset < $0.reconstructedEnd
            }), segment.fragment != nil else { return nil }
            let end = min(segment.reconstructedEnd, offset + 16 * 1024)
            return encoding.decode(bytes.subdata(in: offset..<end))
        }

        public var firstFragmentByte: Int? { segments.first { $0.fragment != nil }?.reconstructedStart }

        public func source(at byte: Int, affinity: TextAffinity) -> KF8SourcePoint? {
            guard (0...bytes.count).contains(byte),
                  let segment = segments.first(where: {
                      byte < $0.reconstructedEnd || (affinity == .before && byte == $0.reconstructedEnd)
                  }) ?? segments.last else { return nil }
            return segment.sourcePoint(at: byte, skeletonStart: skeletonStart)
        }

        public func reconstructedByte(at point: KF8SourcePoint, affinity: TextAffinity) -> Int? {
            var boundary: Int?
            for segment in segments where segment.fragment?.id == point.fragmentID {
                let source = segment.source
                let start = segment.fragment?.source.lowerBound ?? skeletonStart
                guard (source.lowerBound...source.upperBound).contains(point.originalByte),
                      point.originalByte - start == point.byteInPart else { continue }
                let byte = segment.reconstructedStart + point.originalByte - source.lowerBound
                if affinity == .before ? point.originalByte > source.lowerBound : point.originalByte < source.upperBound {
                    return byte
                }
                boundary = byte
            }
            return boundary
        }

        public func markup() throws -> EBookMarkup.Node {
            do {
                return try EBookMarkup.readChapter(Data(text.utf8),
                    mediaType: encoding == .utf8 ? "application/xhtml+xml" : "text/html")
            } catch PublicationReadError.invalidPackage {
                throw KindleFailure.damagedKindleBook
            } catch PublicationReadError.resourceLimit {
                throw KindleFailure.publicationResourceLimit
            }
        }
    }

    fileprivate struct Segment: Sendable {
        let source: Range<Int>
        let fragment: Fragment?
        var reconstructedStart: Int = 0

        var reconstructedEnd: Int { reconstructedStart + source.count }

        func sourcePoint(at byte: Int, skeletonStart: Int) -> KF8SourcePoint {
            let original = source.lowerBound + byte - reconstructedStart
            return KF8SourcePoint(originalByte: original, fragmentID: fragment?.id,
                                        byteInPart: original - (fragment?.source.lowerBound ?? skeletonStart))
        }
    }

    fileprivate struct Fragment: Sendable {
        let id: Int
        let insertAt: Int
        let source: Range<Int>
    }

    private struct FragmentLocation: Sendable {
        let section: Int
        let segments: [Segment]
    }

    private static let resourceLimit = 48 * 1024 * 1024
    private let file: KindleFile
    private let recordEnds: [Int]
    private let flows: [Range<Int>]
    private let fragments: [Int: FragmentLocation]
    public let sections: [Section]
    public let outline: [OutlineItem]
    public var headerRecord: Int { file.headerRecord }
    public var language: String? { file.language }
    public var readingDirection: String? { file.readingDirection }

    public init(file: KindleFile) throws {
        self.file = file
        guard let records = file.kf8Records, let skeletonIndex = records.skeleton, let fragmentIndex = records.fragments else {
            throw KindleFailure.damagedKindleBook
        }
        let skeletons = try KindleIndex(at: skeletonIndex, in: file).entries
        let fragmentRows = try KindleIndex(at: fragmentIndex, in: file).entries
        guard !skeletons.isEmpty else { throw KindleFailure.damagedKindleBook }
        guard skeletons.count <= 20_000 else { throw KindleFailure.publicationResourceLimit }
        var ends: [Int] = []
        try file.readTextRecords { range, _ in ends.append(range.upperBound) }
        recordEnds = ends
        let flows = try Self.readFlows(records, file: file, textEnd: ends.last ?? 0)
        self.flows = flows
        let (sections, fragments) = try Self.makeSections(skeletons: skeletons, fragmentRows: fragmentRows, text: flows[0])
        self.sections = sections
        self.fragments = fragments
        var outline: [OutlineItem] = []
        if let navigation = records.navigation {
            do {
                let index = try KindleIndex(at: navigation, in: file)
                outline = Self.makeOutline(index, fragments: fragments)
            } catch KindleFailure.damagedKindleBook {
                // A broken optional outline does not make readable chapters unavailable.
            }
        }
        self.outline = outline
    }

    public func chapter(at index: Int) throws -> Chapter {
        guard sections.indices.contains(index) else { throw KindleFailure.damagedKindleBook }
        let section = sections[index]
        let source = try data(in: section.source)
        var result = Data()
        result.reserveCapacity(section.byteCount)
        for segment in section.segments {
            let start = segment.source.lowerBound - section.source.lowerBound
            result.append(source[start..<(start + segment.source.count)])
        }
        return Chapter(bytes: result, encoding: file.encoding, spineID: spineID(of: section),
                       skeletonStart: section.source.lowerBound, segments: section.segments)
    }

    public func spineID(of section: Section) -> String { "kf8:1:\(headerRecord):\(section.id)" }

    public func location(for link: String) -> Location? {
        let components = link.split(separator: ":", omittingEmptySubsequences: false)
        guard components.count == 6, components[0] == "kindle", components[1] == "pos",
              components[2] == "fid", components[4] == "off", let id = Self.base32(components[3]),
              let offset = Self.base32(components[5]) else { return nil }
        return Self.location(fragment: id, offset: offset, in: fragments)
    }

    public func source(at location: Location) -> KF8SourcePoint? {
        guard sections.indices.contains(location.section) else { return nil }
        let section = sections[location.section]
        guard (0...section.byteCount).contains(location.byte),
              let segment = section.segments.first(where: { location.byte < $0.reconstructedEnd }) ?? section.segments.last else {
            return nil
        }
        return segment.sourcePoint(at: location.byte, skeletonStart: section.source.lowerBound)
    }

    public func resource(for reference: String, limit: Int = 48 * 1024 * 1024) throws -> Data? {
        switch ResourceAddress(reference) {
        case .embed(let index):
            return try file.resource(at: index - 1, limit: limit)
        case .flow(let index) where flows.indices.contains(index):
            return try data(in: flows[index], limit: limit)
        default:
            return nil
        }
    }

    public static func styleResource(_ href: String) -> EBookReference? {
        switch ResourceAddress(href) {
        case .embed(let index): return EBookReference(path: "kindle:embed:" + String(index, radix: 32))
        case .flow(let index): return EBookReference(path: "kindle:flow:" + String(index, radix: 32))
        case nil: return nil
        }
    }

    public func stylesheet(for reference: String, limit: Int) throws -> String? {
        try resource(for: reference, limit: limit).map { file.encoding.decode($0) }
    }

    public func fontData(for reference: String, limit: Int) throws -> Data? {
        guard case .embed(let index) = ResourceAddress(reference) else { return nil }
        let maximum = min(max(0, limit), Self.resourceLimit)
        let record = try file.resource(at: index - 1, limit: maximum + 65_536)
        return try Self.decodedFont(record, limit: maximum)
    }

    public static func decodedFont(_ record: Data, limit: Int) throws -> Data? {
        guard record.kindleMatches("FONT", at: 0) else { return nil }
        guard record.count >= 24 else { throw KindleFailure.damagedKindleBook }
        let size = record.kindleUInt32(at: 4)
        let flags = record.kindleUInt32(at: 8)
        let start = record.kindleUInt32(at: 12)
        guard flags & ~3 == 0, (24..<record.count).contains(start), size > 0 else { throw KindleFailure.damagedKindleBook }
        guard size <= min(limit, Self.resourceLimit) else { throw KindleFailure.publicationResourceLimit }

        var payload = record.subdata(in: start..<record.count)
        if flags & 2 != 0 {
            let length = record.kindleUInt32(at: 16)
            let keyStart = record.kindleUInt32(at: 20)
            guard (24..<start).contains(keyStart), (1...(start - keyStart)).contains(length) else {
                throw KindleFailure.damagedKindleBook
            }
            let prefixLength = length == 16 ? 1024 : 1040
            for index in 0..<min(prefixLength, payload.count) { payload[index] ^= record[keyStart + index % length] }
        }
        if flags & 1 != 0 {
            guard let font = try BookDeflate.inflate(payload, size: size, zlibHeader: true) else {
                throw KindleFailure.damagedKindleBook
            }
            return font
        }
        guard payload.count == size else { throw KindleFailure.damagedKindleBook }
        return payload
    }

    private enum ResourceAddress {
        case embed(Int), flow(Int)

        init?(_ reference: String) {
            let address = reference.prefix(while: { $0 != "?" && $0 != "#" })
                .split(separator: ":", omittingEmptySubsequences: false)
            guard address.count == 3, address[0] == "kindle", let index = KF8Publication.base32(address[2]) else { return nil }
            switch address[1] {
            case "embed" where index > 0: self = .embed(index)
            case "flow": self = .flow(index)
            default: return nil
            }
        }
    }

    private func data(in range: Range<Int>, limit: Int = 48 * 1024 * 1024) throws -> Data {
        guard range.count <= min(limit, Self.resourceLimit) else { throw KindleFailure.publicationResourceLimit }
        guard !range.isEmpty else { return Data() }
        guard let textEnd = recordEnds.last, range.lowerBound >= 0, range.upperBound <= textEnd else {
            throw KindleFailure.damagedKindleBook
        }
        var lower = 0
        var upper = recordEnds.count
        while lower < upper {
            let middle = (lower + upper) / 2
            if recordEnds[middle] <= range.lowerBound { lower = middle + 1 } else { upper = middle }
        }
        return try file.withTextRecordReader { read in
            var data = Data()
            data.reserveCapacity(range.count)
            for index in lower..<recordEnds.count {
                let start = index > 0 ? recordEnds[index - 1] : 0
                let end = recordEnds[index]
                let record = try read(index)
                guard record.count == end - start else { throw KindleFailure.damagedKindleBook }
                let slice = max(range.lowerBound, start)..<min(range.upperBound, end)
                data.append(record[(slice.lowerBound - start)..<(slice.upperBound - start)])
                if end >= range.upperBound { break }
            }
            return data
        }
    }

    private static func readFlows(_ records: KindleFile.KF8Records, file: KindleFile,
                                  textEnd: Int) throws -> [Range<Int>] {
        // KindleGen uses an out-of-range FDST pointer on some single-flow books.
        guard records.flowCount > 1 else { return [0..<textEnd] }
        guard let position = records.flowTable else { throw KindleFailure.damagedKindleBook }
        let bytes = try file.record(at: position)
        guard bytes.count >= 12, bytes.kindleMatches("FDST", at: 0) else { throw KindleFailure.damagedKindleBook }
        let start = bytes.kindleUInt32(at: 4)
        let count = bytes.kindleUInt32(at: 8)
        guard count <= 20_000 else { throw KindleFailure.publicationResourceLimit }
        guard (12...bytes.count).contains(start), count == records.flowCount, count <= (bytes.count - start) / 8 else {
            throw KindleFailure.damagedKindleBook
        }
        var end = 0
        var flows: [Range<Int>] = []
        for index in 0..<count {
            let offset = start + index * 8
            let lower = bytes.kindleUInt32(at: offset)
            let upper = bytes.kindleUInt32(at: offset + 4)
            guard lower == end, lower <= upper, upper <= textEnd else { throw KindleFailure.damagedKindleBook }
            flows.append(lower..<upper)
            end = upper
        }
        return flows
    }

    private static func makeSections(skeletons: [KindleIndex.Entry], fragmentRows: [KindleIndex.Entry],
                                     text: Range<Int>) throws -> ([Section], [Int: FragmentLocation]) {
        var sections: [Section] = []
        var locations: [Int: FragmentLocation] = [:]
        var firstFragment = 0
        var previousEnd = text.lowerBound
        for (section, row) in skeletons.enumerated() {
            try Task.checkCancellation()
            guard let count = row.value(1), count <= fragmentRows.count - firstFragment,
                  let extent = row.tags[6], extent.count >= 2 else { throw KindleFailure.damagedKindleBook }
            let start = extent[0]
            let skeletonEnd = start + extent[1]
            guard start >= previousEnd, start < skeletonEnd, skeletonEnd <= text.upperBound else {
                throw KindleFailure.damagedKindleBook
            }
            let nextFragment = firstFragment + count
            var fragments: [Fragment] = []
            var rawEnd = skeletonEnd
            for row in fragmentRows[firstFragment..<nextFragment] {
                guard let insertion = decimal(row.name), insertion >= start, row.value(3) == section,
                      let id = row.value(4), let extent = row.tags[6], extent.count >= 2 else {
                    throw KindleFailure.damagedKindleBook
                }
                let lower = skeletonEnd + extent[0]
                let upper = lower + extent[1]
                guard lower >= rawEnd, upper <= text.upperBound else { throw KindleFailure.damagedKindleBook }
                fragments.append(Fragment(id: id, insertAt: insertion - start, source: lower..<upper))
                rawEnd = upper
            }
            guard rawEnd - start <= Self.resourceLimit else { throw KindleFailure.publicationResourceLimit }
            let (segments, length) = try splice(skeleton: start..<skeletonEnd, fragments: fragments)
            sections.append(Section(id: row.name, isLinear: count > 0, byteCount: length,
                                    source: start..<rawEnd, segments: segments))
            let byFragment = Dictionary(grouping: segments.compactMap { segment in
                segment.fragment.map { ($0.id, segment) }
            }, by: { $0.0 })
            for fragment in fragments {
                guard locations[fragment.id] == nil else { throw KindleFailure.damagedKindleBook }
                locations[fragment.id] = FragmentLocation(section: section, segments: byFragment[fragment.id]?.map(\.1) ?? [])
            }
            firstFragment = nextFragment
            previousEnd = rawEnd
        }
        guard firstFragment == fragmentRows.count else { throw KindleFailure.damagedKindleBook }
        return (sections, locations)
    }

    private static func splice(skeleton: Range<Int>, fragments: [Fragment]) throws -> ([Segment], Int) {
        var pieces = [Segment(source: skeleton, fragment: nil)]
        var length = skeleton.count
        var insertionIndex = 0
        var currentOffset = 0
        var spliceWork = 0
        for fragment in fragments {
            try Task.checkCancellation()
            let offset = fragment.insertAt
            guard (0...length).contains(offset) else { throw KindleFailure.damagedKindleBook }
            if fragment.source.isEmpty { continue }
            if offset < currentOffset {
                insertionIndex = 0
                currentOffset = 0
            }
            while insertionIndex < pieces.count, currentOffset + pieces[insertionIndex].source.count <= offset {
                currentOffset += pieces[insertionIndex].source.count
                insertionIndex += 1
                spliceWork += 1
            }
            // Normally only the remaining skeleton moves. Bound repeated edits near the start.
            spliceWork += pieces.count - insertionIndex
            guard spliceWork <= 4_000_000 else { throw KindleFailure.publicationResourceLimit }
            let inserted = Segment(source: fragment.source, fragment: fragment)
            if offset > currentOffset {
                let piece = pieces[insertionIndex]
                let split = piece.source.lowerBound + offset - currentOffset
                pieces[insertionIndex] = Segment(source: piece.source.lowerBound..<split, fragment: piece.fragment)
                let tail = Segment(source: split..<piece.source.upperBound, fragment: piece.fragment)
                pieces.insert(contentsOf: [inserted, tail], at: insertionIndex + 1)
                insertionIndex += 2
            } else {
                pieces.insert(inserted, at: insertionIndex)
                insertionIndex += 1
            }
            currentOffset = offset + fragment.source.count
            length += fragment.source.count
        }
        var start = 0
        for index in pieces.indices {
            pieces[index].reconstructedStart = start
            start += pieces[index].source.count
        }
        return (pieces, length)
    }

    private static func makeOutline(_ index: KindleIndex,
                                    fragments: [Int: FragmentLocation]) -> [OutlineItem] {
        index.entries.enumerated().compactMap { offset, row in
            guard let key = row.value(3), let title = index.strings[key]?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !title.isEmpty else { return nil }
            let parent = row.value(21).flatMap { $0 < offset ? $0 : nil }
            let destination = row.tags[6].flatMap { values in
                values.count >= 2 ? location(fragment: values[0], offset: values[1], in: fragments) : nil
            }
            return OutlineItem(id: offset, parent: parent, title: title, location: destination)
        }
    }

    private static func location(fragment id: Int, offset: Int, in fragments: [Int: FragmentLocation]) -> Location? {
        guard let fragment = fragments[id], let first = fragment.segments.first?.fragment else { return nil }
        let original = first.source.lowerBound + offset
        guard let span = fragment.segments.first(where: { $0.source.contains(original) }) else { return nil }
        return Location(section: fragment.section, byte: span.reconstructedStart + original - span.source.lowerBound)
    }

    private static func decimal(_ value: String) -> Int? {
        guard !value.isEmpty, value.utf8.allSatisfy({ (48...57).contains($0) }) else { return nil }
        return Int(value)
    }

    private static func base32(_ value: Substring) -> Int? {
        guard !value.isEmpty, value.utf8.count <= 10 else { return nil }
        var result = 0
        for byte in value.utf8 {
            let digit: Int
            switch byte {
            case 48...57: digit = Int(byte - 48)
            case 65...86: digit = Int(byte - 65) + 10
            case 97...118: digit = Int(byte - 97) + 10
            default: return nil
            }
            result = result * 32 + digit
        }
        return result <= Int(UInt32.max) ? result : nil
    }
}
