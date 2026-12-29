import CoreGraphics
import Foundation
#if READER_LIBRARY_TESTS
import PDFKit
#else
@_spi(PDFRendering) import PDFCore
#endif

enum ReaderPDFSelectionCopies {
    static func textWithoutOverlaps(in selection: PDFSelection) -> String? {
        guard let document = selection.pages.first?.document, !document.isLocked, document.allowsCopying,
              let original = selection.string else { return nil }
        let text = original as NSString
        var cursor = 0
        var removals: [NSRange] = []
        var pageTexts: [PDFPage: NSString] = [:]
        for line in selection.selectionsByLine() {
            guard let visible = line.string, !visible.isEmpty else { continue }
            let match = text.range(of: visible, options: .literal, range: NSRange(cursor..<text.length))
            guard match.location != NSNotFound else { return nil }
            cursor = NSMaxRange(match)
            guard let page = line.pages.first, page.document === document, line.numberOfTextRanges(on: page) == 1,
                  let source = pageTexts[page] ?? (page.string as NSString?) else { continue }
            pageTexts[page] = source
            let range = line.range(at: 0, on: page)
            guard range.location >= 0, range.location <= source.length, range.length > 0,
                  range.length <= source.length - range.location else { continue }
            let raw = source.substring(with: range) as NSString
            let visibleRange = raw.range(of: visible, options: .literal)
            guard visibleRange.location != NSNotFound,
                  raw.substring(to: visibleRange.location).allSatisfy(\.isWhitespace),
                  raw.substring(from: NSMaxRange(visibleRange)).allSatisfy(\.isWhitespace) else { continue }
            let copies = overlappingCopies(in: visible, pageOffset: range.location + visibleRange.location, on: page)
            removals += copies.map { NSRange(location: match.location + $0.lowerBound, length: $0.count) }
        }
        guard !removals.isEmpty else { return nil }
        let result = NSMutableString(string: original)
        for range in removals.reversed() { result.deleteCharacters(in: range) }
        return result as String
    }

    private static func overlappingCopies(in text: String, pageOffset: Int, on page: PDFPage) -> [Range<Int>] {
        let characters = Array(text)
        guard characters.count >= 2 else { return [] }
        var offsets = [0]
        var endOffset = 0
        for character in characters {
            endOffset += String(character).utf16.count
            offsets.append(endOffset)
        }

        var copies: [Range<Int>] = []
        var start = 0
        while start + 1 < characters.count {
            defer { start += 1 }
            guard !characters[start].isWhitespace else { continue }
            let maximumLength = min(80, (characters.count - start) / 2)
            for length in (1...maximumLength).reversed() {
                let middle = start + length
                let end = middle + length
                guard characters[start] == characters[middle], !characters[middle - 1].isWhitespace,
                      characters[start..<middle].elementsEqual(characters[middle..<end]),
                      let first = page.selection(for: NSRange((pageOffset + offsets[start])..<(pageOffset + offsets[middle])))
                else { continue }
                let originalBounds = first.bounds(for: page)
                var next = middle
                while next + length <= characters.count {
                    let end = next + length
                    guard characters[start..<middle].elementsEqual(characters[next..<end]),
                          let candidate = page.selection(for: NSRange((pageOffset + offsets[next])..<(pageOffset + offsets[end]))),
                          overlaps(originalBounds, candidate.bounds(for: page)) else { break }
                    next = end
                }
                guard next > middle else { continue }
                copies.append(offsets[middle]..<offsets[next])
                start = next - 1
                break
            }
        }
        return copies
    }

    static func overlaps(_ first: CGRect, _ second: CGRect) -> Bool {
        // Equal text in adjacent diagram nodes is still two distinct selections.
        let shared = first.intersection(second)
        let height = min(first.height, second.height)
        return !shared.isEmpty && height >= max(first.height, second.height) * 0.75
            && shared.width >= min(first.width, second.width) * 0.5 && shared.height >= height * 0.8
    }
}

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

    #if !READER_LIBRARY_TESTS
    /// The viewer hits UTF-8 clusters. Only consult the document-level
    /// paragraph/lexicon for Han text, never during a drag or for Latin words.
    @concurrent static func fragments(_ data: Data, _ hitPage: PDFReadingPage, _ hit: PDFTextPosition)
        async throws -> [PDFTextFragment]? {
        let bytes = hitPage.text.utf8
        guard hit.page == hitPage.number, (0..<bytes.count).contains(hit.offset) else { return nil }
        let position = bytes.index(bytes.startIndex, offsetBy: hit.offset)
        guard let index = String.Index(position, within: hitPage.text) else { return nil }
        let offset = index.utf16Offset(in: hitPage.text)
        let range = (hitPage.text as NSString).rangeOfComposedCharacterSequence(at: offset)
        guard let cluster = Range(range),
              ReaderWordSelection.chineseWord(in: hitPage.text, paragraph: cluster, at: offset) != nil else { return nil }
        try Task.checkCancellation()
        guard let document = PDFDocument(data: data), !document.isLocked, document.allowsCopying,
              let page = document.page(at: hit.page - 1), page.string?.utf8.elementsEqual(bytes) == true,
              let word = chineseWord(in: document, on: page, hit: cluster, source: hitPage.text as NSString)
        else { return nil }
        var result = [PDFTextFragment]()
        for owner in word.selection.pages {
            try Task.checkCancellation()
            // Viewer commands support one contiguous fragment per page.
            guard word.selection.numberOfTextRanges(on: owner) == 1,
                  let selected = Range(word.selection.range(at: 0, on: owner)),
                  let fragment = try? owner.readingPage().passage(utf16: [selected]).first else { return nil }
            result.append(fragment)
        }
        return result.isEmpty ? nil : result.sorted { $0.page < $1.page }
    }
    #endif

    static func chineseWord(at point: CGPoint, on page: PDFPage) -> Self? {
        guard let document = page.document, !document.isLocked, document.allowsCopying,
              let source = page.string as NSString?, let hit = character(at: point, on: page, source: source)
        else { return nil }
        return chineseWord(in: document, on: page, hit: hit, source: source)
    }

    private static func chineseWord(in document: PDFDocument, on page: PDFPage, hit: Range<Int>, source: NSString) -> Self? {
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
        guard let nearby, let ranges = PDFTaggedSelection.paragraph(for: nearby, page: index, offset: offset)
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

    static func character(at point: CGPoint, on page: PDFPage, source: NSString) -> Range<Int>? {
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
