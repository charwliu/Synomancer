import Foundation
import SwiftText

/// Adapts the reader's ordered passages without reloading its live PDF or
/// discarding the OCR and selection geometry associated with each passage.
public struct PDFTextSegmenter: Sendable {
    private let segmenter: TextSegmenter
    private let ranges: [Range<Int>]

    public init(passages: [String], hasOCR: Bool) throws {
        var text = ""
        var ranges: [Range<Int>] = []
        var offset = 0
        for passage in passages {
            if !ranges.isEmpty {
                text += "\n"
                offset += 1
            }
            let end = offset + passage.utf16.count
            ranges.append(offset..<end)
            text += passage
            offset = end
        }
        self.ranges = ranges
        segmenter = try TextSegmenter(TextUnit(text, origin: hasOCR ? .mixedPDF : .pdfPage,
                                             visibleUTF16: ranges, policy: "pdf-reader/1"))
    }

    public func text() throws -> String {
        try segmenter.text(in: segmenter.bounds)
    }

    public func passage(at index: Int) throws -> TextSegmenter.Fragment? {
        guard ranges.indices.contains(index) else { return nil }
        return try segmenter.next(in: ranges[index], render: {
            $0.text.replacingOccurrences(of: "\u{00AD}", with: "", options: .literal)
        })
    }
}
