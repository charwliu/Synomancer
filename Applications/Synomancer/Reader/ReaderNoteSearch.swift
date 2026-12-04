import Foundation

struct ReaderNoteSearchHit: Identifiable, Equatable, Sendable {
    enum Target: Hashable, Sendable {
        case title, block(UUID), excerpt(UUID)
    }

    struct ID: Hashable, Sendable {
        let revisionID: UUID
        let target: Target
    }

    let id: ID
    let noteID: UUID
    let title: String
    let snippet: String

    init?(_ hit: ReaderSearchHit, revision: ReaderNoteRevision, references: [ReaderNoteAttachmentReference]) {
        let target: Target
        let count = revision.blocks.count
        switch hit.passage {
        case 0: target = .title
        case 1...:
            let index = hit.passage - 1
            if index < 2 * count {
                target = .block(revision.blocks[index % count].id)
            } else {
                let excerpts = revision.excerpts ?? []
                let extra = index - 2 * count
                if excerpts.indices.contains(extra) {
                    target = .excerpt(excerpts[extra].id)
                } else {
                    let attachment = extra - excerpts.count
                    guard references.indices.contains(attachment),
                          let offset = references[attachment].sourceOffset,
                          let block = revision.blocks.first(where: { ($0.start..<$0.end).contains(offset) }) else { return nil }
                    target = .block(block.id)
                }
            }
        default: return nil
        }
        id = .init(revisionID: revision.id, target: target)
        noteID = revision.noteID
        title = revision.title
        snippet = hit.excerpt
    }

    func sourceBytes(in revision: ReaderNoteRevision) -> Range<Int>? {
        guard revision.id == id.revisionID, revision.noteID == noteID else { return nil }
        switch id.target {
        case .title: return nil
        case .block(let id): return revision.blocks.first { $0.id == id }.map { $0.start..<$0.end }
        case .excerpt(let id): return revision.excerpts?.first { $0.id == id }?.noteBytes
        }
    }
}

extension ReaderNoteRevision {
    /// The title, each source paragraph, its display text, then the original excerpt text.
    func searchPassages(references: [ReaderNoteAttachmentReference], attachments: [UUID: ReaderNoteAttachment]) -> [String] {
        let paragraphs = blocks.map { String(decoding: source[$0.start..<$0.end], as: UTF8.self) }
        let options = AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        let displayed = paragraphs.map { paragraph in
            if let body = try? AttributedString(markdown: paragraph, options: options) {
                let text = String(body.characters)
                if text != paragraph { return text }
            }
            return ""
        }
        let quotations = (excerpts ?? []).map { "\($0.draft.bookTitle)\n\($0.draft.quote)" }
        let filenames = references.map { reference in
            if let attachment = attachments[reference.id], reference.matches(attachment, noteID: noteID) {
                return "\(attachment.filename)\n\(attachment.name)"
            }
            return reference.filename
        }
        return [title] + paragraphs + displayed + quotations + filenames
    }
}
