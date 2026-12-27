import Foundation

extension PDFReadingPage {
    /// Saved reader citations address UTF-16 offsets within a page. Resolve the
    /// original ranges only, including invisible OCR and multi-glyph ActualText.
    public func passage(utf16 ranges: [Range<Int>]) throws -> [PDFTextFragment] {
        guard (1...128).contains(ranges.count) else { throw PDFUnsupported("citation ranges") }
        var cursor = 0
        var previous = 0
        var budget = 100_000
        var fragments = [PDFTextFragment]()
        let count = text.utf16.count
        for range in ranges {
            try Task.checkCancellation()
            guard !range.isEmpty, range.lowerBound >= previous, range.upperBound <= count,
                  let indices = Range(NSRange(range), in: text) else { throw PDFUnsupported("citation offsets") }
            previous = range.upperBound
            let lower = text.utf8.distance(from: text.startIndex, to: indices.lowerBound)
            let upper = text.utf8.distance(from: text.startIndex, to: indices.upperBound)
            while cursor < clusters.count, clusters[cursor].utf8.upperBound <= lower { cursor += 1 }
            var quads = [PDFTextQuad]()
            while cursor < clusters.count, clusters[cursor].utf8.lowerBound < upper {
                let cluster = clusters[cursor]
                budget -= cluster.quads.count
                guard budget >= 0 else { throw PDFUnsupported("citation size") }
                quads += cluster.quads
                if cluster.utf8.upperBound > upper { break }
                cursor += 1
            }
            let value = String(text[indices])
            guard !quads.isEmpty, !value.contains("\u{fffd}") else { throw PDFUnsupported("citation text") }
            fragments.append(PDFTextFragment(page: number, utf8: lower..<upper, text: value, quads: quads))
        }
        return fragments
    }
}
