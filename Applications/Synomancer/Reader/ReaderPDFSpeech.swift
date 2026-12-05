import Foundation
import PDFKit

@MainActor
final class ReaderPDFSpeech {
    struct VisiblePage {
        let index: Int
        let region: CGRect
    }

    enum Origin {
        case selection
        case fromSelection
        case point(page: Int, point: CGPoint)
        case viewport([VisiblePage])
        case recognized(page: Int, line: UUID, offset: Int)
    }

    private enum Start {
        case offset(Int)
        case point(CGPoint)
        case visible(CGRect)
        case recognized(line: UUID, offset: Int)
    }

    typealias Position = SpeechReadingStream.Position
    typealias Segment = SpeechReadingStream.Segment
    private typealias Line = ReaderPDFTranslation.Line

    private let document: PDFDocument
    private let recognition: [Int: [ReaderPDFRecognizedLine]]
    private let firstPage: Int
    private let start: Start?
    private let selection: PDFSelection?
    private var cachedPage: (index: Int, paragraphs: [String])?

    init?(document: PDFDocument, recognition: [Int: [ReaderPDFRecognizedLine]], selection: PDFSelection?, origin: Origin) {
        guard !document.isLocked, document.allowsCopying, document.pageCount > 0 else { return nil }
        self.document = document
        self.recognition = recognition
        switch origin {
        case .selection:
            guard let selection, let page = selection.pages.map(document.index(for:)).min() else { return nil }
            self.selection = selection.copy() as? PDFSelection
            guard self.selection != nil else { return nil }
            self.firstPage = page
            self.start = nil
        case .fromSelection:
            guard let selection, let point = Self.firstSelectedPoint(selection, in: document) else { return nil }
            self.selection = nil
            self.firstPage = point.page
            self.start = .offset(point.offset)
        case .point(let page, let point):
            self.selection = nil
            self.firstPage = page
            self.start = .point(point)
        case .viewport(let pages):
            self.selection = nil
            guard let first = Self.firstVisiblePassage(in: document, pages: pages, recognition: recognition) else { return nil }
            self.firstPage = first.index
            self.start = .visible(first.region)
            self.cachedPage = (first.index, first.paragraphs)
        case .recognized(let page, let line, let offset):
            self.selection = nil
            self.firstPage = page
            self.start = .recognized(line: line, offset: offset)
        }
        guard (0..<document.pageCount).contains(firstPage) else { return nil }
    }

    func stream() -> SpeechReadingStream {
        SpeechReadingStream(start: .init(section: firstPage, offset: 0)) { try self.segment(after: $0) }
    }

    func segment(after position: Position) throws -> Segment? {
        let last = selection == nil ? document.pageCount - 1 : firstPage
        guard (firstPage...last).contains(position.section) else { return nil }
        for index in position.section...last {
            try Task.checkCancellation()
            let paragraphs: [String]
            if let cachedPage, cachedPage.index == index { paragraphs = cachedPage.paragraphs }
            else {
                let text: String
                if let selection { text = ReaderPDFTranslation.text(for: selection) }
                else if let page = document.page(at: index) {
                    text = Self.text(on: page, index: index, recognition: recognition[index] ?? [], start: index == firstPage ? start : nil)
                }
                else { throw ReaderFailure.storage(String(localized: "The PDF page could not be opened.")) }
                paragraphs = text.split(whereSeparator: \.isNewline).map(String.init)
                cachedPage = (index, paragraphs)
            }
            if paragraphs.isEmpty, index == firstPage {
                switch start {
                case .point?, .recognized?: return nil
                default: break
                }
            }
            let next = index == position.section ? position.offset : 0
            guard paragraphs.indices.contains(next) else { continue }
            return Segment(text: paragraphs[next], language: nil, start: .init(section: index, offset: next),
                           end: .init(section: index, offset: next + 1))
        }
        return nil
    }

    private static func firstSelectedPoint(_ selection: PDFSelection, in document: PDFDocument) -> (page: Int, offset: Int)? {
        if let tagged = ReaderPDFTaggedSelection.content(for: selection, joining: ReaderTranslationText.append) {
            return tagged.first
        }
        for page in selection.pages.sorted(by: { document.index(for: $0) < document.index(for: $1) }) {
            let index = document.index(for: page)
            let ranges = (0..<selection.numberOfTextRanges(on: page)).map { selection.range(at: $0, on: page) }
            let lines = ReaderPDFTranslation.readingOrder(ReaderPDFTranslation.readingLines(on: page, pageIndex: index))
            for line in lines {
                guard let range = line.sourceRange else { continue }
                let clipped = ranges.map { NSIntersectionRange($0, NSRange(range)) }
                if let first = clipped.filter({ $0.length > 0 }).map(\.location).min() { return (index, first) }
            }
        }
        return nil
    }

    private static func firstVisiblePassage(in document: PDFDocument, pages: [VisiblePage], recognition: [Int: [ReaderPDFRecognizedLine]])
        -> (index: Int, region: CGRect, paragraphs: [String])? {
        for entry in pages.sorted(by: { $0.index < $1.index }) {
            guard (0..<document.pageCount).contains(entry.index), let page = document.page(at: entry.index) else { continue }
            let region = entry.region.intersection(page.bounds(for: .cropBox))
            guard !region.isEmpty else { continue }
            let passage = text(on: page, index: entry.index, recognition: recognition[entry.index] ?? [], start: .visible(region))
            let paragraphs = passage.split(whereSeparator: \.isNewline).map(String.init)
            if !paragraphs.isEmpty { return (entry.index, region, paragraphs) }
        }
        return nil
    }

    private static func text(on page: PDFPage, index: Int, recognition: [ReaderPDFRecognizedLine], start: Start?) -> String {
        let full = page.selection(for: page.bounds(for: .cropBox))
        let native = ReaderPDFTranslation.readingLines(on: page, pageIndex: index, selection: full)
        let ocr: [Line] = ReaderPDFRecognition.merge([], adding: recognition).compactMap { line in
            guard !ReaderPDFRecognition.hasNativeText(line.text, in: line.bounds, on: page),
                  let bounds = ReaderPDFTranslation.displayed(line.bounds, rotation: page.rotation) else { return nil }
            return Line(text: line.text, page: index, bounds: bounds, recognition: line)
        }
        let all = (native + ocr).sorted {
            ($0.bounds?.midY ?? 0, $0.bounds?.midX ?? 0) < ($1.bounds?.midY ?? 0, $1.bounds?.midX ?? 0)
        }
        let ordered = ReaderPDFTranslation.readingOrder(all)
        let source = (page.string ?? "") as NSString
        var first: Int?
        var offset: Int?
        var recognizedOffset: Int?
        if let start {
            switch start {
            case .offset(let location):
                first = ordered.firstIndex { $0.sourceRange?.contains(location) == true }
                offset = location
            case .point(let position):
                let point = displayPoint(position, on: page)
                first = ordered.firstIndex { $0.bounds?.contains(point) == true }
                if let first, let range = ordered[first].sourceRange {
                    offset = character(at: position, on: page, source: source, in: range)
                }
                // A context command on an image or blank margin has no text start.
                if first == nil { return "" }
            case .visible(let rect):
                guard let bounds = ReaderPDFTranslation.displayed(rect, rotation: page.rotation) else { return "" }
                if ocr.isEmpty, let full, let tagged = ReaderPDFTaggedSelection.visibleText(for: full, firstOffset: { range in
                    firstVisibleCharacter(in: rect, on: page, source: source, range: range)
                }, joining: ReaderTranslationText.append) { return tagged }
                for (lineIndex, line) in ordered.enumerated() where line.bounds?.intersects(bounds) == true {
                    if let recognized = line.recognition {
                        guard let start = firstVisibleOCRCharacter(in: rect, bounds: bounds, line: recognized,
                                                                   displayedLine: line.bounds) else { continue }
                        recognizedOffset = start
                    } else if let range = line.sourceRange {
                        guard let start = firstVisibleCharacter(in: rect, on: page, source: source, range: range) else { continue }
                        offset = start
                    } else {
                        guard let row = line.bounds, bounds.contains(row) else { continue }
                    }
                    first = lineIndex
                    break
                }
                if first == nil { return "" }
            case .recognized(let line, let start):
                guard let match = ordered.firstIndex(where: { $0.recognition?.id == line }),
                      (0..<ordered[match].text.utf16.count).contains(start) else { return "" }
                first = match
                recognizedOffset = start
            }
        }
        if ocr.isEmpty, let full, !isViewport(start) {
            if let tagOffset = offset ?? first.flatMap({ ordered[$0].sourceRange?.lowerBound }),
               let tagged = ReaderPDFTaggedSelection.content(for: full, startingAt: (index, tagOffset),
                                                              joining: ReaderTranslationText.append) {
                return tagged.text
            }
            if first == nil { return ReaderPDFTranslation.text(for: full) }
        }
        var suffix = Array(ordered[(first ?? ordered.startIndex)...])
        if let offset, let row = suffix.first, let range = row.sourceRange, range.contains(offset) {
            suffix[0] = Line(text: source.substring(with: NSRange(offset..<range.upperBound)), page: index,
                             bounds: row.bounds, sourceRange: offset..<range.upperBound)
        } else if let recognizedOffset, let row = suffix.first {
            suffix[0] = Line(text: (row.text as NSString).substring(from: recognizedOffset), page: row.page, bounds: row.bounds)
        }
        return ReaderPDFTranslation.text(from: suffix, pageLines: { _ in all })
    }

    private static func isViewport(_ start: Start?) -> Bool {
        if case .visible? = start { return true }
        return false
    }

    private static func firstVisibleOCRCharacter(in region: CGRect, bounds: CGRect, line: ReaderPDFRecognizedLine,
                                                 displayedLine: CGRect?) -> Int? {
        guard let glyphs = line.glyphs, !glyphs.isEmpty else {
            // Legacy caches describe a whole line. Only use it when none of its inline text is clipped.
            guard let displayedLine, displayedLine.minX >= bounds.minX, displayedLine.maxX <= bounds.maxX else { return nil }
            return 0
        }
        let source = line.text as NSString
        return glyphs.compactMap { glyph -> Int? in
            guard !glyph.range.isEmpty, glyph.range.lowerBound >= 0, glyph.range.upperBound <= source.length,
                  glyph.bounds.intersects(region), !source.substring(with: NSRange(glyph.range)).allSatisfy(\.isWhitespace) else { return nil }
            return source.rangeOfComposedCharacterSequence(at: glyph.range.lowerBound).location
        }.min()
    }

    private static func displayPoint(_ point: CGPoint, on page: PDFPage) -> CGPoint {
        let marker = CGRect(x: point.x - 0.05, y: point.y - 0.05, width: 0.1, height: 0.1)
        let rect = ReaderPDFTranslation.displayed(marker, rotation: page.rotation) ?? marker
        return CGPoint(x: rect.midX, y: rect.midY)
    }

    private static func character(at point: CGPoint, on page: PDFPage, source: NSString, in range: Range<Int>) -> Int? {
        firstCharacter(on: page, source: source, in: range, skipWhitespace: false) { $0.contains(point) }
    }

    private static func firstVisibleCharacter(in region: CGRect, on page: PDFPage, source: NSString, range: Range<Int>) -> Int? {
        firstCharacter(on: page, source: source, in: range, skipWhitespace: true) { $0.intersects(region) }
    }

    private static func firstCharacter(on page: PDFPage, source: NSString, in range: Range<Int>, skipWhitespace: Bool,
                                       meets: (CGRect) -> Bool) -> Int? {
        guard range.lowerBound >= 0, range.upperBound <= source.length else { return nil }
        var index = range.lowerBound
        while index < range.upperBound {
            let cluster = source.rangeOfComposedCharacterSequence(at: index)
            index = NSMaxRange(cluster)
            if skipWhitespace, source.substring(with: cluster).allSatisfy(\.isWhitespace) { continue }
            if let selection = page.selection(for: cluster), meets(selection.bounds(for: page)) { return cluster.location }
        }
        return nil
    }
}
