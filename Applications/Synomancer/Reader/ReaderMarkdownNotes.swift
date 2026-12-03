import SwiftUI
import UniformTypeIdentifiers

struct ReaderMarkdownNotes: FileDocument {
    struct Entry {
        let reference: String?
        let quote: String?
        let note: String?
    }

    static let contentType = UTType(filenameExtension: "md", conformingTo: .plainText) ?? .plainText
    static var readableContentTypes: [UTType] { [contentType] }

    private let data: Data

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
        return text.map { special.contains($0) ? "\\\($0)" : String($0) }.joined()
    }
}
