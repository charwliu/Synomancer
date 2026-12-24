import Foundation
import SwiftText

enum ReaderTranslationText {
    static func text(_ source: String, paragraphs: [Range<Int>], in selection: Range<Int>? = nil) -> String {
        guard let segmenter = try? TextSegmenter(TextUnit(source, visibleUTF16: paragraphs)) else { return "" }
        return text(segmenter, in: selection ?? segmenter.bounds)
    }

    static func text(_ segmenter: TextSegmenter, in selection: Range<Int>) -> String {
        (try? segmenter.text(in: selection) { normalize($0.text) }) ?? ""
    }

    static func normalize(_ text: String) -> String {
        var paragraph = ""
        for line in text.split(whereSeparator: \.isNewline) {
            let next = line.trimmingCharacters(in: .whitespaces)
            guard !next.isEmpty else { continue }
            if paragraph.isEmpty { paragraph = next }
            else { append(next, to: &paragraph) }
        }
        return paragraph.replacingOccurrences(of: "\u{00AD}", with: "")
    }

    static func append(_ next: String, to paragraph: inout String) {
        append(next, to: &paragraph, separator: " ")
    }

    static func append(_ next: String, to paragraph: inout String, separator: Character) {
        guard let end = paragraph.last, let start = next.first else { return }
        let continuesHyphenatedWord = (end == "-" || end == "\u{2010}" || end == "\u{2011}")
            && paragraph.dropLast().last?.isLetter == true && start.isLetter
        if end == "\u{00AD}" {
            paragraph.removeLast()
        } else if !continuesHyphenatedWord && !isCJK(end) && !isCJK(start) {
            paragraph.append(separator)
        }
        paragraph.append(contentsOf: next)
    }

    static func isCJK(_ character: Character) -> Bool {
        guard let scalar = character.unicodeScalars.first else { return false }
        switch scalar.value {
        case 0x2E80...0x30FF, 0x31C0...0x31FF, 0x3400...0x9FFF, 0xAC00...0xD7AF,
             0xF900...0xFAFF, 0xFE30...0xFE4F, 0xFF01...0xFF65, 0x20000...0x323AF:
            return true
        default:
            return false
        }
    }
}
