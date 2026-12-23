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
            return try TextUnit(value.text.string, origin: .chapter, language: language,
                                visibleUTF16: value.narrationParagraphs())
        }
    }
}
