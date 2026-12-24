import Foundation
import SwiftText
@_spi(Reader) import EBook

extension TextUnit {
    @_spi(Reader) public static func ebook(_ chapter: ParsedChapter, language: String? = nil) throws -> Self {
        var styles: [TextStyleRun] = []
        let raw = chapter.text.string
        let source = raw as NSString
        func boundary(after offset: Int) -> Int {
            guard offset > 0, offset < source.length else { return offset }
            let character = source.rangeOfComposedCharacterSequence(at: offset)
            // Keep a combining mark in the language of its base character.
            return character.location == offset ? offset : NSMaxRange(character)
        }
        for element in chapter.elements where !element.range.isEmpty {
            let tag = element.attributes["xml:lang"] ?? element.attributes["lang"]
            let bold = ["b", "strong"].contains(element.name)
            let italic = ["em", "i"].contains(element.name)
            let code = element.name == "code"
            var url: URL?
            if case .web(let link) = element.link { url = link }
            let styleEnd = boundary(after: element.range.upperBound)
            let styleStart = boundary(after: element.range.lowerBound)
            if let tag, styleStart < styleEnd {
                styles.append(TextStyleRun(utf16: styleStart..<styleEnd, language: tag.trimmingCharacters(in: .whitespacesAndNewlines)))
            }
            guard bold || italic || code || url != nil else { continue }
            let expanded = source.rangeOfComposedCharacterSequences(for: NSRange(element.range))
            styles.append(TextStyleRun(utf16: expanded.location..<NSMaxRange(expanded), bold: bold, italic: italic, code: code, link: url))
        }
        return try Self(raw, origin: .chapter, language: language,
                        visibleUTF16: chapter.narrationParagraphs(), policy: "ebook/1", styles: styles)
    }
}

extension DocumentText {
    /// The host owns the publication and supplies its existing lazy spine loader.
    @_spi(Reader) public static func ebook(identity: String, revision: String, count: Int,
        language: String? = nil, chapter: @escaping @Sendable (Int) async throws -> ParsedChapter
    ) throws -> Self {
        try Self(identity: identity, revision: revision, count: count) { index in
            let value = try await chapter(index)
            guard value.spineIndex == index else { throw TextExtractionError.invalidUnit }
            return try TextUnit.ebook(value, language: language)
        }
    }
}
