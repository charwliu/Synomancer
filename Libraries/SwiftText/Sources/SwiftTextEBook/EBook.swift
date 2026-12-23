import Foundation
import SwiftText
@_spi(Reader) import SwiftEBook

extension DocumentText {
    /// The host owns the publication and supplies its existing lazy spine loader.
    @_spi(Reader) public static func ebook(identity: String, revision: String, count: Int,
        language: String? = nil, chapter: @escaping @Sendable (Int) async throws -> ParsedChapter
    ) throws -> Self {
        try Self(identity: identity, revision: revision, count: count) { index in
            let value = try await chapter(index)
            guard value.spineIndex == index else { throw TextExtractionError.invalidUnit }
            var styles: [TextStyleRun] = []
            let raw = value.text.string
            for element in value.elements where !element.range.isEmpty {
                let tag = element.attributes["xml:lang"] ?? element.attributes["lang"]
                let bold = ["b", "strong"].contains(element.name)
                let italic = ["em", "i"].contains(element.name)
                let code = element.name == "code"
                var url: URL?
                if case .web(let link) = element.link { url = link }
                guard tag != nil || bold || italic || code || url != nil else { continue }
                let ns = NSRange(element.range)
                let expanded = (raw as NSString).rangeOfComposedCharacterSequences(for: ns)
                styles.append(TextStyleRun(utf16: expanded.location..<NSMaxRange(expanded),
                                           bold: bold, italic: italic, code: code, language: tag, link: url))
            }
            return try TextUnit(value.text.string, origin: .chapter, language: language,
                                visibleUTF16: value.narrationParagraphs(), policy: "ebook/1", styles: styles)
        }
    }
}
