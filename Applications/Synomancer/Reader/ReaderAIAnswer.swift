import Foundation

/// A completed turn owns the original Markdown for its preview and every save attempt.
struct ReaderAIAnswer {
    struct Insertion {
        let markdown: String
        let answerBytes: Range<Int>
    }

    enum InsertionError: LocalizedError {
        case openCodeFence(line: Int)

        var errorDescription: String? {
            switch self {
            case .openCodeFence(let line):
                String(localized: "Close the code fence on line \(line) before appending this answer.")
            }
        }
    }

    let question: String
    let markdown: String
    let document: ReaderMarkdownDocument

    init?(completedMessage: String, question: String) {
        self.init(formalMarkdown: AssistantMessageContent(completedMessage).answerMarkdown, question: question)
    }

    init?(formalMarkdown markdown: String, question: String) {
        guard !markdown.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        self.question = question
        self.markdown = markdown
        document = ReaderMarkdownDocument(markdown)
    }

    var source: Data { Data(markdown.utf8) }

    var suggestedTitle: String {
        let heading = document.blocks.first {
            if case .header = $0.kind { return true }
            return false
        }
        let paragraph = document.blocks.first { $0.kind == .paragraph && $0.runs.contains { $0.formula == nil } }
        let title = (heading ?? paragraph).map { document.translation(in: NSRange($0.range)) } ?? ""
        return title.isEmpty ? String(localized: "AI Answer") : String(title.prefix(80))
    }

    func appending(to note: String) throws -> Insertion {
        if let line = Self.unclosedCodeFence(in: note) { throw InsertionError.openCodeFence(line: line) }
        let question = question.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        let label = question.isEmpty ? String(localized: "AI Answer") : question
        let heading = label.reduce(into: "") { text, character in
            if character.isASCII, character.isPunctuation || character.isSymbol { text.append("\\") }
            text.append(character)
        }
        let prefix = note + (note.isEmpty ? "" : "\n\n") + "### \(heading)\n\n"
        let start = prefix.utf8.count
        return Insertion(markdown: prefix + markdown, answerBytes: start..<(start + markdown.utf8.count))
    }

    private static func unclosedCodeFence(in note: String) -> Int? {
        var fence: (marker: Character, count: Int, line: Int)?
        for (index, line) in note.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).enumerated() {
            let indent = line.prefix { $0 == " " }
            let text = line.dropFirst(indent.count)
            guard indent.count < 4, let marker = text.first, marker == "`" || marker == "~" else { continue }
            let count = text.prefix { $0 == marker }.count
            guard count >= 3 else { continue }
            let tail = text.dropFirst(count)
            if let current = fence {
                if marker == current.marker, count >= current.count, tail.allSatisfy(\.isWhitespace) { fence = nil }
            } else if marker == "~" || !tail.contains(marker) {
                fence = (marker, count, index + 1)
            }
        }
        return fence?.line
    }
}
