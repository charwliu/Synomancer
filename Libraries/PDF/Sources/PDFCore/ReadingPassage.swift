import Foundation

extension PDFReadingPage {
    /// Saved reader citations address UTF-16 offsets within a page. Resolve the
    /// original ranges only, including invisible OCR and multi-glyph ActualText.
    public func passage(utf16 ranges: [Range<Int>]) throws -> [PDFTextFragment] {
        guard (1...128).contains(ranges.count) else { throw PDFUnsupported("citation ranges") }
        var previous = 0
        var budget = 100_000
        var fragments = [PDFTextFragment]()
        let count = utf16Count
        for range in ranges {
            try Task.checkCancellation()
            // Foundation can form indices inside a UTF-16 surrogate pair. Slicing
            // there can return empty text or expand the range to another scalar.
            guard !range.isEmpty, range.lowerBound >= previous, range.upperBound <= count,
                  let indices = Range(NSRange(range), in: text),
                  indices.lowerBound.samePosition(in: text.utf8) != nil,
                  indices.upperBound.samePosition(in: text.utf8) != nil else { throw PDFUnsupported("citation offsets") }
            previous = range.upperBound
            let lower = text.utf8.distance(from: text.startIndex, to: indices.lowerBound)
            let upper = text.utf8.distance(from: text.startIndex, to: indices.upperBound)
            var quads = [PDFTextQuad]()
            let selected = overlapping(range) { $0.utf16 }
            for cluster in selected {
                budget -= cluster.quads.count
                guard budget >= 0 else { throw PDFUnsupported("citation size") }
                quads += cluster.quads
            }
            let value = String(text[indices])
            guard !quads.isEmpty, !value.contains("\u{fffd}") else { throw PDFUnsupported("citation text") }
            fragments.append(PDFTextFragment(page: number, utf8: lower..<upper, text: value, quads: quads))
        }
        return fragments
    }
}
