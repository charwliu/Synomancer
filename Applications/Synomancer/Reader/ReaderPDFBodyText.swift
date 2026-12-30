import CoreGraphics
import CoreText
import Foundation
@_spi(PDFRendering) import PDFCore

protocol ReaderBodySelection {
    var string: String? { get }
}

protocol ReaderBodyPage {
    associatedtype Selection: ReaderBodySelection
    func editingBounds(of selection: Selection) -> CGRect
    var string: String? { get }
    var rotation: Int { get }
    var numberOfCharacters: Int { get }
    func selection(for range: NSRange) -> Selection?
    func selectionForLine(at point: CGPoint) -> Selection?
    func editingColumns() -> [[[ReaderPDFTranslation.Line]]]
}

extension PDFSelection: ReaderBodySelection {}
extension PDFPage: ReaderBodyPage {
    func editingBounds(of selection: PDFSelection) -> CGRect { selection.bounds(for: self) }

    func editingColumns() -> [[[ReaderPDFTranslation.Line]]] {
        guard let pageRef, let page = try? readingPage(),
              let lines = try? page.lines(geometry: PageGeometry(pageRef)) else { return [] }
        return ReaderPDFBodyText.editingColumns(lines, source: page.text as NSString)
    }
}

extension ReaderPDFBodyText {
    struct Paragraph {
        let bounds: CGRect
        let ranges: [Range<Int>]

        func selection<P: ReaderBodyPage>(at point: CGPoint, on page: P) -> (source: Line, lines: [P.Selection])? {
            guard let lines = ReaderPDFBodyText.selections(for: ranges, on: page) else { return nil }
            let text = ReaderPDFBodyText.paragraphText(lines)
            guard !text.isEmpty else { return nil }
            return (Line(point: point, string: text, paragraphRanges: ranges), lines)
        }
    }

    /// The editor joins wrapped lines into a single string. Keep the PDF's
    /// glyph positions separately so entering the editor never reflows it.
    struct SourceLayout {
        private struct Row {
            let start: Int
            let boxes: [CGRect]
            let bounds: CGRect
        }

        let frame: CGRect
        private let rows: [Row]

        init?<P: ReaderBodyPage>(paragraph: Paragraph, lines: [P.Selection], page: P) {
            guard let source = page.string as NSString?, paragraph.ranges.count == lines.count else { return nil }
            var rows: [Row] = []
            var joined = ""
            for (range, line) in zip(paragraph.ranges, lines) {
                guard range.lowerBound >= 0, range.upperBound <= min(source.length, page.numberOfCharacters),
                      let text = line.string?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else { return nil }
                let match = source.range(of: text, options: .literal, range: NSRange(range))
                guard match.location != NSNotFound else { return nil }
                if joined.isEmpty { joined = text } else { ReaderTranslationText.append(text, to: &joined) }
                let bounds = page.editingBounds(of: line)
                // PDFKit characterBounds indexes glyphs and may skip line separators.
                // The saved ranges and the editor both use UTF-16 string offsets.
                var boxes: [CGRect] = []
                for character in text {
                    let length = character.utf16.count
                    let span = NSRange(location: match.location + boxes.count, length: length)
                    // Some embedded fonts omit the bounds of spaces or soft hyphens.
                    // Keep the UTF-16 slot without losing the rest of the paragraph.
                    let box = page.selection(for: span).map { page.editingBounds(of: $0) } ?? .null
                    boxes.append(contentsOf: repeatElement(box, count: length))
                }
                rows.append(Row(start: joined.utf16.count - match.length, boxes: boxes, bounds: bounds))
            }
            guard !rows.isEmpty, !paragraph.bounds.isEmpty else { return nil }
            frame = paragraph.bounds
            self.rows = rows
        }

        // All returned rectangles use a top-left origin relative to the paragraph.
        private func local(_ rect: CGRect) -> CGRect {
            CGRect(x: rect.minX - frame.minX, y: frame.maxY - rect.maxY, width: rect.width, height: rect.height)
        }

        func insertionOffset(atPDFPoint point: CGPoint) -> Int {
            offset(at: CGPoint(x: point.x - frame.minX, y: frame.maxY - point.y))
        }

        func offset(at point: CGPoint) -> Int {
            let row = rows.min { abs(local($0.bounds).midY - point.y) < abs(local($1.bounds).midY - point.y) }!
            for (i, box) in row.boxes.enumerated() where !box.isEmpty && point.x < local(box).midX {
                return row.start + i
            }
            return row.start + row.boxes.count
        }

        func caret(at offset: Int) -> CGRect {
            let row = rows.last { $0.start <= offset } ?? rows[0]
            let index = offset - row.start
            let x = row.boxes.dropFirst(max(0, index)).first { !$0.isEmpty }?.minX ?? row.bounds.maxX
            return local(CGRect(x: x, y: row.bounds.minY, width: 1, height: row.bounds.height))
        }

        func selection(_ range: NSRange) -> [CGRect] {
            guard range.location != NSNotFound, range.length > 0 else { return [] }
            return rows.compactMap { row in
                let start = max(0, range.location - row.start)
                let end = min(row.boxes.count, NSMaxRange(range) - row.start)
                guard start < end else { return nil }
                let rect = row.boxes[start..<end].filter { !$0.isEmpty }.reduce(CGRect.null) { $0.union($1) }
                return rect.isEmpty ? nil : local(rect)
            }
        }
    }

    static func selection<P: ReaderBodyPage>(at point: CGPoint, on page: P) -> P.Selection? {
        guard let selection = page.selectionForLine(at: point),
              let text = selection.string, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              page.editingBounds(of: selection).insetBy(dx: -1, dy: -1).contains(point) else { return nil }
        return selection
    }

    static func paragraphs<P: ReaderBodyPage>(on page: P) -> [Paragraph] {
        guard page.rotation == 0 else { return [] }
        return paragraphs(in: page.editingColumns())
    }

    private static func paragraphs(in columns: [[[ReaderPDFTranslation.Line]]]) -> [Paragraph] {
        columns.flatMap { column in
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

    fileprivate static func editingColumns(_ lines: [PDFReadingLine], source: NSString) -> [[[ReaderPDFTranslation.Line]]] {
        let rows = lines.map { line in
            ReaderPDFTranslation.Line(text: line.text, page: 0,
                bounds: CGRect(x: line.bounds.minX, y: -line.bounds.maxY,
                               width: line.bounds.width, height: line.bounds.height), sourceRange: line.range)
        }
        return ReaderPDFTranslation.searchColumns(in: rows, keepsWrappedSpanningRows: true, source: source)
    }

    static func markupParagraphs(_ page: PDFReadingPage, _ geometry: PageGeometry, _ covered: [Int: [NSRange]])
        throws -> [[(text: String, slots: [Int])]] {
        let source = page.text as NSString
        let columns = editingColumns(try page.lines(geometry: geometry), source: source)
        // Keep pathological pages on the individual excerpt path.
        let rangeCount = covered.values.reduce(0) { $0 + $1.count }
        var remaining = 2_000_000
        return try paragraphs(in: columns).compactMap { paragraph in
            try Task.checkCancellation()
            var spans: [(text: String, slots: [Int])] = []
            var hasMarkup = false
            var previousText = ""
            for range in paragraph.ranges {
                guard range.lowerBound >= 0, range.upperBound <= source.length, !range.isEmpty else { continue }
                let line = source.substring(with: NSRange(range))
                let visible = line.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !visible.isEmpty else { continue }
                let visibleRange = (line as NSString).range(of: visible)
                let start = range.lowerBound + visibleRange.location
                let end = start + visibleRange.length
                remaining -= rangeCount
                guard remaining >= 0 else { throw PDFUnsupported("annotation paragraph complexity") }
                var boundaries: Set<Int> = [start, end]
                let hits = covered.compactMap { mark -> (id: Int, ranges: [NSRange])? in
                    let overlaps = mark.value.map { NSIntersectionRange($0, NSRange(start..<end)) }.filter { $0.length > 0 }
                    for overlap in overlaps {
                        boundaries.insert(overlap.location)
                        boundaries.insert(NSMaxRange(overlap))
                    }
                    return overlaps.isEmpty ? nil : (mark.key, overlaps)
                }
                if !previousText.isEmpty {
                    // CJK line wraps need no separator. Keep any inserted Western word space nonbreaking.
                    let nonbreakingSpace: Character = "\u{00A0}"
                    let length = previousText.utf16.count
                    ReaderTranslationText.append(visible, to: &previousText, separator: nonbreakingSpace)
                    if previousText.utf16.count > length + visibleRange.length {
                        spans.append((String(nonbreakingSpace), []))
                    }
                }
                previousText = visible
                let ordered = boundaries.sorted()
                remaining -= ordered.count * hits.reduce(0) { $0 + $1.ranges.count }
                guard remaining >= 0 else { throw PDFUnsupported("annotation paragraph complexity") }
                for (lower, upper) in zip(ordered, ordered.dropFirst()) {
                    let ids = hits.filter { $0.ranges.contains { NSLocationInRange(lower, $0) } }.map(\.id)
                    if !ids.isEmpty { hasMarkup = true }
                    let text = source.substring(with: NSRange(lower..<upper)).replacingOccurrences(of: "\u{00AD}", with: "")
                    if !text.isEmpty { spans.append((text, ids.sorted())) }
                }
            }
            return hasMarkup ? spans : nil
        }
    }

    private static func continuesEditingParagraph(_ next: ReaderPDFTranslation.Line, after previous: ReaderPDFTranslation.Line,
                                                  first: ReaderPDFTranslation.Line) -> Bool {
        if ReaderPDFTranslation.startsListItem(next.text) { return false }
        guard let before = previous.bounds, let current = next.bounds else { return true }
        let height = max(before.height, current.height)
        guard min(before.height, current.height) >= height * 0.83 else { return false }
        if ReaderPDFTranslation.startsListItem(first.text) {
            let advance = current.midY - before.midY
            let markerX = first.bounds?.minX ?? before.minX
            let endsSentence = previous.text.last.map { ".!?。！？；;".contains($0) } ?? false
            if endsSentence, current.minX <= markerX + height * 0.8 { return false }
            return advance < height * 1.55 && current.minX >= markerX
        }
        return true
    }

    static func selections<P: ReaderBodyPage>(for ranges: [Range<Int>], on page: P) -> [P.Selection]? {
        var selections: [P.Selection] = []
        let count = page.numberOfCharacters
        for range in ranges {
            guard range.lowerBound >= 0, range.upperBound <= count, !range.isEmpty,
                  let selection = page.selection(for: NSRange(range)), selection.string != nil else { return nil }
            selections.append(selection)
        }
        return selections.isEmpty ? nil : selections
    }

    static func paragraphText<S: ReaderBodySelection>(_ lines: [S]) -> String {
        var result = ""
        for line in lines {
            guard let text = line.string?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else { continue }
            if result.isEmpty { result = text }
            else { ReaderTranslationText.append(text, to: &result) }
        }
        return result
    }

    static func comparable(_ text: String) -> String {
        String(text.precomposedStringWithCanonicalMapping.filter { !$0.isWhitespace && $0 != "\u{00AD}" })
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

        let canvas = try PDFOutput()
        try canvas.drawPage(in: page) { context in
            if let ink = edit.style.foreground {
                context.setFillColor(red: ink.red, green: ink.green, blue: ink.blue, alpha: ink.alpha)
            }
            for (line, origin) in zip(lines, origins) {
                try write(line, text: text.string as NSString, to: context,
                          at: CGAffineTransform(translationX: edit.frame.minX + origin.x, y: origin.y + offset))
            }
        }
        return try canvas.finish()
    }

    // Use the shaped positions and fallback fonts without drawing into a system PDF context.
    static func write(_ line: CTLine, text: NSString, to page: PDFOutputPage, at transform: CGAffineTransform) throws {
        guard let runs = CTLineGetGlyphRuns(line) as? [CTRun] else { throw ReaderFailure.unsupportedPDFBodyText }
        for run in runs {
            try Task.checkCancellation()
            let attributes = CTRunGetAttributes(run) as NSDictionary
            guard let value = attributes[kCTFontAttributeName] else { throw ReaderFailure.unsupportedPDFBodyText }
            let font = value as! CTFont
            let name = CTFontCopyPostScriptName(font) as String
            let size = CTFontGetSize(font)
            let count = CTRunGetGlyphCount(run)
            guard count > 0 else { continue }
            var glyphs = [CGGlyph](repeating: 0, count: count)
            var positions = [CGPoint](repeating: .zero, count: count)
            var indices = [CFIndex](repeating: 0, count: count)
            CTRunGetGlyphs(run, CFRange(), &glyphs)
            CTRunGetPositions(run, CFRange(), &positions)
            CTRunGetStringIndices(run, CFRange(), &indices)
            let range = CTRunGetStringRange(run)
            let starts = Set(indices).sorted()
            let ends = starts.dropFirst() + [range.location + range.length]
            let boundaries = Dictionary(uniqueKeysWithValues: zip(starts, ends))
            for i in glyphs.indices {
                let start = indices[i]
                guard start >= 0, let end = boundaries[start], start < end, end <= text.length,
                      i == 0 || start != indices[i - 1] else { throw ReaderFailure.unsupportedPDFBodyText }
                let cluster = text.substring(with: NSRange(location: start, length: end - start))
                var glyph = glyphs[i]
                let scale = 1000 / size
                let advance = CTFontGetAdvancesForGlyphs(font, .horizontal, &glyph, nil, 1) * scale
                let matrix = CGAffineTransform(translationX: positions[i].x, y: positions[i].y).concatenating(transform)
                try page.glyph(glyph, text: cluster, font: name, size: size, matrix: matrix, advance: advance) {
                    var t = CGAffineTransform(scaleX: scale, y: scale)
                    return CTFontCreatePathForGlyph(font, glyph, &t)
                }
            }
        }
    }

    #if os(macOS)
    static func movePreview(for edit: Edit, baseline: CGFloat?, crop: CGRect) -> PDFDocumentRef? {
        guard let data = try? typeset(edit, baseline: baseline, page: crop) else { return nil }
        return try? PDFDocumentRef(data: data)
    }
    #endif
}
