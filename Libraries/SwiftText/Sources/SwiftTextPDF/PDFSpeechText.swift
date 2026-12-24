import SwiftText

/// Adapts the reader's ordered passages without reloading its live PDF or
/// discarding the OCR and selection geometry associated with each passage.
public struct PDFSpeechText: Sendable {
    private let speech: SpeechText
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
        speech = try SpeechText(TextUnit(text, origin: hasOCR ? .mixedPDF : .pdfPage,
                                         visibleUTF16: ranges, policy: "pdf-reader/1"))
    }

    public func passage(at index: Int) throws -> SpeechText.Fragment? {
        guard ranges.indices.contains(index) else { return nil }
        return try speech.next(in: ranges[index])
    }
}
