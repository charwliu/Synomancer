import CoreGraphics
import CoreText
import Foundation
import PDFKit

enum ReaderPDFBodyText {
    enum Alignment: String, CaseIterable, Codable, Sendable {
        case left, center, right, justified

        var coreTextValue: CTTextAlignment {
            switch self {
            case .left: .left
            case .center: .center
            case .right: .right
            case .justified: .justified
            }
        }
    }

    struct Line: Codable, Sendable {
        let point: CGPoint
        let string: String
        var paragraphRanges: [Range<Int>]? = nil
    }

    struct Paragraph {
        let bounds: CGRect
        let ranges: [Range<Int>]

        func selection(at point: CGPoint, on page: PDFPage) -> (source: Line, lines: [PDFSelection])? {
            guard let lines = ReaderPDFBodyText.selections(for: ranges, on: page) else { return nil }
            let text = ReaderPDFBodyText.paragraphText(lines)
            guard !text.isEmpty else { return nil }
            return (Line(point: point, string: text, paragraphRanges: ranges), lines)
        }
    }

    struct Edit: Codable, Sendable {
        let pageID: String
        let original: Line?
        let text: String
        let frame: CGRect
        let style: ReaderPDFTextStyle
        let alignment: Alignment

        var isValid: Bool {
            text.utf8.count <= 65_536 && (original?.string.utf8.count ?? 0) <= 65_536
                && (original?.paragraphRanges.map { !$0.isEmpty && $0.count <= 1024
                    && $0.allSatisfy { $0.lowerBound >= 0 && !$0.isEmpty } } ?? true)
                && style.isValid && style.rotation == 0 && style.background == nil
                && [frame.minX, frame.minY, frame.width, frame.height,
                    original?.point.x ?? 0, original?.point.y ?? 0].allSatisfy { $0.isFinite && abs($0) <= 1e7 }
                && !frame.isEmpty
        }
    }

    static func selection(at point: CGPoint, on page: PDFPage) -> PDFSelection? {
        guard let selection = page.selectionForLine(at: point),
              let text = selection.string, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              selection.bounds(for: page).insetBy(dx: -1, dy: -1).contains(point) else { return nil }
        return selection
    }

    static func paragraphs(on page: PDFPage) -> [Paragraph] {
        guard page.rotation == 0 else { return [] }
        return ReaderPDFTranslation.searchColumns(on: page, keepsWrappedSpanningRows: true).flatMap { column in
            column.flatMap { rows in
                var blocks: [[ReaderPDFTranslation.Line]] = []
                for row in rows {
                    if let block = blocks.last, let previous = block.last,
                       continuesEditingParagraph(row, after: previous, first: block[0]) {
                        blocks[blocks.count - 1].append(row)
                    } else {
                        blocks.append([row])
                    }
                }
                return blocks
            }.compactMap { lines in
                let ranges = lines.compactMap(\.sourceRange)
                guard ranges.count == lines.count else { return nil }
                let bounds = lines.compactMap(\.bounds).reduce(CGRect.null) { result, row in
                    result.union(CGRect(x: row.minX, y: -row.maxY, width: row.width, height: row.height))
                }
                guard !bounds.isEmpty else { return nil }
                return Paragraph(bounds: bounds, ranges: ranges)
            }
        }
    }

    private static func continuesEditingParagraph(_ next: ReaderPDFTranslation.Line, after previous: ReaderPDFTranslation.Line,
                                                  first: ReaderPDFTranslation.Line) -> Bool {
        if startsListItem(next.text) { return false }
        guard let before = previous.bounds, let current = next.bounds else { return true }
        let height = max(before.height, current.height)
        guard min(before.height, current.height) >= height * 0.83 else { return false }
        if startsListItem(first.text) {
            let advance = current.midY - before.midY
            let markerX = first.bounds?.minX ?? before.minX
            let endsSentence = previous.text.last.map { ".!?。！？；;".contains($0) } ?? false
            if endsSentence, current.minX <= markerX + height * 0.8 { return false }
            return advance < height * 1.55 && current.minX >= markerX
        }
        return true
    }

    private static func startsListItem(_ text: String) -> Bool {
        guard let first = text.first else { return false }
        if "•‣◦▪▫●○∙".contains(first) { return true }
        guard first.isNumber else { return false }
        let suffix = text.drop(while: \.isNumber)
        guard let marker = suffix.first else { return false }
        let content = suffix.dropFirst()
        if "、）".contains(marker) { return !content.isEmpty }
        return ".)．".contains(marker) && content.first?.isWhitespace == true
    }

    static func selections(for ranges: [Range<Int>], on page: PDFPage) -> [PDFSelection]? {
        var selections: [PDFSelection] = []
        let count = page.numberOfCharacters
        for range in ranges {
            guard range.lowerBound >= 0, range.upperBound <= count, !range.isEmpty,
                  let selection = page.selection(for: NSRange(range)), selection.string != nil else { return nil }
            selections.append(selection)
        }
        return selections.isEmpty ? nil : selections
    }

    static func paragraphText(_ lines: [PDFSelection]) -> String {
        var result = ""
        for line in lines {
            guard let text = line.string?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else { continue }
            if result.isEmpty { result = text }
            else { ReaderTranslationText.append(text, to: &result) }
        }
        return result
    }

    static func insertionOffset(at point: CGPoint, on page: PDFPage, lines: [PDFSelection],
                                ranges: [Range<Int>]) -> Int? {
        let character = page.characterIndex(at: point)
        guard let index = ranges.firstIndex(where: { $0.contains(character) }), lines.indices.contains(index),
              let source = page.string as NSString?, ranges[index].upperBound <= source.length,
              let first = lines[index].string?.trimmingCharacters(in: .whitespacesAndNewlines).first else { return nil }
        let range = ranges[index]
        let raw = source.substring(with: NSRange(range)) as NSString
        let visible = raw.range(of: String(first))
        guard visible.location != NSNotFound else { return nil }
        var prefix = paragraphText(Array(lines.prefix(index)))
        if prefix.isEmpty { prefix = String(first) }
        else { ReaderTranslationText.append(String(first), to: &prefix) }
        let bounds = page.characterBounds(at: character)
        let trailing = point.x > bounds.midX ? 1 : 0
        return prefix.utf16.count - String(first).utf16.count + max(0, character - range.lowerBound - visible.location + trailing)
    }

    static func comparable(_ text: String) -> String {
        String(text.precomposedStringWithCanonicalMapping.filter { !$0.isWhitespace && $0 != "\u{00AD}" })
    }

    static func textWithoutSelections(_ selections: [PDFSelection], on page: PDFPage) throws -> String {
        guard let string = page.string else { throw ReaderFailure.unsupportedPDFBodyText }
        let original = string as NSString
        let ranges = selections.flatMap { selection in
            (0..<selection.numberOfTextRanges(on: page)).map { selection.range(at: $0, on: page) }
        }.sorted { $0.location < $1.location }
        let remaining = NSMutableString(string: string)
        var end = 0
        var selected = ""
        for range in ranges {
            guard range.location >= end, range.location <= original.length,
                  range.length <= original.length - range.location else { throw ReaderFailure.unsupportedPDFBodyText }
            selected += original.substring(with: range)
            end = range.location + range.length
        }
        guard !ranges.isEmpty, comparable(selected) == comparable(selections.compactMap(\.string).joined()) else {
            throw ReaderFailure.unsupportedPDFBodyText
        }
        for range in ranges.reversed() { remaining.deleteCharacters(in: range) }
        return comparable(remaining as String)
    }

    static func preservesOtherLines(of page: PDFPage, excluding removed: [PDFSelection], in revised: PDFPage) -> Bool {
        let box = page.bounds(for: .cropBox)
        let originalLines = page.selection(for: box)?.selectionsByLine() ?? []
        let remainingLines = revised.selection(for: box)?.selectionsByLine() ?? []
        let targets = removed.map { (comparable($0.string ?? ""), $0.bounds(for: page)) }
        var available: [String: [CGRect]] = [:]
        for line in remainingLines {
            let key = comparable(line.string ?? "")
            if !key.isEmpty { available[key, default: []].append(line.bounds(for: revised)) }
        }
        for line in originalLines {
            let key = comparable(line.string ?? "")
            let bounds = line.bounds(for: page)
            if key.isEmpty || targets.contains(where: { text, target in
                key == text && abs(bounds.minX - target.minX) <= 0.1 && abs(bounds.minY - target.minY) <= 0.1
            }) { continue }
            guard let match = available[key]?.firstIndex(where: {
                abs($0.minX - bounds.minX) <= 0.1 && abs($0.minY - bounds.minY) <= 0.1
                    && abs($0.width - bounds.width) <= 0.1 && abs($0.height - bounds.height) <= 0.1
            }) else { return false }
            available[key]?.remove(at: match)
        }
        return true
    }

    static func typeset(_ edit: Edit, baseline: CGFloat?, page: CGRect) throws -> Data {
        let font = edit.style.fontName.map { CTFontCreateWithName($0 as CFString, edit.style.size, nil) }
            ?? CTFontCreateUIFontForLanguage(.system, edit.style.size, nil)
            ?? CTFontCreateWithName("Helvetica" as CFString, edit.style.size, nil)
        let color = edit.style.foreground?.cgColor ?? CGColor(gray: 0, alpha: 1)
        var alignment = edit.alignment.coreTextValue
        let paragraph = withUnsafePointer(to: &alignment) {
            var setting = CTParagraphStyleSetting(spec: .alignment, valueSize: MemoryLayout<CTTextAlignment>.size, value: $0)
            return CTParagraphStyleCreate(&setting, 1)
        }
        let text = NSAttributedString(string: edit.text, attributes: [
            NSAttributedString.Key(kCTFontAttributeName as String): font,
            NSAttributedString.Key(kCTForegroundColorAttributeName as String): color,
            NSAttributedString.Key(kCTParagraphStyleAttributeName as String): paragraph,
        ])
        let setter = CTFramesetterCreateWithAttributedString(text)
        let width = min(edit.frame.width, page.maxX - edit.frame.minX)
        let height = edit.frame.maxY - page.minY
        guard width >= 1, height >= 1 else { throw ReaderFailure.pdfTextBoxOverflow }
        let layout = CGPath(rect: CGRect(x: 0, y: 0, width: width, height: height), transform: nil)
        let frame = CTFramesetterCreateFrame(setter, CFRange(), layout, nil)
        guard CTFrameGetVisibleStringRange(frame).length == text.length,
              let lines = CTFrameGetLines(frame) as? [CTLine], !lines.isEmpty else {
            throw ReaderFailure.pdfTextBoxOverflow
        }
        var origins = [CGPoint](repeating: .zero, count: lines.count)
        CTFrameGetLineOrigins(frame, CFRange(), &origins)
        let offset = baseline.map { $0 - origins[0].y } ?? page.minY
        let top = origins[0].y + offset + CTFontGetAscent(font)
        let bottom = origins[lines.count - 1].y + offset - CTFontGetDescent(font)
        guard top <= page.maxY + 0.5, bottom >= page.minY - 0.5 else { throw ReaderFailure.pdfTextBoxOverflow }

        let data = NSMutableData()
        var box = page
        guard let consumer = CGDataConsumer(data: data as CFMutableData),
              let context = CGContext(consumer: consumer, mediaBox: &box, nil) else {
            throw ReaderFailure.unsupportedPDFBodyText
        }
        context.beginPDFPage(nil)
        for (line, origin) in zip(lines, origins) {
            context.textPosition = CGPoint(x: edit.frame.minX + origin.x, y: origin.y + offset)
            CTLineDraw(line, context)
        }
        context.endPDFPage()
        context.closePDF()
        return data as Data
    }

    #if os(macOS)
    static func movePreview(for edit: Edit, baseline: CGFloat?, crop: CGRect) -> CGPDFDocument? {
        guard let data = try? typeset(edit, baseline: baseline, page: crop),
              let provider = CGDataProvider(data: data as CFData) else { return nil }
        return CGPDFDocument(provider)
    }
    #endif
}
