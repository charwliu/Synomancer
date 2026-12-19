import CryptoKit
import Foundation

enum ReaderNoteAppendHistory: Codable, Equatable, Sendable {
    case append(base: UUID, observed: [UUID]?)
    case merge(base: UUID, operations: [UUID])

    var baseID: UUID {
        switch self {
        case .append(let base, _), .merge(let base, _): base
        }
    }
}

/// Immutable revisions make retries idempotent and preserve edits made on two offline devices.
struct ReaderNoteRevision: Codable, Equatable, Identifiable, Sendable {
    struct Block: Codable, Equatable, Sendable {
        let id: UUID
        let start: Int
        let end: Int
    }

    static let maximumBodyBytes = 128 * 1024
    static let maximumTitleBytes = 4 * 1024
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
    let aiSourceBindings: [ReaderAINoteSourceBinding]?
    let assemblySources: [ReaderAssembly.Source]?
    let comparisonSources: [ReaderComparison.Reference]?
    let excerpts: [ReaderNoteExcerpt]?
    let wikiLinkBindings: [ReaderNoteLinkBinding]?
    let embedBindings: [ReaderNoteEmbedBinding]?
    let appendHistory: ReaderNoteAppendHistory?
    let gitCommit: String?
    let privateNote: Bool?

    var isPrivate: Bool { privateNote == true }

    var hasUnmappedAssembly: Bool {
        guard source.range(of: Data(ReaderAssembly.Source.marker.utf8)) != nil else { return false }
        let count = markdown.split(whereSeparator: \.isNewline).filter { $0.hasPrefix(ReaderAssembly.Source.marker) }.count
        return count > (assemblySources ?? []).filter { $0.passage(in: source) != nil }.count
    }

    var markdown: String { String(decoding: source, as: UTF8.self) }

    init(id: UUID = UUID(), noteID: UUID, parents: [ReaderNoteRevision], title: String, source: Data,
         gitCommit: String? = nil, privateNote: Bool = false, aiAnswer: ReaderAINoteAnswerBlock? = nil,
         appendingTo appendedParent: ReaderNoteRevision? = nil, excerpt: ReaderNoteExcerpt? = nil,
         confirming wikiLink: ReaderNoteLinkBinding? = nil, replacingBinding: Bool = false,
         restoringLinkBindingsFrom snapshot: Self? = nil, embedding associations: [ReaderNoteEmbedBinding] = [],
         updatingExcerpt: ReaderNoteExcerpt? = nil, bindingAISource: ReaderAINoteSourceBinding? = nil,
         comparison: [ReaderComparison.Reference]? = nil, assembly: [ReaderAssembly.Source] = [],
         restoringAssembly: [ReaderAssembly.Source]? = nil) throws {
        guard source.count <= Self.maximumBodyBytes else { throw ReaderNoteError.bodyTooLarge(source.count) }
        let titleBytes = title.utf8.count
        guard titleBytes <= Self.maximumTitleBytes else {
            throw ReaderNoteError.titleTooLarge(titleBytes)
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
        appendHistory = appendedParent.map { parent in
            let observed: [UUID]?
            if case .merge = parent.appendHistory { observed = parent.parents }
            else { observed = nil }
            return .append(base: parent.appendHistory?.baseID ?? parent.id, observed: observed)
        }
        sourceLength = source.count
        sourceDigest = Data(SHA256.hash(data: source))
        let blockMap = try Self.makeBlocks(source: source, previous: parents.first)
        blocks = blockMap
        var bindings: [ReaderNoteLinkBinding] = parents.first.map {
            if appendedParent != nil { return ReaderNoteLinkBinding.preservingAppend(from: $0, in: source) }
            return ReaderNoteLinkBinding.preserving($0.wikiLinkBindings ?? [], from: $0, in: source, editedBlocks: blockMap)
        } ?? []
        if let snapshot {
            guard snapshot.noteID == noteID, snapshot.source == source, snapshot.isPrivate == (self.privateNote == true) else {
                throw ReaderNoteError.versionsChanged
            }
            bindings = snapshot.wikiLinkBindings ?? []
        }
        if let wikiLink {
            if let existing = bindings.firstIndex(where: { $0.noteBytes == wikiLink.noteBytes }) {
                guard replacingBinding || bindings[existing] == wikiLink else { throw ReaderNoteError.versionsChanged }
                bindings[existing] = wikiLink
            } else {
                bindings.append(wikiLink)
            }
        }
        wikiLinkBindings = bindings.isEmpty ? nil : bindings.sorted { $0.noteBytes.lowerBound < $1.noteBytes.lowerBound }
        let inheritedEmbeds = snapshot?.embedBindings ?? (snapshot == nil
            ? parents.first.map { ReaderNoteEmbedBinding.preserving(from: $0, in: source, editedBlocks: blockMap) } : nil)
        var embeds = Dictionary(uniqueKeysWithValues: (inheritedEmbeds ?? []).map { ($0.noteBytes, $0) })
        for association in associations where embeds[association.noteBytes] == nil { embeds[association.noteBytes] = association }
        embedBindings = embeds.isEmpty ? nil : embeds.values.sorted { $0.noteBytes.lowerBound < $1.noteBytes.lowerBound }
        var preserved: [ReaderAINoteAnswerBlock] = parents.first.map { previous in
            let answers = previous.aiAnswerBlocks ?? []
            if aiAnswer != nil || excerpt != nil, source.starts(with: previous.source) { return answers }
            return ReaderAINoteAnswerBlock.preserving(answers, from: previous.source, in: source)
        } ?? []
        if let aiAnswer { preserved.append(aiAnswer) }
        aiAnswerBlocks = preserved.isEmpty ? nil : preserved
        var sources = ReaderAINoteSourceBinding.preserving(parents.first?.aiSourceBindings, in: preserved)
        if let bindingAISource {
            sources.removeAll { $0.key == bindingAISource.key }
            sources.append(bindingAISource)
        }
        aiSourceBindings = sources.isEmpty ? nil : sources
        var kept: [ReaderNoteExcerpt] = parents.first.map { previous in
            let excerpts = previous.excerpts ?? []
            if aiAnswer != nil || excerpt != nil, source.starts(with: previous.source) { return excerpts }
            return ReaderNoteExcerpt.preserving(excerpts, from: previous.source, in: source)
        } ?? []
        if let updatingExcerpt {
            guard let index = kept.firstIndex(where: { $0.id == updatingExcerpt.id }) else {
                throw ReaderNoteError.versionsChanged
            }
            kept[index] = updatingExcerpt
        }
        if let excerpt { kept.append(excerpt) }
        let prior = snapshot ?? parents.first
        let inherited = prior.map { parent in
            (parent.assemblySources ?? []).map { $0.relocated(from: parent.source, to: source) }
        } ?? []
        assemblySources = restoringAssembly ?? (inherited.isEmpty && assembly.isEmpty ? nil : inherited + assembly)
        comparisonSources = comparison ?? (snapshot ?? parents.first)?.comparisonSources
        excerpts = kept.isEmpty ? nil : kept
        try validate()
    }

    init(merging base: Self, parents: [UUID], operations: [UUID], source: Data,
         answers: [ReaderAINoteAnswerBlock], modifiedAt: Date) throws {
        guard source.count <= Self.maximumBodyBytes, parents.count <= Self.maximumParents else { throw ReaderNoteError.tooLarge }
        let id = Self.mergeID(noteID: base.noteID, base: base.id, operations: operations)
        self.id = id
        noteID = base.noteID
        self.parents = parents.sorted { $0.uuidString < $1.uuidString }
        title = base.title
        createdAt = base.createdAt
        self.modifiedAt = modifiedAt
        formatVersion = base.formatVersion
        self.source = source
        sourceLength = source.count
        sourceDigest = Data(SHA256.hash(data: source))
        blocks = try Self.makeBlocks(source: source, previous: base, deterministicSeed: id)
        let bindings = ReaderNoteLinkBinding.preservingAppend(from: base, in: source)
        wikiLinkBindings = bindings.isEmpty ? nil : bindings
        let embeds = ReaderNoteEmbedBinding.preservingAppend(from: base, in: source)
        embedBindings = embeds.isEmpty ? nil : embeds
        aiAnswerBlocks = answers
        aiSourceBindings = base.aiSourceBindings
        // The same merge ID can also be computed by a client using first-page OCR anchors.
        assemblySources = base.assemblySources?.map { $0.relocated(from: base.source, to: source) }
        comparisonSources = base.comparisonSources
        excerpts = base.excerpts?.map(\.withoutOCRContinuation)
        appendHistory = .merge(base: base.id, operations: operations)
        gitCommit = nil
        privateNote = base.privateNote
        try validate()
    }

    static let maximumParents = 128

    static func recoveredNoteID(for revisionID: UUID) -> UUID {
        deterministicUUID(Data("reader-recovered-note/1/\(revisionID.uuidString)".utf8))
    }

    init(recovering original: Self) {
        noteID = Self.recoveredNoteID(for: original.id)
        id = Self.deterministicUUID(Data("reader-recovered-revision/1/\(original.id.uuidString)".utf8))
        parents = []
        title = original.title
        createdAt = original.createdAt
        modifiedAt = original.modifiedAt
        formatVersion = original.formatVersion
        source = original.source
        sourceLength = original.sourceLength
        sourceDigest = original.sourceDigest
        blocks = original.blocks
        aiAnswerBlocks = original.aiAnswerBlocks
        aiSourceBindings = original.aiSourceBindings
        assemblySources = original.assemblySources
        comparisonSources = original.comparisonSources
        excerpts = original.excerpts
        wikiLinkBindings = original.wikiLinkBindings
        embedBindings = original.embedBindings
        appendHistory = nil
        gitCommit = nil
        privateNote = original.privateNote
    }

    private static func mergeID(noteID: UUID, base: UUID, operations: [UUID]) -> UUID {
        // The domain identifies the merge format. UUID fields are fixed at 16 bytes; the list has its own length.
        var key = Data("reader-note-append-merge/1".utf8)
        for value in [noteID, base] { withUnsafeBytes(of: value.uuid) { key.append(contentsOf: $0) } }
        withUnsafeBytes(of: UInt64(operations.count).bigEndian) { key.append(contentsOf: $0) }
        for operation in operations { withUnsafeBytes(of: operation.uuid) { key.append(contentsOf: $0) } }
        return deterministicUUID(key)
    }

    private static func deterministicUUID(_ key: Data) -> UUID {
        var bytes = Array(SHA256.hash(data: key).prefix(16))
        bytes[6] = (bytes[6] & 0x0f) | 0x80
        bytes[8] = (bytes[8] & 0x3f) | 0x80
        return UUID(uuid: (bytes[0], bytes[1], bytes[2], bytes[3], bytes[4], bytes[5], bytes[6], bytes[7],
                           bytes[8], bytes[9], bytes[10], bytes[11], bytes[12], bytes[13], bytes[14], bytes[15]))
    }

    func validate() throws {
        guard formatVersion == 1, title.utf8.count <= Self.maximumTitleBytes,
              gitCommit.map(Self.isGitCommit) ?? true,
              sourceLength == source.count, source.count <= Self.maximumBodyBytes,
              String(data: source, encoding: .utf8) != nil, sourceDigest == Data(SHA256.hash(data: source)),
              !parents.contains(id), Set(parents).count == parents.count, parents.count <= Self.maximumParents,
              blocks.count <= Self.maximumBlocks, Set(blocks.map(\.id)).count == blocks.count
        else { throw ReaderFailure.invalidCloudData }

        let ranges = Self.blockRanges(in: source)
        guard ranges.count == blocks.count,
              zip(ranges, blocks).allSatisfy({ $0.lowerBound == $1.start && $0.upperBound == $1.end })
        else { throw ReaderFailure.invalidCloudData }
        if let sources = assemblySources {
            guard sources.count <= 128, Set(sources.map(\.id)).count == sources.count,
                  sources.allSatisfy({ $0.label.utf8.count <= 8192 }) else { throw ReaderFailure.invalidCloudData }
        }
        if let references = comparisonSources {
            guard references.count <= 64, Set(references.map(\.id)).count == references.count,
                  references.allSatisfy({ !$0.label.isEmpty && $0.label.utf8.count <= 8192 &&
                      $0.prefix.hasPrefix("| ") && $0.prefix.hasSuffix(" |") && $0.prefix.utf8.count <= 16384 &&
                      $0.citation.source.isValid && $0.citation.target.isValid &&
                      $0.citation.target.belongs(to: $0.citation.source) }) else { throw ReaderFailure.invalidCloudData }
        }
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
        if let aiSourceBindings {
            guard Set(aiSourceBindings.map(\.key)).count == aiSourceBindings.count else { throw ReaderFailure.invalidCloudData }
            for binding in aiSourceBindings {
                guard let block = answers.first(where: { $0.operation == binding.key.operation }) else {
                    throw ReaderFailure.invalidCloudData
                }
                let references = block.references.filter { $0.number == binding.key.number }
                guard let reference = references.first, binding.validates(reference: reference),
                      references.allSatisfy({ $0.citation == reference.citation }) else {
                    throw ReaderFailure.invalidCloudData
                }
            }
        }
        if let excerpts {
            guard excerpts.count <= Self.maximumBlocks, Set(excerpts.map(\.id)).count == excerpts.count else {
                throw ReaderFailure.invalidCloudData
            }
            var end = 0
            for excerpt in excerpts {
                guard excerpt.noteBytes.lowerBound >= end, excerpt.validates(in: source) else {
                    throw ReaderFailure.invalidCloudData
                }
                end = excerpt.noteBytes.upperBound
            }
        }
        if let wikiLinkBindings {
            guard (1...Self.maximumBlocks).contains(wikiLinkBindings.count) else { throw ReaderFailure.invalidCloudData }
            let ranges = ReaderNoteLinkBinding.validLinkRanges(in: source)
            var end = 0
            for binding in wikiLinkBindings {
                let selection = binding.targetBlock?.selection
                guard binding.noteBytes.lowerBound >= end, ranges.contains(binding.noteBytes),
                      selection.map({
                          !$0.isEmpty && $0.lowerBound >= 0 && $0.upperBound <= Self.maximumBodyBytes
                      }) ?? true else { throw ReaderFailure.invalidCloudData }
                end = binding.noteBytes.upperBound
            }
        }
        if let embedBindings {
            guard (1...Self.maximumBlocks).contains(embedBindings.count) else { throw ReaderFailure.invalidCloudData }
            let matches = ReaderNoteEmbed.matches(in: source).compactMap { embed in
                embed.match.sourceBytes(in: markdown).map { ($0, embed.isPDF) }
            }
            let ranges = Dictionary(uniqueKeysWithValues: matches)
            var end = 0
            for binding in embedBindings {
                let pdf = if case .pdf = binding.target { true } else { false }
                guard binding.noteBytes.lowerBound >= end, ranges[binding.noteBytes] == pdf, binding.target.isValid else {
                    throw ReaderFailure.invalidCloudData
                }
                end = binding.noteBytes.upperBound
            }
        }
        switch appendHistory {
        case .append(let base, let observed):
            guard base != id, parents.count == 1, answers.last?.operation == id,
                  answers.last?.noteBytes.upperBound == source.count else { throw ReaderFailure.invalidCloudData }
            if let observed {
                guard (2...Self.maximumParents).contains(observed.count), Set(observed).count == observed.count,
                      !observed.contains(id), observed == observed.sorted(by: { $0.uuidString < $1.uuidString })
                else { throw ReaderFailure.invalidCloudData }
            }
        case .merge(let base, let operations):
            let set = Set(operations)
            guard base != id, operations.count <= Self.maximumBlocks, operations.count == set.count,
                  !set.contains(id), !set.contains(base), parents.count >= 2,
                  parents.allSatisfy(set.contains), answers.suffix(operations.count).map(\.operation) == operations,
                  id == Self.mergeID(noteID: noteID, base: base, operations: operations)
            else { throw ReaderFailure.invalidCloudData }
        case nil:
            break
        }
    }

    func matchesCompatibleRevision(_ other: Self) throws -> Bool {
        if self == other { return true }
        let encoder = JSONEncoder()
        return try ReaderCloudMerge.coalescingNoteRevisions(encoder.encode(self), encoder.encode(other)) != nil
    }

    func aiReference(_ key: ReaderAINoteSourceBinding.Key) -> ReaderAINoteReference? {
        aiAnswerBlocks?.first(where: { $0.operation == key.operation })?.references.first { $0.number == key.number }
    }

    func aiCitation(_ key: ReaderAINoteSourceBinding.Key, original: Bool = false) -> ReaderSourceCitation? {
        if !original, let binding = aiSourceBindings?.first(where: { $0.key == key }) { return binding.replacement }
        return aiReference(key)?.citation
    }

    func linkBinding(at range: Range<Int>, in draft: Data) -> ReaderNoteLinkBinding? {
        guard let wikiLinkBindings else { return nil }
        if draft == source { return wikiLinkBindings.first { $0.noteBytes == range } }
        guard let draftBlocks = try? Self.makeBlocks(source: draft, previous: self) else { return nil }
        return ReaderNoteLinkBinding.preserving(wikiLinkBindings, from: self, in: draft, editedBlocks: draftBlocks)
            .first { $0.noteBytes == range }
    }

    func embedBinding(at range: Range<Int>, in draft: Data) -> ReaderNoteEmbedBinding? {
        guard let embedBindings else { return nil }
        if draft == source { return embedBindings.first { $0.noteBytes == range } }
        guard let blocks = try? Self.makeBlocks(source: draft, previous: self) else { return nil }
        return ReaderNoteEmbedBinding.preserving(from: self, in: draft, editedBlocks: blocks).first { $0.noteBytes == range }
    }

    func encodedForStorage() throws -> Data {
        let payload = try JSONEncoder().encode(self)
        guard payload.count <= Self.maximumPayloadBytes else { throw ReaderNoteError.revisionTooLarge(payload.count) }
        return payload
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

    private static func makeBlocks(source: Data, previous: Self?, deterministicSeed: UUID? = nil) throws -> [Block] {
        let ranges = blockRanges(in: source)
        guard ranges.count <= maximumBlocks else { throw ReaderNoteError.tooManyBlocks(ranges.count) }
        var known: [Data: [UUID]] = [:]
        if let previous {
            for block in previous.blocks.reversed() {
                known[previous.source.subdata(in: block.start..<block.end), default: []].append(block.id)
            }
        }
        let bytes = ranges.map { source.subdata(in: $0) }
        var identities = bytes.map { known[$0]?.popLast() }
        // The final paragraph can gain or lose its line terminator when moved.
        // Keep exact matches first, and reuse the remaining identity only for a unique match in both versions.
        // Deterministic append snapshots retain the historical block ID algorithm for older clients.
        if deterministicSeed == nil, let previous {
            let reused = Set(identities.compactMap { $0 })
            let old = Dictionary(grouping: previous.blocks.filter { !reused.contains($0.id) }) {
                withoutFinalLineBreak(previous.source.subdata(in: $0.start..<$0.end))
            }
            let new = Dictionary(grouping: ranges.indices.filter { identities[$0] == nil }) { withoutFinalLineBreak(bytes[$0]) }
            for (body, indices) in new where indices.count == 1 {
                if let matches = old[body], matches.count == 1 { identities[indices[0]] = matches[0].id }
            }
        }
        return zip(ranges, identities).map { range, existing in
            let id = existing ?? deterministicSeed.map {
                deterministicUUID(Data("reader-note-merge-block/1/\($0.uuidString)/\(range.lowerBound)".utf8))
            } ?? UUID()
            return Block(id: id, start: range.lowerBound, end: range.upperBound)
        }
    }

    private static func withoutFinalLineBreak(_ bytes: Data) -> Data {
        if bytes.suffix(2).elementsEqual([13, 10]) { return Data(bytes.dropLast(2)) }
        if bytes.last == 10 || bytes.last == 13 { return Data(bytes.dropLast()) }
        return bytes
    }
}

struct ReaderPersonalNote: Identifiable, Sendable {
    let id: UUID
    let versions: [ReaderNoteRevision]
    var notebookID = ReaderNotebook.defaultID
    var tagIDs: Set<UUID> = []
    var isPinned = false

    var current: ReaderNoteRevision { versions[0] }

    var displayTitle: String {
        current.title.isEmpty ? String(appLocalized: "Untitled Note") : current.title
    }

    static func grouped(_ revisions: [ReaderNoteRevision]) throws -> [Self] {
        try Dictionary(grouping: revisions, by: \.noteID).compactMap { noteID, revisions in
            let versions = try ReaderNoteAppendGraph(revisions).versions.sorted {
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

enum ReaderNoteSort: String, CaseIterable {
    case modified, title

    func ordered(_ notes: [ReaderPersonalNote]) -> [ReaderPersonalNote] {
        notes.sorted { left, right in
            if self == .title {
                let order = left.displayTitle.localizedStandardCompare(right.displayTitle)
                if order != .orderedSame { return order == .orderedAscending }
            }
            if left.current.modifiedAt != right.current.modifiedAt { return left.current.modifiedAt > right.current.modifiedAt }
            return left.id.uuidString < right.id.uuidString
        }
    }
}

enum ReaderNoteError: LocalizedError {
    case tooLarge, unavailable, versionsChanged, noReadableText, invalidExcerpt
    case bodyTooLarge(Int), titleTooLarge(Int), tooManyBlocks(Int), revisionTooLarge(Int)
    case operationConflict(String)

    var errorDescription: String? {
        switch self {
        case .tooLarge: String(appLocalized: "This note is too large to save. Split it into smaller notes.")
        case .bodyTooLarge(let bytes):
            String(appLocalized: "Note text uses \(bytes) UTF-8 bytes. The limit is \(ReaderNoteRevision.maximumBodyBytes) bytes.")
        case .titleTooLarge(let bytes):
            String(appLocalized: "The title uses \(bytes) UTF-8 bytes. The limit is \(ReaderNoteRevision.maximumTitleBytes) bytes.")
        case .tooManyBlocks(let count):
            String(appLocalized: "This note has \(count) text blocks. The limit is \(ReaderNoteRevision.maximumBlocks) blocks.")
        case .revisionTooLarge(let bytes):
            String(appLocalized: "This note version, including source and metadata, uses \(bytes) bytes. The limit is \(ReaderNoteRevision.maximumPayloadBytes) bytes.")
        case .unavailable: String(appLocalized: "This note version is unavailable.")
        case .versionsChanged: String(appLocalized: "The note versions changed. Review the available versions and try again.")
        case .noReadableText: String(appLocalized: "Add readable text to the note before asking about it.")
        case .invalidExcerpt: String(appLocalized: "The selected text could not be saved with its original position.")
        case .operationConflict: String(appLocalized: "An incoming note revision conflicts with a saved revision. Your saved version is still available.")
        }
    }
}
