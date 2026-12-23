import PDFKit
import SwiftText

struct PageLine {
    let range: Range<Int>
    let box: CGRect

    // Normalize to display coordinates, with y increasing down the page.
    init(range: Range<Int>, bounds: CGRect, rotation: Int = 0) {
        self.range = range
        switch (rotation % 360 + 360) % 360 {
        case 90: box = CGRect(x: bounds.minY, y: bounds.minX, width: bounds.height, height: bounds.width)
        case 180: box = CGRect(x: -bounds.maxX, y: bounds.minY, width: bounds.width, height: bounds.height)
        case 270: box = CGRect(x: -bounds.maxY, y: -bounds.maxX, width: bounds.height, height: bounds.width)
        default: box = CGRect(x: bounds.minX, y: -bounds.maxY, width: bounds.width, height: bounds.height)
        }
    }

    static func extract(_ page: PDFPage, recognized: [PDFRecognizedLine], formatting: Bool) throws -> TextUnit {
        let raw = page.string ?? ""
        let styles = formatting ? pageStyles(page, raw: raw) : []
        func fallback() throws -> TextUnit {
            // Without native geometry, do not guess how to combine overlapping OCR.
            if !recognized.isEmpty { throw TextExtractionError.invalidRange }
            return try TextUnit(raw, origin: .pdfPage, policy: "pdfkit/raw/1", styles: styles)
        }
        if raw.allSatisfy(\.isWhitespace) {
            return try merged(page, raw: raw, lines: [], styles: styles, recognized: recognized)
        }
        guard let selection = page.selection(for: page.bounds(for: .cropBox)) else { return try fallback() }
        var lines: [Self] = []
        let length = raw.utf16.count
        for row in selection.selectionsByLine() {
            try Task.checkCancellation()
            for i in 0..<row.numberOfTextRanges(on: page) {
                let range = row.range(at: i, on: page)
                guard range.location >= 0, range.location <= length,
                      range.length >= 0, range.length <= length - range.location,
                      var span = Range(range, in: raw),
                      span.lowerBound.samePosition(in: raw) != nil,
                      span.upperBound.samePosition(in: raw) != nil else { return try fallback() }
                while let first = raw[span].first, first.isNewline {
                    span = raw.index(after: span.lowerBound)..<span.upperBound
                }
                while let last = raw[span].last, last.isNewline {
                    span = span.lowerBound..<raw.index(before: span.upperBound)
                }
                if raw[span].allSatisfy(\.isWhitespace) { continue }
                let ns = NSRange(span, in: raw)
                let rect = page.selection(for: ns)?.bounds(for: page) ?? row.bounds(for: page)
                guard !rect.isEmpty, [rect.minX, rect.minY, rect.maxX, rect.maxY].allSatisfy(\.isFinite)
                else { return try fallback() }
                lines.append(Self(range: ns.location..<NSMaxRange(ns), bounds: rect, rotation: page.rotation))
            }
        }
        guard !lines.isEmpty else { return try fallback() }
        // Never silently discard text or duplicate overlapping PDFKit selections.
        var end = 0
        let source = raw as NSString
        for line in lines.sorted(by: { $0.range.lowerBound < $1.range.lowerBound }) {
            guard line.range.lowerBound >= end,
                  source.substring(with: NSRange(end..<line.range.lowerBound)).allSatisfy(\.isWhitespace)
            else { return try fallback() }
            end = line.range.upperBound
        }
        guard source.substring(from: end).allSatisfy(\.isWhitespace) else { return try fallback() }
        return try merged(page, raw: raw, lines: lines, styles: styles, recognized: recognized)
    }

    private static func merged(_ page: PDFPage, raw: String, lines: [Self], styles: [TextStyleRun],
                               recognized: [PDFRecognizedLine]) throws -> TextUnit {
        var combined = raw
        var placed = lines
        var length = raw.utf16.count
        for item in recognized {
            try Task.checkCancellation()
            let bounds = item.bounds
            guard !bounds.isEmpty, [bounds.minX, bounds.minY, bounds.maxX, bounds.maxY].allSatisfy(\.isFinite),
                  page.bounds(for: .cropBox).contains(bounds) else { throw TextExtractionError.invalidRange }
            let text = item.text.trimmingCharacters(in: .whitespacesAndNewlines)
            if text.isEmpty { continue }
            let start = length + 1
            let line = Self(range: start..<(start + text.utf16.count), bounds: bounds, rotation: page.rotation)
            if placed.contains(where: { other in
                let overlap = other.box.intersection(line.box)
                return !overlap.isNull && overlap.width * overlap.height >=
                    0.6 * min(line.box.width * line.box.height, other.box.width * other.box.height)
            }) { continue }
            combined += "\n" + text
            placed.append(line)
            length = line.range.upperBound
        }
        let origin: TextOrigin = placed.count == lines.count ? .pdfPage : (lines.isEmpty ? .ocr : .mixedPDF)
        return try TextUnit(combined, origin: origin, lines: ordered(placed), policy: "pdfkit/lines/2", styles: styles)
    }

    static func ordered(_ lines: [Self]) -> [(Range<Int>, String)] {
        let sorted = lines.sorted { ($0.box.midY, $0.box.minX) < ($1.box.midY, $1.box.minX) }
        func sameRow(_ a: CGRect, _ b: CGRect) -> Bool {
            abs(a.midY - b.midY) < min(a.height, b.height) * 0.45
        }
        var rows: [[Self]] = []
        for line in sorted {
            if let ref = rows.last?.first?.box, sameRow(line.box, ref) {
                rows[rows.count - 1].append(line)
            } else {
                rows.append([line])
            }
        }
        // Identify a common gutter only from facing lines. A spanning heading ends the band.
        let facing = rows.filter { $0.count > 1 }.flatMap { $0 }.sorted { $0.box.minX < $1.box.minX }
        var gutter: CGFloat?
        var gap: CGFloat = 0
        if let first = facing.first {
            var edge = first.box.maxX
            for line in facing.dropFirst() {
                let distance = line.box.minX - edge
                if distance >= line.box.height && distance > gap {
                    gutter = edge + distance / 2
                    gap = distance
                }
                edge = max(edge, line.box.maxX)
            }
        }
        var result: [(Range<Int>, String)] = []
        var previous: CGRect?
        func emit(_ line: Self) {
            var separator = "\n"
            if let before = previous {
                let height = max(before.height, line.box.height)
                let advance = (line.box.midY - before.midY) / height
                if sameRow(line.box, before) {
                    separator = line.box.minX - before.maxX > height * 0.15 ? " " : ""
                } else if advance >= 1.7 {
                    separator = String(repeating: "\n", count: Int(min(8, advance.rounded())))
                }
            }
            result.append((line.range, separator))
            previous = line.box
        }
        var right: [Self] = []
        func flush() {
            if !right.isEmpty {
                previous = nil
                right.forEach(emit)
                right.removeAll(keepingCapacity: true)
            }
        }
        for row in rows {
            let ordered = row.sorted { $0.box.minX < $1.box.minX }
            if let gutter, !row.contains(where: { $0.box.minX < gutter && $0.box.maxX > gutter }) {
                for line in ordered {
                    if line.box.midX < gutter { emit(line) } else { right.append(line) }
                }
            } else {
                flush()
                ordered.forEach(emit)
            }
        }
        flush()
        return result
    }
}
