import CoreGraphics
import Foundation

extension PDFReadingDocument {
    /// Look up the text under each markup's QuadPoints, not the whole Rect
    /// (which can include unrelated text on the first and last lines).
    @_spi(PDFRendering) public func markupExcerpts(_ number: Int, displayWidth: CGFloat?,
                                                   slots: Set<Int>) throws -> [Int: String] {
        try markupCoverage(number, displayWidth: displayWidth, slots: slots).excerpts
    }

    /// UTF-16 offsets match PDFReadingLine.range. Preserve disjoint quad hits
    /// so repeated text and partially overlapping annotations remain distinct.
    @_spi(PDFRendering) public func markupCoverage(_ number: Int, displayWidth: CGFloat?, slots: Set<Int>)
        throws -> (excerpts: [Int: String], ranges: [Int: [NSRange]]) {
        guard allowsCopying, !slots.isEmpty else { return ([:], [:]) }
        let source = try source(number)
        guard let dict = source.dictionary, let array = list(dict, "Annots") else { return ([:], [:]) }
        let geometry = try PageGeometry(source)
        let page = try text(number, displayWidth: displayWidth)
        struct Sample {
            let point: CGPoint
            let index: Int
        }
        var samples = [Sample]()
        for (index, cluster) in page.clusters.enumerated() {
            for q in cluster.quads where q.visible {
                let center = CGPoint(x: (q.topLeft.x + q.bottomRight.x) / 2, y: (q.topLeft.y + q.bottomRight.y) / 2)
                samples.append(Sample(point: center, index: index))
            }
        }
        samples.sort { $0.point.y < $1.point.y }
        var result = [Int: String]()
        var ranges = [Int: [NSRange]]()
        let string = page.text as NSString
        var budget = 2_000_000
        for slot in slots.sorted() where slot >= 0 && slot < CGPDFArrayGetCount(array) {
            try Task.checkCancellation()
            var item: Dict?
            guard CGPDFArrayGetDictionary(array, slot, &item), let item else { continue }
            let boxes = markupBoxes(item, geometry: geometry)
            budget -= boxes.count
            guard budget > 0 else { break }
            var hits = Set<Int>()
            for box in boxes {
                var low = 0, high = samples.count
                while low < high {
                    let mid = (low + high) / 2
                    if samples[mid].point.y < box.minY { low = mid + 1 } else { high = mid }
                }
                for sample in samples[low...] {
                    if sample.point.y > box.maxY { break }
                    budget -= 1
                    if budget < 0 { return (result, ranges) }
                    if box.contains(sample.point) { hits.insert(sample.index) }
                }
            }
            var excerpt = ""
            var last = -1
            let bytes = page.text.utf8
            var runs = [Range<Int>]()
            for index in hits.sorted() {
                let range = page.clusters[index].utf8
                if let previous = runs.last, previous.upperBound >= range.lowerBound {
                    runs[runs.count - 1] = previous.lowerBound..<max(previous.upperBound, range.upperBound)
                } else { runs.append(range) }
                if excerpt.utf8.count >= 4096 { continue }
                if last >= 0 && last < range.lowerBound { excerpt.append(" ") }
                let begin = bytes.index(bytes.startIndex, offsetBy: range.lowerBound)
                let end = bytes.index(begin, offsetBy: range.count)
                excerpt += String(decoding: bytes[begin..<end], as: UTF8.self)
                last = range.upperBound
            }
            ranges[slot] = runs.compactMap { run in
                let start = bytes.index(bytes.startIndex, offsetBy: run.lowerBound)
                let end = bytes.index(start, offsetBy: run.count)
                let range = NSRange(start..<end, in: page.text)
                guard range.length > 0, range.location < string.length else { return nil }
                return string.rangeOfComposedCharacterSequences(for: range)
            }
            result[slot] = excerpt.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return (result, ranges)
    }
}

// The enclosing Rect of wrapped text can include large unmarked areas.
func markupBoxes(_ item: Dict, geometry: PageGeometry) -> [CGRect] {
    guard let points = list(item, "QuadPoints") else { return [] }
    let count = CGPDFArrayGetCount(points)
    guard count > 0, count <= 65536, count.isMultiple(of: 8),
          let values = try? numbers(points, count) else { return [] }
    return stride(from: 0, to: count, by: 8).compactMap { start in
        var box = CGRect.null
        for i in stride(from: start, to: start + 8, by: 2) {
            let point = CGPoint(x: values[i], y: values[i + 1]).applying(geometry.userToPage)
            box = box.union(CGRect(origin: point, size: .zero))
        }
        return box.isEmpty ? nil : box
    }
}
