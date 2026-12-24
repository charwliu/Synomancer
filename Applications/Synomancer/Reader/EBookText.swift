import Foundation
import SwiftText
@_spi(Reader) import SwiftTextEBook

extension EBookText {
    func translationText(in range: Range<Int>) -> String {
        guard !range.isEmpty, isScalarBoundary(range.lowerBound), isScalarBoundary(range.upperBound) else { return "" }
        return ReaderTranslationText.text(string, paragraphs: paragraphs, in: range)
    }
}

extension EBookChapter {
    func translationText(in range: Range<Int>) -> String {
        extractedText(in: range) { ReaderTranslationText.normalize($0.text) } ?? ""
    }

    func extractedText(in range: Range<Int>, render: ((TextSegmenter.Fragment) -> String)? = nil) -> String? {
        guard !range.isEmpty, text.isScalarBoundary(range.lowerBound), text.isScalarBoundary(range.upperBound),
              let segmenter = try? TextSegmenter(TextUnit.ebook(self)) else { return nil }
        return try? segmenter.text(in: range, render: render)
    }
}
