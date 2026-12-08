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

    static func comparable(_ text: String) -> String {
        String(text.precomposedStringWithCanonicalMapping.filter { !$0.isWhitespace && $0 != "\u{00AD}" })
    }

    static func textWithoutSelection(_ selection: PDFSelection, on page: PDFPage) throws -> String {
        guard let string = page.string else { throw ReaderFailure.unsupportedPDFBodyText }
        let original = string as NSString
        let count = selection.numberOfTextRanges(on: page)
        let ranges = (0..<count).map { selection.range(at: $0, on: page) }.sorted { $0.location < $1.location }
        let remaining = NSMutableString(string: string)
        var end = 0
        var selected = ""
        for range in ranges {
            guard range.location >= end, range.location <= original.length,
                  range.length <= original.length - range.location else { throw ReaderFailure.unsupportedPDFBodyText }
            selected += original.substring(with: range)
            end = range.location + range.length
        }
        guard !ranges.isEmpty, comparable(selected) == comparable(selection.string ?? "") else {
            throw ReaderFailure.unsupportedPDFBodyText
        }
        for range in ranges.reversed() { remaining.deleteCharacters(in: range) }
        return comparable(remaining as String)
    }

    static func preservesOtherLines(of page: PDFPage, excluding removed: PDFSelection, in revised: PDFPage) -> Bool {
        let box = page.bounds(for: .cropBox)
        let originalLines = page.selection(for: box)?.selectionsByLine() ?? []
        let remainingLines = revised.selection(for: box)?.selectionsByLine() ?? []
        let target = removed.bounds(for: page)
        let removedText = comparable(removed.string ?? "")
        var available: [String: [CGRect]] = [:]
        for line in remainingLines {
            let key = comparable(line.string ?? "")
            if !key.isEmpty { available[key, default: []].append(line.bounds(for: revised)) }
        }
        for line in originalLines {
            let key = comparable(line.string ?? "")
            let bounds = line.bounds(for: page)
            if key.isEmpty || (key == removedText
                && abs(bounds.minX - target.minX) <= 0.1 && abs(bounds.minY - target.minY) <= 0.1) { continue }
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
}
