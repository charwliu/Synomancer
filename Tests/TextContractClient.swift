import GraphicsCore
import SwiftMarkdown
import SwiftText
import SwiftTextProjection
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

func formatSample(_ page: MarkdownPage) async throws {
    try await projected(MarkdownTextSource(page: page, identity: "note", revision: "1"), at: 0)
}

func narration(_ unit: TextUnit, in range: Range<Int>) throws -> TextSegmenter.Fragment? {
    try TextSegmenter(unit).next(in: range, bySentence: true)
}
