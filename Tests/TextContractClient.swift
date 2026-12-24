import GraphicsCore
import EBook
import PDF
import SwiftMarkdown
import SwiftText
import SwiftTextProjection
import SwiftTextPDF
import SwiftTextEBook
import SwiftTextMarkdown

func projected(_ source: any TextSource, at index: Int) async throws {
    let doc = source.document
    let section = try await source.section(at: index)
    let windows = try await doc.windows(in: index, contextTokens: 4096, reservedTokens: 512,
                                        overlapChunks: 1) { $0.utf8.count }
    if let anchor = windows.first?.chunks.first?.anchor {
        _ = try section.logicalRange(for: anchor)
        _ = try section.originalRanges(for: anchor)
        _ = try await doc.attributedText(for: anchor)
    }
}

func formatSamples(_ pdf: PDFSnapshot, _ book: BookSession, _ page: MarkdownPage) async throws {
    let source = try PDFTextSource(snapshot: pdf) { _ in [] }
    try await projected(source, at: 0)
    let chunks = try await source.document.chunks(in: 0, maxUTF8Bytes: 1024)
    if let first = chunks.first { _ = try await source.selection(for: first.anchor) }
    try await projected(PublicationTextSource(book: book), at: 0)
    try await projected(MarkdownTextSource(page: page, identity: "note", revision: "1"), at: 0)
}

func narration(_ unit: TextUnit, in range: Range<Int>) throws -> TextSegmenter.Fragment? {
    try TextSegmenter(unit).next(in: range, bySentence: true)
}
