import SwiftUI
import UniformTypeIdentifiers
import WebKit

struct ReaderMarkdownNotes: FileDocument {
    enum Format: String, CaseIterable, Identifiable {
        case markdown, html, plainText

        var id: Self { self }
        var title: LocalizedStringResource {
            switch self {
            case .markdown: "Markdown"
            case .html: "HTML"
            case .plainText: "Plain Text"
            }
        }
        var contentType: UTType {
            switch self {
            case .markdown: ReaderMarkdownNotes.contentType
            case .html: .html
            case .plainText: .plainText
            }
        }
        var fileExtension: String {
            switch self {
            case .markdown: "md"
            case .html: "html"
            case .plainText: "txt"
            }
        }
    }

    struct Entry {
        let reference: String?
        let quote: String?
        let note: String?
    }

    static let contentType = UTType(filenameExtension: "md", conformingTo: .plainText) ?? .plainText
    static var readableContentTypes: [UTType] { Format.allCases.map(\.contentType) }

    let data: Data

    @MainActor
    init(title: String, marks: [ReaderTextMark], browser: WKWebView, revision: String) async throws {
        let sorted = marks.sorted { ($0.createdAt, $0.id) < ($1.createdAt, $1.id) }
        var entries: [Entry] = []
        let batchSize = 16
        for start in stride(from: 0, to: sorted.count, by: batchSize) {
            try Task.checkCancellation()
            let batch = sorted[start..<min(start + batchSize, sorted.count)]
            let locations = try JSONSerialization.jsonObject(with: JSONEncoder().encode(batch.map(\.location)))
            let result = try await browser.callAsyncJavaScript("return await window.reader.exportQuotes(positions, revision)",
                arguments: ["positions": locations, "revision": revision], in: nil, contentWorld: .page)
            guard let quotes = result as? [String?], quotes.count == batch.count else { throw CocoaError(.fileReadCorruptFile) }
            for (mark, quote) in zip(batch, quotes) {
                var reference = mark.createdAt.formatted(date: .abbreviated, time: .shortened)
                if quote == nil && mark.location.mayHaveTruncatedQuote {
                    reference += " · " + String(appLocalized: "Saved excerpt only")
                }
                entries.append(Entry(reference: reference, quote: quote ?? mark.location.quote, note: mark.note))
            }
        }
        try Task.checkCancellation()
        self.init(title: title, entries: entries)
    }

    init(title: String, entries: [Entry], format: Format = .markdown) {
        let heading = title.split(whereSeparator: \.isNewline).joined(separator: " ")
        switch format {
        case .plainText:
            let sections = entries.map { entry in
                [entry.reference, entry.quote, entry.note].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: "\n")
            }
            data = Data(([heading] + sections.filter { !$0.isEmpty }).joined(separator: "\n\n").appending("\n").utf8)
            return
        case .html:
            let title = Self.escapeHTML(heading)
            var body = "<h1>\(title)</h1>\n"
            for entry in entries {
                if let reference = entry.reference, !reference.isEmpty { body += "<h2>\(Self.escapeHTML(reference))</h2>\n" }
                if let quote = entry.quote, !quote.isEmpty { body += "<blockquote>\(Self.escapeHTML(quote))</blockquote>\n" }
                if let note = entry.note, !note.isEmpty { body += "<p>\(Self.escapeHTML(note))</p>\n" }
            }
            let header = "<!doctype html>\n<html><head><meta charset=\"utf-8\"><title>\(title)</title>"
            let style = "<style>p,blockquote{white-space:pre-wrap}</style></head><body>\n"
            data = Data((header + style + body + "</body></html>\n").utf8)
            return
        case .markdown: break
        }
        var sections = ["# \(Self.escape(heading))"]
        sections += entries.compactMap { entry in
            var lines: [String] = []
            if let reference = entry.reference, !reference.isEmpty { lines.append("### \(Self.escape(reference))") }
            if let quote = entry.quote, !quote.isEmpty {
                lines.append(quote.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
                    .map { "> \(Self.escape(String($0)))" }.joined(separator: "\n"))
            }
            if let note = entry.note, !note.isEmpty { lines.append(Self.escape(note)) }
            return lines.isEmpty ? nil : lines.joined(separator: "\n\n")
        }
        data = Data((sections.joined(separator: "\n\n") + "\n").utf8)
    }

    init(configuration: ReadConfiguration) throws {
        guard let bytes = configuration.file.regularFileContents else { throw CocoaError(.fileReadCorruptFile) }
        data = bytes
    }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: data)
    }

    private static func escape(_ text: String) -> String {
        let special = Set("\\`*_{}[]<>()#+.!|~-")
        var escaped = ""
        escaped.reserveCapacity(text.utf8.count)
        for character in text {
            if special.contains(character) { escaped.append("\\") }
            escaped.append(character)
        }
        return escaped
    }

    private static func escapeHTML(_ text: String) -> String {
        text.replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
    }
}
