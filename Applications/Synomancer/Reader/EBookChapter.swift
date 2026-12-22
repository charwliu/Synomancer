import Foundation

extension EBookChapterBuilder {
    init(reference: EBookReference, usesMobipocketAttributes: Bool = false,
         preferredSVGLanguages: [String] = EBookChapterBuilder.preferredSVGLanguages,
         resolveReference: ((String) -> EBookReference?)? = nil) {
        self.init(support: ReaderChapterStyles.self, reference: reference,
                  usesMobipocketAttributes: usesMobipocketAttributes,
                  preferredSVGLanguages: preferredSVGLanguages, resolveReference: resolveReference)
    }
}

extension EBookChapter {
    func searchTarget(for hit: ReaderSearchHit) -> SearchTarget? {
        searchTarget(passage: hit.passage, range: hit.range, match: hit.match)
    }

    func word(at offset: Int, in bounds: Range<Int>? = nil) -> Range<Int>? {
        let limits = bounds ?? 0..<text.length
        guard limits.contains(offset) else { return nil }
        let paragraph = text.paragraph(containing: offset)?.clamped(to: limits) ?? limits
        var language: String?
        if var path = text.sourcePoint(at: offset, affinity: .after)?.path {
            while language == nil {
                language = element(at: path)?.language
                if path.isEmpty { break }
                path.removeLast()
            }
        }
        return ReaderWordSelection.word(in: text.string, paragraph: paragraph, at: offset, language: language)
    }
}
