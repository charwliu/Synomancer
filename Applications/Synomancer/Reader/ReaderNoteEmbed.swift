import Foundation

struct ReaderNoteEmbed: Identifiable, Equatable, Sendable {
    let match: ReaderNoteWikiLink.Match

    var id: Int { match.source.location }
    var name: String { match.target.name }
    var isPDF: Bool { name.lowercased().hasSuffix(".pdf") }

    var physicalPage: Int? {
        guard isPDF, case .heading(let destination) = match.target.anchor, destination.hasPrefix("page="),
              let page = Int(destination.dropFirst(5)), (1...ReaderPDFRevision.maximumPages).contains(page) else { return nil }
        return page
    }

    static func matches(in document: ReaderMarkdownDocument) -> [Self] {
        let body = ReaderNoteLinkIndex.bodyStart(in: document.source)
        return ReaderNoteWikiLink.matches(in: document, embeds: true)
            .filter { $0.source.location >= body }.map(Self.init)
    }

    static func matches(in source: Data) -> [Self] {
        let markdown = String(decoding: source, as: UTF8.self)
        return markdown.contains("![[") ? matches(in: ReaderMarkdownDocument(markdown)) : []
    }
}

struct ReaderNotePDFEmbed: Codable, Equatable, Sendable {
    let book: ReaderBookGeneration
    let revision: String?
    let fingerprint: String
    let pageID: String

    var isValid: Bool {
        source.isValid && ReaderCloudMerge.isFingerprint(fingerprint) && ReaderPDFAnchor.valid(pageID)
    }

    private var source: ReaderAIConversationSource { .book(book, revision: revision) }

    func citation(label: String) -> ReaderSourceCitation {
        .init(source: source, target: .init(label: label, anchor: .pdfPosition(fingerprint: fingerprint, pageID: pageID, rect: nil),
                                          text: ""))
    }
}

struct ReaderNoteEmbedBinding: Codable, Equatable, Sendable {
    enum Target: Codable, Equatable, Sendable {
        case note(UUID, ReaderNoteLinkBinding.Block?)
        case pdf(ReaderNotePDFEmbed)

        var isValid: Bool {
            switch self {
            case .note(_, let block):
                return block?.selection.map {
                    !$0.isEmpty && $0.lowerBound >= 0 && $0.upperBound <= ReaderNoteRevision.maximumBodyBytes
                } ?? true
            case .pdf(let page): return page.isValid
            }
        }
    }

    var noteBytes: Range<Int>
    let target: Target

    static func preservingAppend(from original: ReaderNoteRevision, in edited: Data) -> [Self] {
        guard let bindings = original.embedBindings, edited.starts(with: original.source) else { return [] }
        let markdown = String(decoding: edited, as: UTF8.self)
        let valid = Set(ReaderNoteEmbed.matches(in: edited).compactMap { $0.match.sourceBytes(in: markdown) })
        return bindings.filter { valid.contains($0.noteBytes) }
    }

    static func preserving(from original: ReaderNoteRevision, in edited: Data,
                           editedBlocks: [ReaderNoteRevision.Block]) -> [Self] {
        guard let bindings = original.embedBindings, edited != original.source else { return original.embedBindings ?? [] }
        let markdown = String(decoding: edited, as: UTF8.self)
        let valid = Set(ReaderNoteEmbed.matches(in: edited).compactMap { $0.match.sourceBytes(in: markdown) })
        let ranges = ReaderNoteLinkBinding.relocatedRanges(bindings.map(\.noteBytes), valid: valid,
                                                          from: original, in: edited, editedBlocks: editedBlocks)
        return bindings.compactMap { binding in
            guard let range = ranges[binding.noteBytes] else { return nil }
            return Self(noteBytes: range, target: binding.target)
        }.sorted { $0.noteBytes.lowerBound < $1.noteBytes.lowerBound }
    }
}

enum ReaderNoteEmbedContent: Sendable {
    struct Candidate: Identifiable, Sendable {
        let target: ReaderNoteEmbedBinding.Target
        let title: String
        let detail: String
        let id: String
    }

    case note(ReaderNoteWikiLink.Destination, ReaderNoteRevision, NSRange)
    case pdf(String, Int, ReaderNotePDFEmbed, Data)
    case pdfNeedsDownload(String, Int, ReaderNotePDFEmbed)
    case choose([Candidate])
    case unavailable, restricted, cycle, nestingLimit
}
