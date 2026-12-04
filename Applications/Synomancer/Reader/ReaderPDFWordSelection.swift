import Foundation
import PDFKit

struct ReaderPDFWordSelection {
    let selection: PDFSelection
    let text: String

    private struct Fragment {
        let page: PDFPage
        let source: Range<Int>
        let logical: Range<Int>
    }

    func matches(_ other: PDFSelection?) -> Bool {
        guard let other, selection.pages.count == other.pages.count else { return false }
        return selection.pages.allSatisfy { page in
            let count = selection.numberOfTextRanges(on: page)
            return other.pages.contains { $0 === page } && count == other.numberOfTextRanges(on: page)
                && (0..<count).allSatisfy { selection.range(at: $0, on: page) == other.range(at: $0, on: page) }
        }
    }

    static func chineseWord(at point: CGPoint, on page: PDFPage) -> Self? {
        guard let document = page.document, !document.isLocked, document.allowsCopying,
              let source = page.string as NSString?, let hit = character(at: point, on: page, source: source)
        else { return nil }
        let language = language(in: document)
        guard ReaderWordSelection.chineseWord(in: source as String, paragraph: hit, at: hit.lowerBound,
                                               language: language) != nil else { return nil }
        let index = document.index(for: page)
        guard (0..<document.pageCount).contains(index) else { return nil }
        let ranges: [(PDFPage, Range<Int>)]
        if let tagged = taggedParagraph(in: document, at: index, offset: hit.lowerBound) {
            ranges = tagged
        } else {
            let rows = ReaderPDFTranslation.readingParagraphs(ReaderPDFTranslation.readingLines(on: page, pageIndex: index))
            ranges = rows.first { row in row.contains { $0.sourceRange?.contains(hit.lowerBound) == true } }?
                .compactMap { row in row.sourceRange.map { (page, $0) } } ?? [(page, hit)]
        }
        return word(in: ranges, on: page, offset: hit.lowerBound, language: language)
    }

    private static func taggedParagraph(in document: PDFDocument, at index: Int, offset: Int) -> [(PDFPage, Range<Int>)]? {
        guard let pdf = document.documentRef, let catalog = pdf.catalog,
              CGPDFDictionaryGetDictionary(catalog, "StructTreeRoot", nil) else { return nil }
        defer { withExtendedLifetime(pdf) {} }
        var nearby: PDFSelection?
        for number in max(0, index - 1)...min(document.pageCount - 1, index + 1) {
            guard let page = document.page(at: number), let pageText = page.selection(for: page.bounds(for: .cropBox)) else { continue }
            if let nearby { nearby.add(pageText) }
            else { nearby = pageText }
        }
        guard let nearby, let ranges = ReaderPDFTaggedSelection.paragraph(for: nearby, page: index, offset: offset)
        else { return nil }
        return ranges.compactMap { piece in document.page(at: piece.page).map { ($0, piece.range) } }
    }

    private static func word(in ranges: [(PDFPage, Range<Int>)], on page: PDFPage,
                             offset: Int, language: String?) -> Self? {
        var logical = ""
        var length = 0
        var hit: Int?
        var fragments: [Fragment] = []
        for (owner, range) in ranges {
            guard let text = owner.string as NSString?, range.upperBound <= text.length,
                  let content = trimmed(range, in: text) else { continue }
            if !fragments.isEmpty {
                logical.append("\n")
                length += 1
            }
            if owner === page, content.contains(offset) { hit = length + offset - content.lowerBound }
            logical.append(text.substring(with: NSRange(content)))
            fragments.append(Fragment(page: owner, source: content, logical: length..<(length + content.count)))
            length += content.count
        }
        guard let hit, let word = ReaderWordSelection.chineseWord(in: logical, paragraph: 0..<length, at: hit, language: language)
        else { return nil }
        var selection: PDFSelection?
        var text = ""
        for fragment in fragments where fragment.logical.overlaps(word) {
            let part = word.clamped(to: fragment.logical)
            let delta = fragment.source.lowerBound - fragment.logical.lowerBound
            let range = NSRange((part.lowerBound + delta)..<(part.upperBound + delta))
            guard let value = fragment.page.selection(for: range), let source = fragment.page.string as NSString?
            else { return nil }
            if let selection { selection.add(value) }
            else { selection = value }
            text.append(source.substring(with: range))
        }
        let normalized = ReaderTranslationText.text(text, paragraphs: [0..<text.utf16.count])
            .replacingOccurrences(of: "\u{200B}", with: "")
        return selection.map { Self(selection: $0, text: normalized) }
    }

    private static func trimmed(_ range: Range<Int>, in text: NSString) -> Range<Int>? {
        var start = range.lowerBound
        var end = range.upperBound
        func isSpace(_ offset: Int) -> Bool {
            Unicode.Scalar(text.character(at: offset)).map(CharacterSet.whitespacesAndNewlines.contains) ?? false
        }
        while start < end, isSpace(start) { start += 1 }
        while start < end, isSpace(end - 1) { end -= 1 }
        return start < end ? start..<end : nil
    }

    private static func character(at point: CGPoint, on page: PDFPage, source: NSString) -> Range<Int>? {
        func hit(_ offset: Int) -> Range<Int>? {
            guard (0..<source.length).contains(offset) else { return nil }
            let cluster = source.rangeOfComposedCharacterSequence(at: offset)
            guard let selection = page.selection(for: cluster), selection.bounds(for: page).contains(point) else { return nil }
            return cluster.location..<NSMaxRange(cluster)
        }
        if let direct = hit(page.characterIndex(at: point)) { return direct }
        guard let line = page.selectionForLine(at: point) else { return nil }
        for index in 0..<line.numberOfTextRanges(on: page) {
            let range = line.range(at: index, on: page)
            guard range.location < source.length, range.length <= source.length - range.location else { continue }
            var offset = range.location
            while offset < NSMaxRange(range) {
                if let cluster = hit(offset) { return cluster }
                offset = NSMaxRange(source.rangeOfComposedCharacterSequence(at: offset))
            }
        }
        return nil
    }

    private static func language(in document: PDFDocument) -> String? {
        guard let pdf = document.documentRef, let catalog = pdf.catalog else { return nil }
        defer { withExtendedLifetime(pdf) {} }
        var string: CGPDFStringRef?
        guard CGPDFDictionaryGetString(catalog, "Lang", &string), let string else { return nil }
        return CGPDFStringCopyTextString(string).map { $0 as String }
    }
}
