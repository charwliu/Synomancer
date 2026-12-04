import SwiftUI
import UniformTypeIdentifiers
import WebKit

struct ReaderMarkdownNotes: FileDocument {
    struct Entry {
        let reference: String?
        let quote: String?
        let note: String?
    }

    static let contentType = UTType(filenameExtension: "md", conformingTo: .plainText) ?? .plainText
    static var readableContentTypes: [UTType] { [contentType] }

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
                    reference += " · " + String(localized: "Saved excerpt only")
                }
                entries.append(Entry(reference: reference, quote: quote ?? mark.location.quote, note: mark.note))
            }
        }
        try Task.checkCancellation()
        self.init(title: title, entries: entries)
    }

    init(title: String, entries: [Entry]) {
        let heading = title.split(whereSeparator: \.isNewline).joined(separator: " ")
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
}
