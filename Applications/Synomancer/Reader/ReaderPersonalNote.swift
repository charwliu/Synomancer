import CryptoKit
import Foundation

/// Immutable revisions make retries idempotent and preserve edits made on two offline devices.
struct ReaderNoteRevision: Codable, Equatable, Identifiable, Sendable {
    struct Block: Codable, Equatable, Sendable {
        let id: UUID
        let start: Int
        let end: Int
    }

    static let maximumBodyBytes = 128 * 1024
    static let maximumPayloadBytes = 768 * 1024
    static let maximumBlocks = 4096

    let id: UUID
    let noteID: UUID
    let parents: [UUID]
    let title: String
    let createdAt: Date
    let modifiedAt: Date
    let formatVersion: Int
    let source: Data
    let sourceLength: Int
    let sourceDigest: Data
    let blocks: [Block]
    let aiAnswerBlocks: [ReaderAINoteAnswerBlock]?
    let gitCommit: String?
    let privateNote: Bool?

    var isPrivate: Bool { privateNote == true }

    var markdown: String { String(decoding: source, as: UTF8.self) }

    init(id: UUID = UUID(), noteID: UUID, parents: [ReaderNoteRevision], title: String, source: Data,
         gitCommit: String? = nil, privateNote: Bool = false, aiAnswer: ReaderAINoteAnswerBlock? = nil) throws {
        guard source.count <= Self.maximumBodyBytes, title.utf8.count <= 4096 else {
            throw ReaderNoteError.tooLarge
        }
        let source = Data(source)
        self.id = id
        self.noteID = noteID
        self.parents = parents.map(\.id).sorted { $0.uuidString < $1.uuidString }
        self.title = title
        modifiedAt = .now
        createdAt = parents.map(\.createdAt).min() ?? modifiedAt
        formatVersion = 1
        self.source = source
        self.privateNote = (parents.first?.isPrivate ?? privateNote) ? true : nil
        self.gitCommit = gitCommit ?? parents.first.flatMap { $0.source == source ? $0.gitCommit : nil }
        sourceLength = source.count
        sourceDigest = Data(SHA256.hash(data: source))
        blocks = try Self.makeBlocks(source: source, previous: parents.first)
        var preserved: [ReaderAINoteAnswerBlock] = parents.first.map { previous in
            let answers = previous.aiAnswerBlocks ?? []
            if aiAnswer != nil, source.starts(with: previous.source) { return answers }
            return ReaderAINoteAnswerBlock.preserving(answers, from: previous.source, in: source)
        } ?? []
        if let aiAnswer { preserved.append(aiAnswer) }
        aiAnswerBlocks = preserved.isEmpty ? nil : preserved
        try validate()
    }

    func validate() throws {
        guard formatVersion == 1, title.utf8.count <= 4096,
              gitCommit.map(Self.isGitCommit) ?? true,
              sourceLength == source.count, source.count <= Self.maximumBodyBytes,
              String(data: source, encoding: .utf8) != nil, sourceDigest == Data(SHA256.hash(data: source)),
              !parents.contains(id), Set(parents).count == parents.count, parents.count <= 128,
              blocks.count <= Self.maximumBlocks, Set(blocks.map(\.id)).count == blocks.count
        else { throw ReaderFailure.invalidCloudData }

        let ranges = Self.blockRanges(in: source)
        guard ranges.count == blocks.count,
              zip(ranges, blocks).allSatisfy({ $0.lowerBound == $1.start && $0.upperBound == $1.end })
        else { throw ReaderFailure.invalidCloudData }
        let answers = aiAnswerBlocks ?? []
        guard answers.count <= Self.maximumBlocks, Set(answers.map(\.operation)).count == answers.count else {
            throw ReaderFailure.invalidCloudData
        }
        var end = 0
        for answer in answers {
            guard answer.noteBytes.lowerBound >= end, answer.validates(in: source) else {
                throw ReaderFailure.invalidCloudData
            }
            end = answer.noteBytes.upperBound
        }
    }

    static func isGitCommit(_ value: String) -> Bool {
        [40, 64].contains(value.utf8.count) && value.utf8.allSatisfy {
            (48...57).contains($0) || (97...102).contains($0)
        }
    }

    /// Blank lines delimit the first version of the source map. Delimiters stay in the original bytes.
    private static func blockRanges(in source: Data) -> [Range<Int>] {
        var result: [Range<Int>] = []
        var first: Int?
        var end = 0
        var lineStart = 0
        var hasContent = false
        func finishLine(at lineEnd: Int) {
            if hasContent {
                if first == nil { first = lineStart }
                end = lineEnd
            } else if let start = first {
                result.append(start..<end)
                first = nil
            }
            lineStart = lineEnd
            hasContent = false
        }

        for (index, byte) in source.enumerated() {
            if byte == 10 || (byte == 13 && (index + 1 == source.count || source[index + 1] != 10)) {
                finishLine(at: index + 1)
            } else if byte != 9 && byte != 13 && byte != 32 {
                hasContent = true
            }
        }
        if lineStart < source.count { finishLine(at: source.count) }
        if let first { result.append(first..<end) }
        return result
    }

    private static func makeBlocks(source: Data, previous: Self?) throws -> [Block] {
        let ranges = blockRanges(in: source)
        guard ranges.count <= maximumBlocks else { throw ReaderNoteError.tooLarge }
        var known: [Data: [UUID]] = [:]
        if let previous {
            for block in previous.blocks.reversed() {
                known[previous.source.subdata(in: block.start..<block.end), default: []].append(block.id)
            }
        }
        return ranges.map { range in
            let bytes = source.subdata(in: range)
            return Block(id: known[bytes]?.popLast() ?? UUID(), start: range.lowerBound, end: range.upperBound)
        }
    }
}

struct ReaderPersonalNote: Identifiable, Sendable {
    let id: UUID
    let versions: [ReaderNoteRevision]

    var current: ReaderNoteRevision { versions[0] }

    static func grouped(_ revisions: [ReaderNoteRevision]) -> [Self] {
        Dictionary(grouping: revisions, by: \.noteID).compactMap { noteID, revisions in
            var superseded = Set<UUID>()
            let ids = Set(revisions.map(\.id))
            for revision in revisions {
                superseded.formUnion(revision.parents.filter { ids.contains($0) })
            }
            let versions = revisions.filter { !superseded.contains($0.id) }.sorted {
                if $0.modifiedAt != $1.modifiedAt { return $0.modifiedAt > $1.modifiedAt }
                return $0.id.uuidString < $1.id.uuidString
            }
            return versions.isEmpty ? nil : Self(id: noteID, versions: versions)
        }.sorted {
            if $0.current.modifiedAt != $1.current.modifiedAt { return $0.current.modifiedAt > $1.current.modifiedAt }
            return $0.id.uuidString < $1.id.uuidString
        }
    }
}

enum ReaderNoteError: LocalizedError {
    case tooLarge, unavailable, versionsChanged

    var errorDescription: String? {
        switch self {
        case .tooLarge: String(localized: "This note is too large to save. Split it into smaller notes.")
        case .unavailable: String(localized: "This note version is unavailable.")
        case .versionsChanged: String(localized: "The note versions changed. Review the available versions and try again.")
        }
    }
}
