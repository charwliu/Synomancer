import Foundation
@_spi(PDFRendering) import PDFCore
import SwiftText
import SwiftTextPDF

@MainActor
final class ReaderPDFSpeech {
    struct VisiblePage {
        let index: Int
        let region: CGRect
    }

    enum Origin {
        case selection
        case fromSelection
        case afterSelection(page: Int, offset: Int)
        case afterOCRSelection(ReaderPDFOCRSelection.Endpoint)
        case page(Int)
        case character(page: Int, offset: Int)
        case point(page: Int, point: CGPoint)
        case viewport([VisiblePage])
        case recognized(page: Int, line: UUID, offset: Int)
    }

    private enum Start {
        case offset(Int)
        case afterOffset(Int)
        case point(CGPoint)
        case visible(CGRect)
        case recognized(line: UUID, offset: Int, afterSelection: Bool)
    }

    typealias Position = SpeechReadingStream.Position
    typealias Segment = SpeechReadingStream.Segment
    private typealias Line = ReaderPDFTranslation.Line
    private typealias Passage = ReaderPDFTranslation.Passage

    nonisolated static func highlightBands(for regions: [CGRect]) -> [CGRect] {
        var bands: [CGRect] = []
        for rect in regions where !rect.isEmpty && !rect.isInfinite {
            if let previous = bands.last, joinsHighlightBand(previous, rect) {
                bands[bands.count - 1] = previous.union(rect)
            } else {
                bands.append(rect)
            }
        }
        return bands
    }

    private nonisolated static func joinsHighlightBand(_ a: CGRect, _ b: CGRect) -> Bool {
        let wider = max(a.width, b.width)
        let taller = max(a.height, b.height)
        let vertical = taller > 1.5 * wider
        let acrossA = vertical ? a.width : a.height
        let acrossB = vertical ? b.width : b.height
        let thickness = max(acrossA, acrossB)
        let overlap = vertical ? min(a.maxX, b.maxX) - max(a.minX, b.minX)
                               : min(a.maxY, b.maxY) - max(a.minY, b.minY)
        let centerDifference = vertical ? abs(a.midX - b.midX) : abs(a.midY - b.midY)
        guard overlap >= min(acrossA, acrossB) * 0.6, centerDifference <= thickness * 0.4 else { return false }
        // Bridge inline punctuation and spaces while leaving line and column breaks visible.
        let gap = vertical ? max(a.minY, b.minY) - min(a.maxY, b.maxY)
                           : max(a.minX, b.minX) - min(a.maxX, b.maxX)
        return gap <= thickness * 0.5
    }

    @MainActor
    private final class NarrationLines {
        private let document: PDFDocument
        private let recognition: [Int: [ReaderPDFRecognizedLine]]
        private var measured: [Int: [Line]] = [:]

        init(document: PDFDocument, recognition: [Int: [ReaderPDFRecognizedLine]]) {
            self.document = document
            self.recognition = recognition
        }

        func lines(on index: Int) -> [Line] {
            if let lines = measured[index] { return lines }
            guard let page = document.page(at: index) else { return [] }
            let native = ReaderPDFTranslation.readingLines(on: page, pageIndex: index)
            let ocr = ReaderPDFTranslation.recognitionLines(
                ReaderPDFRecognition.merge([], adding: recognition[index] ?? []), page: index, rotation: page.rotation
            ).filter { line in
                guard let bounds = line.bounds, let recognized = line.recognition else { return false }
                let overlapping = native.filter { $0.bounds?.intersects(bounds) == true }
                return !ReaderPDFRecognition.matchesNative(recognized.text, in: overlapping.map(\.text).joined())
            }
            let lines = native + ocr
            measured[index] = lines
            return lines
        }

        func margins(on index: Int) -> [Int: [CGRect]] {
            let neighbors = max(0, index - 2)...min(document.pageCount - 1, index + 2)
            measured = measured.filter { neighbors.contains($0.key) }
            let margins = ReaderPDFTranslation.repeatedMargins(on: Array(neighbors), page: { index in
                guard let page = document.page(at: index) else { return nil }
                return ReaderPDFTranslation.displayed(page.bounds(for: .cropBox), rotation: page.rotation)
            }, lines: { lines(on: $0) }, pageLabel: { self.document.page(at: $0)?.label ?? String($0 + 1) })
            return margins[index].map { [index: $0] } ?? [:]
        }
    }

    private struct PageText {
        let index: Int
        let paragraphs: [Passage]
        let speech: PDFTextSegmenter

        init(index: Int, paragraphs: [Passage], hasOCR: Bool) throws {
            self.index = index
            self.paragraphs = paragraphs
            speech = try PDFTextSegmenter(passages: paragraphs.map(\.text), hasOCR: hasOCR)
        }
    }

    private let document: PDFDocument
    private let recognition: [Int: [ReaderPDFRecognizedLine]]
    private let narration: NarrationLines
    private let bySentence: Bool
    private let firstPage: Int
    private let lastPage: Int
    private let start: Start?
    private let selection: PDFSelection?
    private var cachedPage: PageText?

    init?(document: PDFDocument, recognition: [Int: [ReaderPDFRecognizedLine]], selection: PDFSelection?, origin: Origin,
          bySentence: Bool = false) {
        guard !document.isLocked, document.allowsCopying, document.pageCount > 0 else { return nil }
        self.document = document
        self.bySentence = bySentence
        self.recognition = recognition
        let narration = NarrationLines(document: document, recognition: recognition)
        self.narration = narration
        switch origin {
        case .selection:
            guard let selection, selection.pages.allSatisfy({ $0.document === document }),
                  let page = selection.pages.map(document.index(for:)).min() else { return nil }
            self.selection = selection.copy() as? PDFSelection
            guard self.selection != nil else { return nil }
            self.firstPage = page
            self.start = nil
        case .fromSelection:
            guard let selection, selection.pages.allSatisfy({ $0.document === document }),
                  let point = Self.firstSelectedPoint(selection, in: document) else { return nil }
            self.selection = nil
            self.firstPage = point.page
            self.start = .offset(point.offset)
        case .afterSelection(let page, let offset):
            self.selection = nil
            self.firstPage = page
            self.start = .afterOffset(offset)
        case .afterOCRSelection(let endpoint):
            self.selection = nil
            self.firstPage = endpoint.page
            self.start = .recognized(line: endpoint.line, offset: endpoint.offset, afterSelection: true)
        case .page(let index):
            self.selection = nil
            self.firstPage = index
            self.start = nil
        case .character(let page, let offset):
            self.selection = nil
            self.firstPage = page
            self.start = .offset(offset)
        case .point(let page, let point):
            self.selection = nil
            self.firstPage = page
            self.start = .point(point)
        case .viewport(let pages):
            self.selection = nil
            guard let first = Self.firstVisiblePassage(in: document, pages: pages, recognition: recognition,
                                                      narration: narration) else { return nil }
            self.firstPage = first.index
            self.start = .visible(first.region)
            let passages = bySentence ? Self.sentences(first.paragraphs, page: document.page(at: first.index),
                                                        ocr: recognition[first.index] ?? []) : first.paragraphs
            self.cachedPage = try? PageText(index: first.index, paragraphs: passages,
                                            hasOCR: recognition[first.index]?.isEmpty == false)
        case .recognized(let page, let line, let offset):
            self.selection = nil
            self.firstPage = page
            self.start = .recognized(line: line, offset: offset, afterSelection: false)
        }
        guard (0..<document.pageCount).contains(firstPage) else { return nil }
        self.lastPage = self.selection?.pages.map(document.index(for:)).max() ?? document.pageCount - 1
    }

    /// Live edits and embedded OCR belong to the viewer revision, not the
    /// original file. Keep extraction and segmentation off the main actor.
    static func stream(for document: PDFReadingDocument, page: Int, selection: [PDFTextFragment]?,
                       wholeParagraphs: Bool) throws -> SpeechReadingStream {
        try ReaderPDFNarration(document: document, page: page, selection: selection,
                               wholeParagraphs: wholeParagraphs).stream()
    }

    func stream() -> SpeechReadingStream {
        SpeechReadingStream(start: .init(section: firstPage, offset: 0)) { try self.segment(after: $0) }
    }

    static func stream(for selection: ReaderPDFOCRSelection, in document: PDFDocument,
                       recognition: [Int: [ReaderPDFRecognizedLine]], wholeParagraphs: Bool = false) -> SpeechReadingStream {
        let narration = NarrationLines(document: document, recognition: recognition)
        return SpeechReadingStream(start: .init(section: selection.start.page, offset: 0)) { position in
            for fragment in selection.fragments where fragment.page >= position.section {
                try Task.checkCancellation()
                let first = fragment.page == position.section ? position.offset : 0
                guard let page = document.page(at: fragment.page) else { continue }
                let margins = narration.margins(on: fragment.page)
                let selected = zip(fragment.excerpts, fragment.regions).map { text, bounds in
                    Line(text: text, page: fragment.page,
                         bounds: ReaderPDFTranslation.displayed(bounds, rotation: page.rotation), highlightBounds: bounds)
                }.filter {
                    !ReaderPDFTranslation.isRunningMatter($0, margins: margins)
                }
                guard !selected.isEmpty else { continue }
                let passages: [Passage]
                if !wholeParagraphs, selected.count == fragment.regions.count {
                    passages = [Passage(text: selection.text(on: fragment), bounds: fragment.regions)]
                } else {
                    let body = narration.lines(on: fragment.page).filter { !ReaderPDFTranslation.isRunningMatter($0, margins: margins) }
                    passages = ReaderPDFTranslation.passages(from: selected, pageLines: { _ in body })
                }
                let parts = wholeParagraphs ? passages : sentences(passages, page: page, ocr: recognition[fragment.page] ?? [])
                let speech = try PDFTextSegmenter(passages: parts.map(\.text), hasOCR: true)
                for index in parts.indices.dropFirst(first) {
                    guard let part = try speech.passage(at: index) else { continue }
                    return Segment(text: part.text, language: part.language,
                                   start: .init(section: fragment.page, offset: index),
                                   end: .init(section: fragment.page, offset: index + 1), pageRegions: parts[index].bounds)
                }
            }
            return nil
        }
    }

    func segment(after position: Position) throws -> Segment? {
        guard (firstPage...lastPage).contains(position.section) else { return nil }
        for index in position.section...lastPage {
            try Task.checkCancellation()
            let pageText: PageText
            if let cachedPage, cachedPage.index == index { pageText = cachedPage }
            else {
                guard let page = document.page(at: index) else {
                    throw ReaderFailure.storage(String(appLocalized: "The PDF page could not be opened."))
                }
                let passages: [Passage]
                if let selection {
                    passages = selectedPassages(on: page, in: selection)
                } else {
                    passages = Self.passages(on: page, index: index, recognition: recognition[index] ?? [], narration: narration,
                                               start: index == firstPage ? start : nil)
                }
                let ocr = recognition[index] ?? []
                let paragraphs = bySentence ? Self.sentences(passages, page: page, ocr: ocr) : passages
                pageText = try PageText(index: index, paragraphs: paragraphs, hasOCR: !ocr.isEmpty)
                cachedPage = pageText
            }
            if pageText.paragraphs.isEmpty, index == firstPage {
                switch start {
                case .point?, .recognized(_, _, false)?: return nil
                default: break
                }
            }
            let next = index == position.section ? position.offset : 0
            for passage in pageText.paragraphs.indices.dropFirst(max(0, next)) {
                guard let part = try pageText.speech.passage(at: passage) else { continue }
                return Segment(text: part.text, language: part.language, start: .init(section: index, offset: passage),
                               end: .init(section: index, offset: passage + 1), pageRegions: pageText.paragraphs[passage].bounds)
            }
        }
        return nil
    }

    private static func sentences(_ passages: [Passage], page: PDFPage?, ocr: [ReaderPDFRecognizedLine]) -> [Passage] {
        passages.flatMap { passage -> [Passage] in
            let text = passage.text as NSString
            let ranges = TextSegmenter.sentenceRanges(in: text, range: NSRange(0..<text.length))
            guard ranges.count > 1, let page else { return [passage] }

            // Passage text may join lines, remove spaces or use OCR instead of
            // PDFKit. Map in reading order within these lines only, so identical
            // sentences in other columns cannot steal the cursor.
            var boxes = Array(repeating: [CGRect](), count: ranges.count)
            var offset = 0
            var sentence = 0
            for box in passage.bounds {
                let native = page.selection(for: box)
                let recognized = ocr.first { $0.bounds.contains(CGPoint(x: box.midX, y: box.midY)) }
                let line = native?.string ?? recognized?.text ?? ""
                var pieces: [Int: NSRange] = [:]
                for token in line.split(whereSeparator: \.isWhitespace) {
                    let match = text.range(of: String(token), options: .literal, range: NSRange(offset..<text.length))
                    guard match.location != NSNotFound else { continue }
                    let local = NSRange(token.startIndex..<token.endIndex, in: line)
                    while sentence < ranges.count, ranges[sentence].location < NSMaxRange(match) {
                        let overlap = NSIntersectionRange(match, ranges[sentence])
                        if overlap.length > 0 {
                            let piece = NSRange(location: local.location + overlap.location - match.location, length: overlap.length)
                            pieces[sentence] = pieces[sentence].map { NSUnionRange($0, piece) } ?? piece
                        }
                        if NSMaxRange(ranges[sentence]) > NSMaxRange(match) { break }
                        sentence += 1
                    }
                    offset = NSMaxRange(match)
                }
                for (index, piece) in pieces {
                    if let native, native.numberOfTextRanges(on: page) == 1 {
                        let span = native.range(at: 0, on: page)
                        guard NSMaxRange(piece) <= span.length else { continue }
                        let source = NSRange(location: span.location + piece.location, length: piece.length)
                        boxes[index].append(page.selection(for: source)?.bounds(for: page) ?? box)
                    } else {
                        let bounds = recognized?.glyphs?.filter { $0.range.overlaps(piece.location..<piece.upperBound) }
                            .reduce(CGRect.null) { $0.union($1.bounds) }.intersection(box)
                        boxes[index].append(bounds.flatMap { $0.isEmpty ? nil : $0 } ?? box)
                    }
                }
            }
            return ranges.enumerated().compactMap { index, range in
                guard let sentence = spokenText(text.substring(with: range)) else { return nil }
                return Passage(text: sentence, bounds: boxes[index].isEmpty ? passage.bounds : boxes[index])
            }
        }
    }

    private func selectedPassages(on page: PDFPage, in selection: PDFSelection) -> [Passage] {
        let index = document.index(for: page)
        let margins = narration.margins(on: index)
        let excluded = narration.lines(on: index).filter { ReaderPDFTranslation.isRunningMatter($0, margins: margins) }
        if firstPage == lastPage, excluded.isEmpty { return Self.passages(in: selection, on: page) }
        guard let pageSelection = Self.selection(selection, on: page, excluding: excluded) else { return [] }
        return Self.passages(in: pageSelection, on: page)
    }

    private static func selection(_ selection: PDFSelection, on page: PDFPage, excluding lines: [Line]) -> PDFSelection? {
        guard let document = page.document else { return nil }
        var ranges = IndexSet()
        for index in 0..<selection.numberOfTextRanges(on: page) {
            let range = selection.range(at: index, on: page)
            guard range.location != NSNotFound else { continue }
            ranges.insert(integersIn: range.location..<range.upperBound)
        }
        for range in lines.compactMap(\.sourceRange) { ranges.remove(integersIn: range) }
        let fragments = ranges.rangeView.compactMap { page.selection(for: NSRange($0)) }
        guard !fragments.isEmpty else { return nil }
        let result = PDFSelection(document: document)
        result.add(fragments)
        return result
    }

    private static func passages(in selection: PDFSelection, on page: PDFPage) -> [Passage] {
        if let tagged = PDFTaggedSelection.content(for: selection, joining: ReaderTranslationText.append) {
            return pagePassages(tagged.passages, on: page)
        }
        return pagePassages(ReaderPDFTranslation.passages(for: selection), rotation: page.rotation)
    }

    private static func pagePassages(_ passages: [PDFTaggedSelection.Passage], on page: PDFPage) -> [Passage] {
        passages.flatMap { part -> [Passage] in
            guard let text = spokenText(ReaderTranslationText.normalize(part.text)) else { return [] }
            let bounds = part.ranges.flatMap { _, range in
                (page.selection(for: NSRange(range))?.selectionsByLine() ?? []).map { $0.bounds(for: page) }
            }
            return readingPassages(text, bounds: bounds.filter { !$0.isEmpty })
        }
    }

    private static func pagePassages(_ passages: [Passage], rotation: Int) -> [Passage] {
        // The displayed-coordinate reflection is its own inverse.
        passages.flatMap { passage -> [Passage] in
            guard let text = spokenText(passage.text) else { return [] }
            return readingPassages(text, bounds: passage.bounds.compactMap {
                ReaderPDFTranslation.displayed($0, rotation: rotation)
            })
        }
    }

    private static let arithmeticRow = {
        let number = #"(?:[0-9]{1,3}(?:,[0-9]{3})+|[0-9]+)(?:\.[0-9]+)?"#
        let label = #"(?:[0-9]+\h*)?\p{L}+(?:\h+\p{L}+)*\h*[:：]\h*"#
        let expression = #"\#(number)(?:\h*[+−×÷-]\h*\#(number))*\h*=\h*\#(number)"#
        return try! NSRegularExpression(pattern: #"(?:\#(label))?(\#(expression))(?![\p{L}\p{N},.])"#)
    }()

    private static func readingPassages(_ text: String, bounds: [CGRect]) -> [Passage] {
        let original = Passage(text: text, bounds: bounds)
        guard text.contains("=") else { return [original] }
        let source = text as NSString
        let matches = arithmeticRow.matches(in: text, range: NSRange(location: 0, length: source.length))
        guard !matches.isEmpty else { return [original] }

        // Only treat the passage as a list when it consists entirely of complete equations.
        // An equation embedded in ordinary prose keeps its original paragraph.
        var cursor = 0
        for match in matches {
            let gap = source.substring(with: NSRange(cursor..<match.range.location))
            guard gap.allSatisfy(\.isWhitespace), cursor == 0 || !gap.isEmpty else {
                return [original]
            }
            cursor = match.range.upperBound
        }
        guard source.substring(from: cursor).allSatisfy(\.isWhitespace) else {
            return [original]
        }

        return matches.enumerated().map { index, match in
            let expression = match.range(at: 1)
            let prefix = source.substring(with: NSRange(match.range.location..<expression.location))
            let chinese = prefix.unicodeScalars.contains { $0.properties.isIdeographic }
            let operators = chinese ? ["加", "减", "减", "乘以", "除以", "等于"]
                                    : ["plus", "minus", "minus", "times", "divided by", "equals"]
            var words = source.substring(with: expression)
            for (symbol, spoken) in zip(["+", "−", "-", "×", "÷", "="], operators) {
                let escaped = NSRegularExpression.escapedPattern(for: symbol)
                words = words.replacingOccurrences(of: "\\h*\(escaped)\\h*", with: chinese ? spoken : " \(spoken) ",
                                                   options: .regularExpression)
            }
            let regions = bounds.count == matches.count ? [bounds[index]] : bounds
            return Passage(text: prefix + words, bounds: regions)
        }
    }

    private static func spokenText(_ text: String) -> String? {
        // PDFKit exposes tagged figures as object replacement characters, including on image-only pages.
        let spoken = text.replacingOccurrences(of: "\u{FFFC}", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return spoken.isEmpty ? nil : spoken
    }

    static func continuation(after selection: PDFSelection, in document: PDFDocument) -> Origin? {
        for page in selection.pages.sorted(by: { document.index(for: $0) > document.index(for: $1) }) {
            let index = document.index(for: page)
            guard (0..<document.pageCount).contains(index) else { continue }
            if let pageSelection = Self.selection(selection, on: page, excluding: []),
               let range = PDFTaggedSelection.content(for: pageSelection, joining: ReaderTranslationText.append)?
                   .passages.last?.ranges.last?.range {
                return .afterSelection(page: index, offset: range.upperBound)
            }
            let ranges = (0..<selection.numberOfTextRanges(on: page))
                .map { selection.range(at: $0, on: page) }
                .filter { $0.location != NSNotFound && $0.length > 0 }
            let lines = ReaderPDFTranslation.readingOrder(ReaderPDFTranslation.readingLines(on: page, pageIndex: index))
            for line in lines.reversed() {
                guard let range = line.sourceRange else { continue }
                let overlaps = ranges.map { NSIntersectionRange($0, NSRange(range)) }
                if let end = overlaps.filter({ $0.length > 0 }).map(\.upperBound).max() {
                    return .afterSelection(page: index, offset: end)
                }
            }
            if let end = ranges.map(\.upperBound).max() {
                return .afterSelection(page: index, offset: end)
            }
        }
        return nil
    }

    private static func firstSelectedPoint(_ selection: PDFSelection, in document: PDFDocument) -> (page: Int, offset: Int)? {
        if let tagged = PDFTaggedSelection.content(for: selection, joining: ReaderTranslationText.append) {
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

    private static func firstVisiblePassage(in document: PDFDocument, pages: [VisiblePage],
                                            recognition: [Int: [ReaderPDFRecognizedLine]], narration: NarrationLines)
        -> (index: Int, region: CGRect, paragraphs: [Passage])? {
        for entry in pages.sorted(by: { $0.index < $1.index }) {
            guard (0..<document.pageCount).contains(entry.index), let page = document.page(at: entry.index) else { continue }
            let region = entry.region.intersection(page.bounds(for: .cropBox))
            guard !region.isEmpty else { continue }
            let paragraphs = passages(on: page, index: entry.index, recognition: recognition[entry.index] ?? [],
                                      narration: narration, start: .visible(region))
            if !paragraphs.isEmpty { return (entry.index, region, paragraphs) }
        }
        return nil
    }

    private static func passages(on page: PDFPage, index: Int, recognition: [ReaderPDFRecognizedLine],
                                 narration: NarrationLines, start: Start?) -> [Passage] {
        let margins = narration.margins(on: index)
        func isMargin(_ line: Line) -> Bool { ReaderPDFTranslation.isRunningMatter(line, margins: margins) }
        let all = narration.lines(on: index).sorted {
            ($0.bounds?.midY ?? 0, $0.bounds?.midX ?? 0) < ($1.bounds?.midY ?? 0, $1.bounds?.midX ?? 0)
        }
        let body = all.filter { !isMargin($0) }
        let ordered = ReaderPDFTranslation.readingOrder(isViewport(start) ? body : all)
        let hasOCR = body.contains { $0.recognition != nil }
        let full = hasOCR ? nil : page.selection(for: page.bounds(for: .cropBox)).flatMap { full in
            margins.isEmpty ? full : selection(full, on: page, excluding: all.filter(isMargin))
        }
        let source = (page.string ?? "") as NSString
        var first: Int?
        var offset: Int?
        var recognizedOffset: Int?
        if let start {
            switch start {
            case .offset(let location):
                first = ordered.firstIndex { $0.sourceRange?.contains(location) == true }
                offset = location
            case .afterOffset(let end):
                if let full {
                    var passedEnd = false
                    let tagged = PDFTaggedSelection.visiblePassages(for: full, firstOffset: { range in
                        if passedEnd { return range.lowerBound }
                        guard end > 0, range.contains(end - 1) else { return nil }
                        passedEnd = true
                        return range.contains(end) ? end : nil
                    }, joining: ReaderTranslationText.append)
                    if let tagged, passedEnd { return pagePassages(tagged, on: page) }
                }
                if end > 0, let match = ordered.firstIndex(where: { $0.sourceRange?.contains(end - 1) == true }) {
                    if ordered[match].sourceRange?.contains(end) == true {
                        first = match
                        offset = end
                    } else {
                        first = match + 1
                    }
                } else if let nextLine = ordered.firstIndex(where: { ($0.sourceRange?.lowerBound ?? -1) >= end }) {
                    first = nextLine
                } else {
                    return []
                }
            case .point(let position):
                let point = displayPoint(position, on: page)
                for (lineIndex, line) in ordered.enumerated() where line.bounds?.contains(point) == true {
                    if let recognized = line.recognition, let glyphs = recognized.glyphs, !glyphs.isEmpty {
                        guard let hit = firstOCRCharacter(in: recognized, glyphs: glyphs,
                                                          where: { $0.contains(position) }) else { continue }
                        recognizedOffset = hit
                    } else if let range = line.sourceRange {
                        guard let hit = character(at: position, on: page, source: source, in: range) else { continue }
                        offset = hit
                    }
                    first = lineIndex
                    break
                }
                // A context command on an image or blank margin has no text start.
                if first == nil { return [] }
            case .visible(let rect):
                guard let bounds = ReaderPDFTranslation.displayed(rect, rotation: page.rotation) else { return [] }
                if let full, let tagged = PDFTaggedSelection.visiblePassages(for: full, firstOffset: { range in
                    firstVisibleCharacter(in: rect, on: page, source: source, range: range)
                }, joining: ReaderTranslationText.append) { return pagePassages(tagged, on: page) }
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
                if first == nil { return [] }
            case .recognized(let line, let start, let afterSelection):
                let hitOffset = afterSelection && start > 0 ? start - 1 : start
                if let match = ordered.firstIndex(where: { $0.recognition?.id == line }) {
                    let length = ordered[match].text.utf16.count
                    if (0..<length).contains(start) {
                        first = match
                        recognizedOffset = start
                    } else if afterSelection && start == length {
                        first = match + 1
                    }
                } else if let duplicate = recognition.first(where: { $0.id == line }),
                          let glyph = duplicate.glyphs?.first(where: { $0.range.contains(hitOffset) }),
                          let region = ReaderPDFTranslation.displayed(duplicate.bounds, rotation: page.rotation),
                          ReaderPDFRecognition.matchesNative(duplicate.text, in: ordered.filter {
                              $0.recognition == nil && $0.bounds?.intersects(region) == true
                          }.map(\.text).joined()) {
                    // When the text layer supplies this line, carry the explicit OCR hit over to it.
                    let point = CGPoint(x: glyph.bounds.midX, y: glyph.bounds.midY)
                    let sharedBoxOffsets = duplicate.glyphs?.filter { $0.bounds == glyph.bounds }
                        .map(\.range.lowerBound) ?? []
                    guard let displayedBox = ReaderPDFTranslation.displayed(glyph.bounds, rotation: page.rotation) else { return [] }
                    for (lineIndex, row) in ordered.enumerated() where row.bounds?.intersects(displayedBox) == true {
                        guard let range = row.sourceRange else { continue }
                        let match = source.range(of: duplicate.text, options: .literal, range: NSRange(range))
                        let native: Int?
                        if match.location != NSNotFound, (0..<match.length).contains(hitOffset),
                           source.range(of: duplicate.text, options: [.literal, .backwards], range: NSRange(range)) == match {
                            native = source.rangeOfComposedCharacterSequence(at: match.location + hitOffset).location
                        } else if sharedBoxOffsets.count == 1 {
                            native = character(at: point, on: page, source: source, in: range)
                        } else if !afterSelection, start == sharedBoxOffsets.min() {
                            native = firstVisibleCharacter(in: glyph.bounds, on: page, source: source, range: range)
                        } else {
                            native = nil
                        }
                        guard let native else { continue }
                        let boundary = afterSelection && start > 0
                            ? source.rangeOfComposedCharacterSequence(at: native).upperBound : native
                        first = range.contains(boundary) ? lineIndex : lineIndex + 1
                        offset = range.contains(boundary) ? boundary : nil
                        break
                    }
                }
                if first == nil { return [] }
            }
        }
        if first == ordered.endIndex { return [] }
        if let full, !isViewport(start) {
            if let tagOffset = offset ?? first.flatMap({ ordered[$0].sourceRange?.lowerBound }),
               let tagged = PDFTaggedSelection.content(for: full, startingAt: (index, tagOffset),
                                                              joining: ReaderTranslationText.append) {
                return pagePassages(tagged.passages, on: page)
            }
            if first == nil { return passages(in: full, on: page) }
        }
        var suffix = Array(ordered[(first ?? ordered.startIndex)...])
        if let offset, let row = suffix.first, let range = row.sourceRange, range.contains(offset) {
            let clipped = page.selection(for: NSRange(offset..<range.upperBound)).flatMap {
                ReaderPDFTranslation.displayed($0.bounds(for: page), rotation: page.rotation)
            }
            suffix[0] = Line(text: source.substring(with: NSRange(offset..<range.upperBound)), page: index,
                             bounds: row.bounds, sourceRange: offset..<range.upperBound, highlightBounds: clipped)
        } else if let recognizedOffset, let row = suffix.first {
            let glyphBounds = row.recognition?.glyphs?.filter { $0.range.upperBound > recognizedOffset }.map(\.bounds)
                .reduce(CGRect.null) { $0.union($1) }
            let clipped = glyphBounds.flatMap { ReaderPDFTranslation.displayed($0, rotation: page.rotation) }
            suffix[0] = Line(text: (row.text as NSString).substring(from: recognizedOffset), page: row.page,
                             bounds: row.bounds, highlightBounds: clipped)
        }
        return pagePassages(ReaderPDFTranslation.passages(from: suffix.filter { !isMargin($0) }, pageLines: { _ in body }),
                            rotation: page.rotation)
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
        return firstOCRCharacter(in: line, glyphs: glyphs, where: { $0.intersects(region) })
    }

    private static func firstOCRCharacter(in line: ReaderPDFRecognizedLine, glyphs: [ReaderPDFRecognizedLine.Glyph],
                                          where matches: (CGRect) -> Bool) -> Int? {
        let source = line.text as NSString
        return glyphs.compactMap { glyph -> Int? in
            guard !glyph.range.isEmpty, glyph.range.lowerBound >= 0, glyph.range.upperBound <= source.length,
                  matches(glyph.bounds), !source.substring(with: NSRange(glyph.range)).allSatisfy(\.isWhitespace) else { return nil }
            return source.rangeOfComposedCharacterSequence(at: glyph.range.lowerBound).location
        }.min()
    }

    private static func displayPoint(_ point: CGPoint, on page: PDFPage) -> CGPoint {
        let marker = CGRect(x: point.x - 0.05, y: point.y - 0.05, width: 0.1, height: 0.1)
        let rect = ReaderPDFTranslation.displayed(marker, rotation: page.rotation) ?? marker
        return CGPoint(x: rect.midX, y: rect.midY)
    }

    private static func character(at point: CGPoint, on page: PDFPage, source: NSString, in range: Range<Int>) -> Int? {
        firstCharacter(on: page, source: source, in: range) { $0.contains(point) }
    }

    private static func firstVisibleCharacter(in region: CGRect, on page: PDFPage, source: NSString, range: Range<Int>) -> Int? {
        firstCharacter(on: page, source: source, in: range) { $0.intersects(region) }
    }

    private static func firstCharacter(on page: PDFPage, source: NSString, in range: Range<Int>,
                                       meets: (CGRect) -> Bool) -> Int? {
        guard range.lowerBound >= 0, range.upperBound <= source.length else { return nil }
        var index = range.lowerBound
        while index < range.upperBound {
            let cluster = source.rangeOfComposedCharacterSequence(at: index)
            index = NSMaxRange(cluster)
            if source.substring(with: cluster).allSatisfy(\.isWhitespace) { continue }
            if let selection = page.selection(for: cluster), meets(selection.bounds(for: page)) { return cluster.location }
        }
        return nil
    }
}
