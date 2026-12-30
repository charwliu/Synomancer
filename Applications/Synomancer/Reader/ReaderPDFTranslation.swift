import Foundation
import CoreGraphics
import SwiftText

enum ReaderPDFTranslation {
    // PDFKit uses the same menu-item identifier for Look Up and Translate on macOS.
    // Match the complete command form, leaving arbitrary selected words inside the quotes.
    static func isSystemTranslationTitle(_ title: String) -> Bool {
        switch title {
        case "Translate", "翻译", "翻譯", "翻訳": return true
        default:
            return (title.hasPrefix("Translate “") && title.hasSuffix("”"))
                || (title.hasPrefix("翻译“") && title.hasSuffix("”"))
                || (title.hasPrefix("翻譯「") && title.hasSuffix("」"))
                || (title.hasPrefix("“") && title.hasSuffix("”を翻訳"))
        }
    }

    struct Line {
        let text: String
        let page: Int
        // Coordinates follow the displayed page, with y increasing downwards.
        let bounds: CGRect?
        var startsParagraph = false
        var sourceRange: Range<Int>?
        var recognition: ReaderPDFRecognizedLine?
        var highlightBounds: CGRect?
    }

    struct Passage {
        var text: String
        var bounds: [CGRect]
    }

    static func segmentedText(_ passages: [String], hasOCR: Bool = false) -> String {
        (try? PDFTextSegmenter(passages: passages, hasOCR: hasOCR).text()) ?? ""
    }

    static func isRunningMatter(_ line: Line, margins: [Int: [CGRect]]) -> Bool {
        guard let row = line.bounds, let fragments = margins[line.page] else { return false }
        return fragments.contains { fragment in
            abs(fragment.midY - row.midY) < fragment.height * 0.5
                && (fragment.minX...fragment.maxX).contains(row.midX)
        }
    }

    private struct MarginLine {
        let bounds: CGRect
        let text: String
        let isTop: Bool
        let distance: CGFloat
        let inset: CGFloat
        let number: Int?

        func repeats(_ other: MarginLine, pagesApart: Int) -> Bool {
            guard isTop == other.isTop, abs(distance - other.distance) < 0.018,
                  min(bounds.height, other.bounds.height) >= max(bounds.height, other.bounds.height) * 0.75 else { return false }
            if let number, let otherNumber = other.number { return otherNumber - number == pagesApart }
            return text == other.text && abs(inset - other.inset) < 0.04
        }
    }

    static func repeatedMargins(on pages: [Int], page: (Int) -> CGRect?, lines: (Int) -> [Line],
                                pageLabel: ((Int) -> String?)? = nil) -> [Int: [CGRect]] {
        guard pages.count > 1 || pageLabel != nil else { return [:] }
        let margin = 0.085
        var candidates: [Int: [MarginLine]] = [:]
        var result: [Int: [CGRect]] = [:]
        for index in pages {
            guard let box = page(index), !box.isEmpty else { continue }
            let rows = lines(index).compactMap { line -> (text: String, bounds: CGRect)? in line.bounds.map { (line.text, $0) } }
            let hasBody = rows.contains { (margin...(1 - margin)).contains(($0.bounds.midY - box.minY) / box.height) }
            let label = pageLabel?(index)
            for (value, bounds) in rows {
                let distanceFromTop = (bounds.midY - box.minY) / box.height
                let isTop = distanceFromTop < 0.5
                let distance = isTop ? distanceFromTop : 1 - distanceFromTop
                guard (0...margin).contains(distance) else { continue }
                // The nearest distinct baseline toward the body must leave a gap.
                let inside = rows.compactMap { other -> (gap: CGFloat, height: CGFloat)? in
                    let gap = isTop ? other.bounds.midY - bounds.midY : bounds.midY - other.bounds.midY
                    return gap > min(bounds.height, other.bounds.height) * 0.5 ? (gap, other.bounds.height) : nil
                }.min { $0.gap < $1.gap }
                let text = value.split(whereSeparator: \.isWhitespace).joined(separator: " ")
                let number = pageNumber(in: text)
                let matchesLabel = label.map { $0.caseInsensitiveCompare(text) == .orderedSame
                    || (number != nil && Int($0) == number) } == true
                let isLabel = matchesLabel && (number != nil || text.range(of: #"^[IVXLCDM]+$"#,
                    options: [.regularExpression, .caseInsensitive]) != nil)
                let separated = inside.map { $0.gap >= max(bounds.height, $0.height) * 1.4 } ?? (rows.count == 1)
                guard separated else { continue }
                if isLabel { result[index, default: []].append(bounds) }
                guard hasBody else { continue }
                let inset = min(bounds.minX - box.minX, box.maxX - bounds.maxX) / box.width
                candidates[index, default: []].append(MarginLine(bounds: bounds, text: text, isTop: isTop, distance: distance,
                                                              inset: inset, number: number))
            }
        }
        for index in pages {
            for offset in [1, 2] {
                for line in candidates[index, default: []] {
                    for next in candidates[index + offset, default: []] where line.repeats(next, pagesApart: offset) {
                        result[index, default: []].append(line.bounds)
                        result[index + offset, default: []].append(next.bounds)
                    }
                }
            }
        }
        return result
    }

    private static let pageNumberPattern = try! NSRegularExpression(
        pattern: #"^(?:page\s+|第\s*)?[-–—(]?\s*([0-9]{1,9})\s*(?:[页頁)–—-]|(?:of|/)\s*[0-9]+)?\s*$"#,
        options: .caseInsensitive)

    private static func pageNumber(in text: String) -> Int? {
        let source = text as NSString
        guard let match = pageNumberPattern.firstMatch(in: text, range: NSRange(location: 0, length: source.length)) else { return nil }
        return Int(source.substring(with: match.range(at: 1)))
    }

    static func readingOrder(_ lines: [Line]) -> [Line] {
        // Searching for a continuation starts with a whole page. At this point
        // all source rows are available, including rows outside the selection.
        columns(in: lines).flatMap { $0 }
    }

    static func searchColumns(in lines: [Line], keepsWrappedSpanningRows: Bool = false,
                              source: NSString? = nil) -> [[[Line]]] {
        columns(in: lines, keepsWrappedSpanningRows: keepsWrappedSpanningRows, source: source).map(paragraphLines)
    }

    static func recognitionParagraphs(_ lines: [ReaderPDFRecognizedLine], rotation: Int) -> [[ReaderPDFRecognizedLine]] {
        let rendered = recognitionLines(lines, page: 0, rotation: rotation)
        return columns(in: rendered).flatMap(paragraphLines).map { $0.compactMap(\.recognition) }
    }

    static func recognitionLines(_ lines: [ReaderPDFRecognizedLine], page: Int, rotation: Int) -> [Line] {
        lines.compactMap { line -> Line? in
            guard let bounds = displayed(line.bounds, rotation: rotation) else { return nil }
            return Line(text: line.text, page: page, bounds: bounds, recognition: line)
        }.sorted {
            ($0.bounds?.midY ?? 0, $0.bounds?.midX ?? 0) < ($1.bounds?.midY ?? 0, $1.bounds?.midX ?? 0)
        }
    }

    static func readingParagraphs(_ lines: [Line]) -> [[Line]] {
        var result: [[Line]] = []
        var previous: [Line]?
        for column in columns(in: lines) {
            let paragraphs = paragraphLines(column)
            if let previous, let before = previous.last, let after = column.first, let first = paragraphs.first,
               canContinueAtBoundary(before, after), let a = before.bounds, let b = after.bounds,
               let outgoing = ColumnMetrics(lines: previous, matching: a.height),
               let incoming = ColumnMetrics(lines: column, matching: b.height),
               continuesAtBoundary(before, after, outgoing, incoming), !result.isEmpty {
                result[result.count - 1].append(contentsOf: first)
                result.append(contentsOf: paragraphs.dropFirst())
            } else {
                result.append(contentsOf: paragraphs)
            }
            previous = column
        }
        return result
    }

    static func text(from lines: [Line], pageLines: ((Int) -> [Line])? = nil) -> String {
        segmentedText(passages(from: lines, pageLines: pageLines).map(\.text),
                      hasOCR: lines.contains { $0.recognition != nil })
    }

    static func passages(from lines: [Line], pageLines: ((Int) -> [Line])? = nil) -> [Passage] {
        let pages = Dictionary(grouping: lines, by: \.page)
        var pageColumns: [Int: [[Line]]] = [:]
        func referenceColumns(on page: Int) -> [[Line]] {
            if let cached = pageColumns[page] { return cached }
            let measured = pageLines.map { columns(in: $0(page)) } ?? []
            pageColumns[page] = measured
            return measured
        }
        func columnIndex(for line: Line, in columns: [[Line]]) -> Int? {
            guard let row = line.bounds else { return nil }
            return columns.firstIndex { column in
                column.contains { candidate in
                    guard let bounds = candidate.bounds else { return false }
                    return abs(bounds.midY - row.midY) < row.height * 0.4 && (bounds.minX...bounds.maxX).contains(row.midX)
                }
            }
        }
        func metrics(for line: Line, selected: [Line]) -> ColumnMetrics? {
            guard let row = line.bounds else { return nil }
            let reference = referenceColumns(on: line.page)
            let column = columnIndex(for: line, in: reference).map { reference[$0] } ?? selected
            return ColumnMetrics(lines: column, matching: row.height)
        }
        let blocks = pages.keys.sorted().flatMap { page -> [[Line]] in
            let selected = pages[page, default: []]
            let local = columns(in: selected)
            let bounds = selected.compactMap(\.bounds)
            // A selection from the bottom of one column to the top of the next
            // may omit facing lines. Recover the column order from the source page.
            guard local.count == 1, bounds.count == selected.count, bounds.count >= 2,
                  separatingGutter(in: bounds, requiringFacingLines: false) != nil else { return local }
            let reference = referenceColumns(on: page)
            guard reference.count > 1 else { return local }
            var grouped: [Int: [Line]] = [:]
            for line in selected {
                guard let index = columnIndex(for: line, in: reference) else { return local }
                grouped[index, default: []].append(line)
            }
            return grouped.keys.sorted().map { grouped[$0, default: []] }
        }
        var result: [Passage] = []
        var previous: [Line]?
        for block in blocks {
            let parts = paragraphs(in: block)
            guard let first = parts.first else { continue }
            if let previous, let before = previous.last, let after = block.first,
               canContinueAtBoundary(before, after), let outgoing = metrics(for: before, selected: previous),
               let incoming = metrics(for: after, selected: block), continuesAtBoundary(before, after, outgoing, incoming) {
                ReaderTranslationText.append(first.text, to: &result[result.count - 1].text)
                result[result.count - 1].bounds.append(contentsOf: first.bounds)
                result.append(contentsOf: parts.dropFirst())
            } else {
                result.append(contentsOf: parts)
            }
            previous = block
        }
        return result
    }

    private struct ColumnMetrics {
        let left: CGFloat
        let width: CGFloat
        let firstBaseline: CGFloat
        let lastBaseline: CGFloat

        init?(lines: [Line], matching height: CGFloat) {
            let rows = lines.compactMap(\.bounds).filter { (height * 0.72...height * 1.40).contains($0.height) }
            guard rows.count >= 2, let left = rows.map(\.minX).min(), let right = rows.map(\.maxX).max(),
                  let first = rows.map(\.midY).min(), let last = rows.map(\.midY).max() else { return nil }
            self.left = left
            width = right - left
            firstBaseline = first
            lastBaseline = last
        }
    }

    private static func canContinueAtBoundary(_ before: Line, _ after: Line) -> Bool {
        guard let a = before.bounds, let b = after.bounds else { return false }
        if before.page + 1 == after.page { return true }
        let height = max(a.height, b.height)
        return before.page == after.page && b.minX >= a.maxX + height && b.midY < a.midY - height * 0.5
    }

    private static func continuesAtBoundary(_ before: Line, _ after: Line, _ outgoing: ColumnMetrics, _ incoming: ColumnMetrics) -> Bool {
        guard !after.startsParagraph, !startsListItem(after.text),
              let a = before.bounds, let b = after.bounds,
              let last = before.text.last(where: \.isLetter), let first = after.text.first(where: \.isLetter),
              ReaderTranslationText.isCJK(last) == ReaderTranslationText.isCJK(first) else { return false }
        let height = max(a.height, b.height)
        let width = outgoing.width
        let tolerance = max(height * 0.8, width * 0.08)
        return width >= height * 4 && min(a.height, b.height) >= height * 0.72
            && a.maxX >= outgoing.left + width - tolerance && b.minX <= incoming.left + height * 0.6
            && outgoing.lastBaseline - a.midY < height * 0.7 && b.midY - incoming.firstBaseline < height * 0.7
    }

    private static func paragraphs(in lines: [Line]) -> [Passage] {
        paragraphLines(lines).map { lines in
            var text = lines[0].text.trimmingCharacters(in: .whitespacesAndNewlines)
            for line in lines.dropFirst() {
                ReaderTranslationText.append(line.text.trimmingCharacters(in: .whitespacesAndNewlines), to: &text)
            }
            return Passage(text: text, bounds: lines.compactMap { $0.highlightBounds ?? $0.bounds })
        }
    }

    private static func paragraphLines(_ lines: [Line]) -> [[Line]] {
        let advances = zip(lines, lines.dropFirst()).compactMap { before, after -> CGFloat? in
            guard !after.startsParagraph, !startsListItem(after.text),
                  let a = before.bounds, let b = after.bounds else { return nil }
            let height = max(a.height, b.height)
            let advance = b.midY - a.midY
            return abs(a.minX - b.minX) < height * 0.7 && advance > height * 0.4 && advance < height * 2.15
                ? advance : nil
        }.sorted()
        let normalAdvance = advances.count >= 2 ? advances[(advances.count - 1) / 2] : 0
        var result: [[Line]] = []
        var previous: Line?
        for line in lines {
            guard !line.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { previous = nil; continue }
            let startsParagraph = line.startsParagraph || startsListItem(line.text)
            if let previousLine = previous, !startsParagraph, let row = joinedRow(previousLine, line) {
                result[result.count - 1].append(line)
                // Measure the next line's indent from the complete visual row.
                previous = row
                continue
            }
            if let previous, !startsParagraph,
               continues(previous, line, normalAdvance: normalAdvance, first: result[result.count - 1][0]) {
                result[result.count - 1].append(line)
            } else {
                result.append([line])
            }
            previous = line
        }
        return result
    }

    private static func joinedRow(_ before: Line, _ after: Line) -> Line? {
        // PDFKit can expose adjacent runs on a single baseline as separate lines.
        guard let a = before.bounds, let b = after.bounds,
              let end = before.sourceRange?.upperBound, end == after.sourceRange?.lowerBound else { return nil }
        let height = max(a.height, b.height)
        let gap = b.minX - a.maxX
        guard abs(b.midY - a.midY) <= min(a.height, b.height) * 0.35, b.minX > a.minX,
              gap >= -height * 0.2, gap <= height * 0.75 else { return nil }
        return Line(text: after.text, page: after.page, bounds: a.union(b), sourceRange: after.sourceRange)
    }

    private static func continues(_ before: Line, _ after: Line, normalAdvance: CGFloat, first: Line? = nil) -> Bool {
        guard let a = before.bounds, let b = after.bounds else { return true }
        let height = max(a.height, b.height)
        let advance = b.midY - a.midY
        if let first, startsListItem(first.text), let leading = first.bounds {
            let endsSentence = before.text.last.map { ".!?。！？；;".contains($0) } ?? false
            if endsSentence, b.minX <= leading.minX + height * 0.8 { return false }
            if b.minX > leading.minX + height * 0.8, b.minX <= max(a.minX, leading.minX) + height * 1.8,
               advance > height * 0.35, advance <= max(height * 1.55, normalAdvance * 1.25),
               min(a.height, b.height) >= height * 0.68 { return true }
        }
        let aligned = b.minX <= a.minX + height * 0.8
        let overlaps = min(a.maxX, b.maxX) > max(a.minX, b.minX)
        // A short final line can end at or just before the first-line indent.
        let indent = a.minX - b.minX
        let shortTail = indent > 0 && indent <= height * 2 && a.width >= height * 5
            && b.maxX >= a.minX - height * 0.5
            && before.text.last.map { !".!?。！？；;".contains($0) } == true
        return aligned && (overlaps || shortTail) && advance > height * 0.35 && advance <= max(height * 1.75, normalAdvance * 1.4)
            && min(a.height, b.height) >= height * 0.68
    }

    static func startsListItem(_ text: String) -> Bool {
        let content = text.drop(while: \.isWhitespace)
        guard let first = content.first else { return false }
        if "•‣◦▪▫●○∙".contains(first) { return true }
        guard first.isNumber else { return false }
        let suffix = content.drop(while: \.isNumber)
        guard let marker = suffix.first else { return false }
        let rest = suffix.dropFirst()
        if "、）".contains(marker) { return !rest.isEmpty }
        return ".)．".contains(marker) && rest.first?.isWhitespace == true
    }

    private static func columns(in lines: [Line], keepsWrappedSpanningRows: Bool = false,
                                source: NSString? = nil) -> [[Line]] {
        let placed = lines.compactMap { line in line.bounds.map { (line, $0) } }
        guard placed.count == lines.count, placed.count >= 2 else { return [lines] }
        if let gutter = separatingGutter(in: placed.map { $0.1 }) {
            return [placed.filter { $0.1.midX < gutter }.map { $0.0 },
                    placed.filter { $0.1.midX > gutter }.map { $0.0 }]
        }

        // A full-width heading can interrupt a pair of columns. Infer their gutter
        // from side-by-side rows, then read each band of columns before its next heading.
        var rows: [[(Line, CGRect)]] = []
        for item in placed.sorted(by: { $0.1.midY < $1.1.midY }) {
            if let baseline = rows.last?.first?.1,
               abs(baseline.midY - item.1.midY) < min(baseline.height, item.1.height) * 0.5 {
                rows[rows.count - 1].append(item)
            } else {
                rows.append([item])
            }
        }
        let paired = rows.filter { $0.count >= 2 }
        guard !paired.isEmpty, let gutter = separatingGutter(in: paired.flatMap { $0.map { $0.1 } })
        else { return [lines] }

        var result: [[Line]] = []
        var left: [Line] = [], right: [Line] = [], spanning: [Line] = []
        func spansGutter(_ bounds: CGRect) -> Bool {
            bounds.minX < gutter && bounds.maxX > gutter
        }
        func follows(_ end: Int, _ next: Line) -> Bool {
            guard let start = next.sourceRange?.lowerBound else { return false }
            if start == end { return true }
            // PDFCore excludes the inter-line LF from both UTF-16 ranges.
            guard let source, end >= 0, end < source.length, start == end + 1 else { return false }
            return source.character(at: end) == 0x0A
        }
        for row in rows {
            // Adjacent columns elsewhere on the page can make a short final line
            // of full-width prose look like the first line of a column.
            let wrapsSpanningRow = if keepsWrappedSpanningRows, row.count == 1,
               let before = spanning.last, let bounds = before.bounds, spansGutter(bounds),
               let end = before.sourceRange?.upperBound, let after = row.first?.0,
               !after.startsParagraph, follows(end, after) {
                continues(before, after, normalAdvance: 0)
            } else { false }
            if wrapsSpanningRow || row.contains(where: { spansGutter($0.1) }) {
                if !left.isEmpty { result.append(left); left.removeAll() }
                if !right.isEmpty { result.append(right); right.removeAll() }
                spanning.append(contentsOf: row.map { $0.0 })
            } else {
                if !spanning.isEmpty { result.append(spanning); spanning.removeAll() }
                for (line, bounds) in row {
                    if bounds.midX < gutter { left.append(line) } else { right.append(line) }
                }
            }
        }
        return result + [left, right, spanning].filter { !$0.isEmpty }
    }

    private static func separatingGutter(in bounds: [CGRect], requiringFacingLines: Bool = true) -> CGFloat? {
        let rectangles = bounds.sorted { $0.minX < $1.minX }
        let heights = rectangles.map(\.height).sorted()
        let minimumGutter = heights[heights.count / 2]
        var left = rectangles[0]
        for index in 1..<rectangles.count {
            let next = rectangles[index]
            let gap = next.minX - left.maxX
            if gap >= minimumGutter {
                if !requiringFacingLines { return left.maxX + gap / 2 }
                // A short selection or translation may have only one line on one side.
                // Require a real facing line so unrelated indented paragraphs stay in order.
                let separatesColumns: Bool
                if index == 1 || index == rectangles.count - 1 {
                    let single = index == 1 ? rectangles[0] : next
                    let opposite = index == 1 ? rectangles[index...] : rectangles[..<index]
                    separatesColumns = opposite.contains {
                        abs(single.midY - $0.midY) < min(single.height, $0.height) * 0.5
                    }
                } else {
                    let right = rectangles[index...].reduce(CGRect.null) { $0.union($1) }
                    separatesColumns = min(left.maxY, right.maxY) - max(left.minY, right.minY) >= minimumGutter
                }
                if separatesColumns { return left.maxX + gap / 2 }
            }
            left = left.union(next)
        }
        return nil
    }

    private static func usable(_ rect: CGRect) -> Bool {
        !rect.isNull && !rect.isEmpty && [rect.minX, rect.minY, rect.maxX, rect.maxY].allSatisfy(\.isFinite)
    }

    static func displayed(_ rect: CGRect, rotation: Int) -> CGRect? {
        guard usable(rect) else { return nil }
        switch ((rotation % 360) + 360) % 360 {
        case 90: return CGRect(x: rect.minY, y: rect.minX, width: rect.height, height: rect.width)
        case 180: return CGRect(x: -rect.maxX, y: rect.minY, width: rect.width, height: rect.height)
        case 270: return CGRect(x: -rect.maxY, y: -rect.maxX, width: rect.height, height: rect.width)
        default: return CGRect(x: rect.minX, y: -rect.maxY, width: rect.width, height: rect.height)
        }
    }
}
