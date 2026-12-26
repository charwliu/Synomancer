import CryptoKit
import Foundation

struct ReaderAINoteAnchor: Codable, Equatable, Sendable {
    let noteID: UUID
    let revisionID: UUID
    let revisionDigest: Data
    let blockID: UUID
    let blockBytes: Range<Int>

    var isValid: Bool {
        revisionDigest.count == 32 && !blockBytes.isEmpty && blockBytes.lowerBound >= 0
            && blockBytes.upperBound <= ReaderNoteRevision.maximumBodyBytes
    }

    func resolve(in revision: ReaderNoteRevision) -> Range<Int>? {
        guard isValid, revision.noteID == noteID, revision.id == revisionID, revision.sourceDigest == revisionDigest,
              let block = revision.blocks.first(where: { $0.id == blockID }),
              blockBytes.upperBound <= block.end - block.start else { return nil }
        return (block.start + blockBytes.lowerBound)..<(block.start + blockBytes.upperBound)
    }
}

enum ReaderAINoteEvidence {
    static let maximumPassages = 24

    static func passages(in revision: ReaderNoteRevision, question: String) -> [ReaderAITextPassage] {
        let limit = ReaderAIBookSearch.passageCharacters
        let terms = ReaderAIBookSearch.terms(in: question)
        let candidates = revision.blocks.enumerated().compactMap { index, block -> (index: Int, score: Int, clipped: Bool, passage: ReaderAITextPassage)? in
            guard let text = String(data: revision.source[block.start..<block.end], encoding: .utf8) else { return nil }
            let normalized = ReaderSearchText.normalize(text)
            let matches = terms.filter { normalized.contains($0) }
            let original = text as NSString
            var window = 0..<original.length
            if original.length > limit {
                let match = matches.first.flatMap {
                    ReaderSearchText.hits(in: text, normalizedQuery: $0, unit: 0, passage: 0, limit: 1).first
                }
                guard let bounded = ReaderAICurrentText.boundedRange(in: original, within: window,
                                                                    at: match?.range.location ?? 0, limit: limit) else { return nil }
                window = bounded
            }
            guard let range = Range(NSRange(window), in: text) else { return nil }
            let excerpt = String(text[range])
            guard !excerpt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
            let start = text.utf8.distance(from: text.utf8.startIndex, to: range.lowerBound)
            let anchor = ReaderAINoteAnchor(noteID: revision.noteID, revisionID: revision.id, revisionDigest: revision.sourceDigest,
                                             blockID: block.id, blockBytes: start..<(start + excerpt.utf8.count))
            let label = String(appLocalized: "Note Paragraph \(index + 1)")
            let citation = ReaderAICitationTarget(label: label, anchor: .note(anchor), text: excerpt)
            return (index, matches.count, window.count < original.length, .init(text: excerpt, citation: citation))
        }
        if candidates.count <= maximumPassages, revision.markdown.utf16.count <= 4 * limit,
           candidates.allSatisfy({ !$0.clipped }) {
            return candidates.map(\.passage)
        }
        let ranked = candidates.sorted { $0.score == $1.score ? $0.index < $1.index : $0.score > $1.score }
        return ranked.prefix(ReaderAIBookSearch.maximumPassages).sorted { $0.index < $1.index }.map(\.passage)
    }
}

struct ReaderCitedNote: Identifiable, Sendable {
    let id = UUID()
    let revision: ReaderNoteRevision
    let sourceBytes: Range<Int>

    var sourceRange: NSRange? {
        let markdown = revision.markdown
        let utf8 = markdown.utf8
        let start = utf8.index(utf8.startIndex, offsetBy: sourceBytes.lowerBound)
        let end = utf8.index(utf8.startIndex, offsetBy: sourceBytes.upperBound)
        guard let first = String.Index(start, within: markdown), let last = String.Index(end, within: markdown) else { return nil }
        return NSRange(first..<last, in: markdown)
    }
}

struct ReaderAINoteReference: Codable, Equatable, Identifiable, Sendable {
    let id: UUID
    let number: Int
    let answerBytes: Range<Int>
    let source: ReaderAIConversationSource
    let target: ReaderAICitationTarget
}

struct ReaderSourceCitation: Codable, Equatable, Sendable {
    let source: ReaderAIConversationSource
    let target: ReaderAICitationTarget
}

extension ReaderAINoteReference {
    var citation: ReaderSourceCitation { .init(source: source, target: target) }
}

struct ReaderAINoteSourceBinding: Codable, Equatable, Sendable {
    struct Key: Codable, Equatable, Hashable, Sendable {
        let operation: UUID
        let number: Int
    }

    let key: Key
    let replacement: ReaderSourceCitation

    func validates(reference: ReaderAINoteReference) -> Bool {
        guard let book = reference.source.bookScope else { return false }
        return replacement.source.bookScope?.bookID == book.bookID && replacement.source.isValid
            && replacement.target.isValid && replacement.target.belongs(to: replacement.source)
            && replacement.target.digest == reference.target.digest
    }

    static func preserving(_ bindings: [Self]?, in blocks: [ReaderAINoteAnswerBlock]) -> [Self] {
        guard let bindings else { return [] }
        let keys = Set(blocks.flatMap { block in
            block.references.map { Key(operation: block.operation, number: $0.number) }
        })
        return bindings.filter { keys.contains($0.key) }
    }
}

/// Maps the saved byte ranges to the rendered markers in the same note snapshot.
struct ReaderAINoteInlineCitations: Equatable {
    static let scheme = "synomancer-note-citation"

    struct Link: Equatable, Identifiable, Sendable {
        let id: UUID
        let source: ReaderAINoteSourceBinding.Key
        let citation: ReaderSourceCitation

        var url: URL { URL(string: "\(ReaderAINoteInlineCitations.scheme):\(id.uuidString)")! }
        var label: String { "[\(source.number)]" }
    }

    struct Marker: Equatable {
        let link: Link
        let display: Range<Int>
        let source: Range<Int>
    }

    let markers: [Marker]
    private let targets: [URL: Marker]
    let answerRanges: [Range<Int>]

    init(document: ReaderMarkdownDocument, revision: ReaderNoteRevision, answers: [ReaderAINoteAnswerBlock]) {
        let bytes = Data(document.source.utf8)
        let blocks = ReaderAINoteAnswerBlock.preserving(answers, from: revision.source, in: bytes)
        answerRanges = blocks.map(\.noteBytes)
        let verified = bytes == revision.source ? blocks.filter { $0.validates(in: bytes) } : blocks
        let references = Dictionary(verified.flatMap { block in
            block.references.map { reference in
                let start = block.noteBytes.lowerBound
                return ((start + reference.answerBytes.lowerBound)..<(start + reference.answerBytes.upperBound),
                        (block.operation, reference))
            }
        }, uniquingKeysWith: { first, _ in first })
        guard !references.isEmpty else {
            markers = []
            targets = [:]
            return
        }
        markers = document.blocks.flatMap { block -> [Marker] in
            ReaderAICitationReview.proseMarkers(in: block, document: document).compactMap { marker -> Marker? in
                guard let raw = document.sourceRanges(in: marker.range), raw.count == 1,
                      let source = Range(NSRange(raw[0]), in: document.source) else { return nil }
                let utf8 = document.source.utf8
                let lower = utf8.distance(from: utf8.startIndex, to: source.lowerBound)
                let upper = utf8.distance(from: utf8.startIndex, to: source.upperBound)
                guard let (operation, reference) = references[lower..<upper] else { return nil }
                let key = ReaderAINoteSourceBinding.Key(operation: operation, number: reference.number)
                guard let citation = revision.aiCitation(key), citation.source.isValid,
                      citation.target.isValid, citation.target.belongs(to: citation.source),
                      citation.target.digest == reference.target.digest, let display = Range(marker.range) else { return nil }
                return Marker(link: Link(id: reference.id, source: key, citation: citation), display: display, source: raw[0])
            }
        }
        targets = Dictionary(markers.map { ($0.link.url, $0) }, uniquingKeysWith: { first, _ in first })
    }

    func target(in run: ReaderMarkdownDocument.Run) -> Link? {
        guard let url = run.link, let marker = targets[url], run.sourceRange == marker.source else { return nil }
        return marker.link
    }
}

struct ReaderCitedBookEdition: Equatable, Sendable {
    enum Content: Equatable, Sendable {
        case original
        case pdf(ReaderPDFRevision)
        case epub(ReaderDerivedEPUB)
    }

    let book: ReaderBook
    let content: Content

    var file: ReaderFileIdentity {
        switch content {
        case .original: ReaderFileIdentity(book)
        case .pdf(let revision): revision.file
        case .epub(let edition): edition.file
        }
    }

    var revisionID: String? {
        switch content {
        case .original: nil
        case .pdf(let revision): revision.id
        case .epub(let edition): edition.id
        }
    }

    var isCurrent: Bool {
        guard book.supersededByPDFOriginal == nil else { return false }
        let current = book.format == .pdf ? book.pdfRevisionID : book.epubRevisionID
        return current?.lowercased() == revisionID?.lowercased()
    }

    var source: ReaderAIConversationSource {
        .book(book.generation, revision: revisionID?.lowercased())
    }

    func matchesVersion(of other: Self) -> Bool {
        guard source == other.source, book.format == other.book.format, file == other.file else { return false }
        if case .pdf(let lhs) = content, case .pdf(let rhs) = other.content { return lhs.pages == rhs.pages }
        return true
    }
}

struct ReaderPreparedBookCitation: Sendable {
    let edition: ReaderCitedBookEdition
    let file: URL
    let lease: ReaderReadingLease
}

enum ReaderAINoteCitationError: LocalizedError {
    case sourceUnavailable, editionUnavailable, fileUnavailable, invalidFile, protectedPDF, passageUnavailable, noteUnavailable, noteDeleted

    var errorDescription: String? {
        switch self {
        case .sourceUnavailable: String(appLocalized: "The cited book is unavailable.")
        case .editionUnavailable: String(appLocalized: "The cited version is missing from this library.")
        case .fileUnavailable: String(appLocalized: "The cited version could not be downloaded. Try again when connected to iCloud.")
        case .invalidFile: String(appLocalized: "The file does not match the cited version.")
        case .protectedPDF: String(appLocalized: "PDF permissions prevent verifying the cited text.")
        case .passageUnavailable: String(appLocalized: "The original passage could not be verified in this version.")
        case .noteUnavailable: String(appLocalized: "The cited note revision is unavailable. Sync the library and try again.")
        case .noteDeleted: String(appLocalized: "The cited note was permanently deleted.")
        }
    }
}

struct ReaderAINoteAnswerBlock: Codable, Equatable, Identifiable, Sendable {
    let operation: UUID
    var noteBytes: Range<Int>
    let answerDigest: Data
    let references: [ReaderAINoteReference]

    var id: UUID { operation }

    func validates(in note: Data) -> Bool {
        guard note.startIndex == 0, !noteBytes.isEmpty, noteBytes.lowerBound >= 0, noteBytes.upperBound <= note.count,
              references.count <= 512, Set(references.map(\.id)).count == references.count,
              answerDigest == Data(SHA256.hash(data: note[noteBytes])) else { return false }
        var lastEnd = 0
        for reference in references {
            let range = reference.answerBytes
            guard reference.number > 0, reference.source.isValid, reference.target.belongs(to: reference.source),
                  reference.target.isValid, range.lowerBound >= lastEnd, !range.isEmpty,
                  range.upperBound <= noteBytes.count else { return false }
            let absolute = (noteBytes.lowerBound + range.lowerBound)..<(noteBytes.lowerBound + range.upperBound)
            guard note[absolute].elementsEqual(ReaderAICitationReview.marker(for: reference.number).utf8) else { return false }
            lastEnd = range.upperBound
        }
        return true
    }

    static func preserving(_ blocks: [Self], from original: Data, in edited: Data) -> [Self] {
        guard original != edited, !blocks.isEmpty else { return blocks }
        let edit = ReaderNoteByteEdit(original: original, edited: edited)
        return blocks.compactMap { originalBlock -> Self? in
            guard originalBlock.validates(in: original), let range = edit.relocated(originalBlock.noteBytes) else { return nil }
            var block = originalBlock
            block.noteBytes = range
            return block.validates(in: edited) ? block : nil
        }.sorted { $0.noteBytes.lowerBound < $1.noteBytes.lowerBound }
    }
}

struct ReaderNoteByteEdit {
    let original: Data
    let edited: Data
    private let safePrefix: Int
    private let safeSuffix: Int

    init(original: Data, edited: Data) {
        self.original = original
        self.edited = edited
        let prefix = zip(original, edited).prefix(while: { $0 == $1 }).count
        let suffix = zip(original.reversed(), edited.reversed()).prefix(while: { $0 == $1 }).count
        let shorter = min(original.count, edited.count)
        // Repeated bytes can make the beginning and end of an edit ambiguous.
        safePrefix = min(prefix, shorter - suffix)
        safeSuffix = min(suffix, shorter - prefix)
    }

    func relocated(_ range: Range<Int>) -> Range<Int>? {
        if range.upperBound <= safePrefix { return range }
        if range.lowerBound >= original.count - safeSuffix {
            let shift = edited.count - original.count
            return (range.lowerBound + shift)..<(range.upperBound + shift)
        }
        let bytes = original.subdata(in: range)
        guard Self.uniqueRange(of: bytes, in: original) == range else { return nil }
        return Self.uniqueRange(of: bytes, in: edited)
    }

    private static func uniqueRange(of bytes: Data, in source: Data) -> Range<Int>? {
        guard let first = source.range(of: bytes),
              source.range(of: bytes, in: (first.lowerBound + 1)..<source.count) == nil else { return nil }
        return first
    }
}

struct ReaderAINoteDraft {
    let answer: ReaderAIAnswer
    let source: ReaderAIConversationSource?
    var review: ReaderAICitationReview? = nil

    var verifiedReferences: [ReaderAICitationReview.Reference] {
        guard let review, review.isValid(for: answer.markdown) else { return [] }
        return review.verifiedReferences
    }

    func block(operation: UUID, noteBytes: Range<Int>) -> ReaderAINoteAnswerBlock {
        var references: [ReaderAINoteReference] = []
        if let source {
            let targets = Dictionary(uniqueKeysWithValues: verifiedReferences.filter { $0.target.belongs(to: source) }.map {
                ($0.number, $0.target)
            })
            let visible = answer.document.text as NSString
            for block in answer.document.blocks {
                for match in ReaderAICitationReview.proseMarkers(in: block, document: answer.document) {
                    guard references.count < 512,
                          let number = Int(visible.substring(with: match.range(at: 1))), let target = targets[number],
                          let ranges = answer.document.sourceRanges(in: match.range) else { continue }
                    let token = ReaderAICitationReview.marker(for: number)
                    guard ranges.count == 1, let range = Range(NSRange(ranges[0]), in: answer.markdown),
                          answer.markdown[range].utf8.elementsEqual(token.utf8) else { continue }
                    let start = answer.markdown.utf8.distance(from: answer.markdown.utf8.startIndex, to: range.lowerBound)
                    let end = start + token.utf8.count
                    references.append(.init(id: Self.referenceID(operation: operation, offset: start), number: number,
                                            answerBytes: start..<end, source: source, target: target))
                }
            }
        }
        return ReaderAINoteAnswerBlock(operation: operation, noteBytes: noteBytes,
                                       answerDigest: Data(SHA256.hash(data: answer.source)),
                                       references: references.sorted { $0.answerBytes.lowerBound < $1.answerBytes.lowerBound })
    }

    private static func referenceID(operation: UUID, offset: Int) -> UUID {
        let key = "reader-note-reference/1/\(operation.uuidString)/\(offset)"
        var bytes = Array(SHA256.hash(data: Data(key.utf8)).prefix(16))
        bytes[6] = (bytes[6] & 0x0f) | 0x80
        bytes[8] = (bytes[8] & 0x3f) | 0x80
        return UUID(uuid: (bytes[0], bytes[1], bytes[2], bytes[3], bytes[4], bytes[5], bytes[6], bytes[7],
                           bytes[8], bytes[9], bytes[10], bytes[11], bytes[12], bytes[13], bytes[14], bytes[15]))
    }
}
