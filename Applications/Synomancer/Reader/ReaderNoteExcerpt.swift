import Foundation

struct ReaderNoteExcerptDraft: Codable, Equatable, Sendable {
    let bookTitle: String
    let annotationID: String?
    let source: ReaderAIConversationSource
    let target: ReaderAICitationTarget
    let quote: String

    init(book: ReaderBook, revision: String?, target: ReaderAICitationTarget, quote: String, annotationID: String? = nil) {
        bookTitle = String(book.title.prefix(256))
        source = .book(book.generation, revision: revision?.lowercased())
        self.target = target
        self.quote = quote
        self.annotationID = annotationID
    }

    var citation: ReaderSourceCitation { .init(source: source, target: target) }

    var isValid: Bool {
        guard source.bookScope != nil, source.isValid, target.isValid, target.belongs(to: source),
              bookTitle.utf8.count <= 4096, quote.utf8.count <= 32_768,
              annotationID.map({ !$0.isEmpty && $0.utf8.count <= 256 }) ?? true else { return false }
        if case .pdfPosition = target.anchor { return quote.isEmpty }
        return !quote.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && target.matches(quote)
    }

    func markdown(comment: String) -> Data {
        func escape(_ line: String) -> String {
            line.reduce(into: "") { output, character in
                if character.isASCII, character.isPunctuation || character.isSymbol { output.append("\\") }
                output.append(character)
            }
        }
        let label = [bookTitle, target.label].filter { !$0.isEmpty }.joined(separator: " · ")
        let heading = label.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        let source = quote.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
            .map { "> " + escape(String($0)) }.joined(separator: "\n")
        return Data((escape(heading) + (quote.isEmpty ? "" : "\n\n" + source)
                     + (comment.isEmpty ? "" : "\n\n" + comment)).utf8)
    }
}

struct ReaderNoteExcerpt: Codable, Equatable, Identifiable, Sendable {
    let id: UUID
    var noteBytes: Range<Int>
    let draft: ReaderNoteExcerptDraft
    let comment: String

    func validates(in note: Data) -> Bool {
        draft.isValid && comment.utf8.count <= 16_384 && note.startIndex == 0 && !noteBytes.isEmpty
            && noteBytes.lowerBound >= 0 && noteBytes.upperBound <= note.count
            && note[noteBytes].elementsEqual(draft.markdown(comment: comment))
    }

    static func preserving(_ excerpts: [Self], from original: Data, in edited: Data) -> [Self] {
        guard original != edited, !excerpts.isEmpty else { return excerpts }
        let edit = ReaderNoteByteEdit(original: original, edited: edited)
        return excerpts.compactMap { originalExcerpt -> Self? in
            guard originalExcerpt.validates(in: original), let range = edit.relocated(originalExcerpt.noteBytes) else { return nil }
            var excerpt = originalExcerpt
            excerpt.noteBytes = range
            return excerpt.validates(in: edited) ? excerpt : nil
        }.sorted { $0.noteBytes.lowerBound < $1.noteBytes.lowerBound }
    }
}
