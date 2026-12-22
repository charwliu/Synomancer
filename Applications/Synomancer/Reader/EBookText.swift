import Foundation

extension EBookText {
    func translationText(in range: Range<Int>) -> String {
        guard !range.isEmpty, isScalarBoundary(range.lowerBound), isScalarBoundary(range.upperBound) else { return "" }
        return ReaderTranslationText.text(string, paragraphs: paragraphs(in: range))
    }
}
