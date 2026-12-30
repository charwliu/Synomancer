import Foundation
@_spi(PDFRendering) import PDFCore

extension ReaderAIPDFCitation {
    struct ViewportTarget {
        enum Highlight {
            case text(PDFSelection)
            case ocr([ResolvedOCRPage])
        }

        let page: PDFPage
        let region: CGRect?
        let highlight: Highlight?

        @MainActor
        func showHighlight(in view: some ReaderPDFCitationPresenter<Self>) {
            view.present(self)
        }
    }

    static func resolveViewport(_ target: ReaderAICitationTarget, in document: PDFDocument, fingerprint: String,
                                pageIDs: [String], displayBox: PDFDisplayBox) -> ViewportTarget? {
        if let position = resolvePosition(target, in: document, fingerprint: fingerprint, pageIDs: pageIDs) {
            return .init(page: position.page, region: position.rect, highlight: nil)
        }
        if let selection = resolve(target, in: document, fingerprint: fingerprint, pageIDs: pageIDs),
           let page = selection.pages.min(by: { document.index(for: $0) < document.index(for: $1) }),
           let firstLine = selection.selectionsByLine().first(where: { $0.pages.contains(where: { $0 === page }) }) {
            let region = firstLine.bounds(for: page).intersection(page.bounds(for: displayBox))
            guard !region.isEmpty else { return nil }
            return .init(page: page, region: region, highlight: .text(selection))
        }
        if let pages = resolveOCR(target, in: document, fingerprint: fingerprint, pageIDs: pageIDs),
           let first = pages.first, let region = first.regions.first {
            return .init(page: first.page, region: region, highlight: .ocr(pages))
        }
        return nil
    }

    static func resolvePosition(_ target: ReaderAICitationTarget, in document: PDFDocument, fingerprint: String,
                                pageIDs: [String]) -> (page: PDFPage, rect: CGRect?)? {
        guard !document.isLocked, target.isValid, case .pdfPosition(let version, let pageID, let rect) = target.anchor,
              version == fingerprint, let index = pageIDs.firstIndex(of: pageID), index < document.pageCount,
              let page = document.page(at: index),
              rect.map({ page.bounds(for: .cropBox).contains($0) }) ?? true else { return nil }
        return (page, rect)
    }

    static func summaryContents(in document: PDFDocument, index: Int, fingerprint: String, pageIDs: [String],
                                recognized: [ReaderPDFRecognizedLine], completedOCR: Bool) throws -> ReaderAIBookSummary.Contents {
        try Task.checkCancellation()
        guard !document.isLocked, document.allowsCopying, pageIDs.indices.contains(index),
              (0..<document.pageCount).contains(index), let page = document.page(at: index) else { return .missing }
        let raw = (page.string ?? "") as NSString
        let ranges = ReaderAIBookSummary.partitions(in: raw).filter {
            !raw.substring(with: NSRange($0)).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        var passages: [ReaderAITextPassage] = []
        for range in ranges {
            try Task.checkCancellation()
            if range.upperBound <= page.numberOfCharacters, let selection = page.selection(for: NSRange(range)),
               let passage = capture(selection, in: document, fingerprint: fingerprint, pageIDs: pageIDs) {
                passages.append(passage)
            }
        }
        let nativeComplete = passages.count == ranges.count
        let ocr = recognizedPassages(recognized, on: page, pageID: pageIDs[index])
        let ocrPassages = ocr.compactMap {
            recognizedText([$0], in: document, index: index, fingerprint: fingerprint, pageIDs: pageIDs)
        }
        passages += ocrPassages
        if nativeComplete && ((completedOCR && ocrPassages.count == ocr.count) || (!ranges.isEmpty && ocr.isEmpty)) {
            return .init(coverage: .complete, passages: passages)
        }
        return passages.isEmpty ? .missing : .init(coverage: .partial, passages: passages)
    }

    static func recognizedPassages(_ lines: [ReaderPDFRecognizedLine], on page: PDFPage,
                                   pageID: String) -> [ReaderAIPDFOCRPassage] {
        recognizedPassages(lines, crop: page.bounds(for: .cropBox), rotation: page.rotation, pageID: pageID)
    }

    static func recognizedText(_ recognized: [ReaderAIPDFOCRPassage], in document: PDFDocument, index: Int,
                               fingerprint: String, pageIDs: [String]) -> ReaderAITextPassage? {
        guard !document.isLocked, document.allowsCopying, pageIDs.indices.contains(index),
              (0..<document.pageCount).contains(index), let page = document.page(at: index),
              !recognized.isEmpty else { return nil }
        return recognizedText(recognized, crop: page.bounds(for: .cropBox), index: index,
                              fingerprint: fingerprint, pageIDs: pageIDs)
    }

    static func captureOCR(_ selection: ReaderPDFOCRSelection, in document: PDFDocument, fingerprint: String,
                           pageIDs: [String]) -> ReaderAITextPassage? {
        guard let target = selection.citation(fingerprint: fingerprint, pageIDs: pageIDs),
              resolveOCR(target, in: document, fingerprint: fingerprint, pageIDs: pageIDs) != nil else { return nil }
        return ReaderAITextPassage(text: selection.extractedText, citation: target)
    }

    struct ResolvedOCRPage {
        let page: PDFPage
        let regions: [CGRect]
    }

    static func resolveOCR(_ target: ReaderAICitationTarget, in document: PDFDocument, fingerprint: String,
                           pageIDs: [String]) -> [ResolvedOCRPage]? {
        guard !document.isLocked, document.allowsCopying, target.isValid,
              case .pdfOCR(let version, _, _) = target.anchor, version == fingerprint,
              let pages = target.ocrPages else { return nil }
        var result: [ResolvedOCRPage] = []
        var previousIndex = -1
        for entry in pages {
            guard let index = pageIDs.firstIndex(of: entry.pageID), index > previousIndex, index < document.pageCount,
                  let page = document.page(at: index),
                  entry.regions.allSatisfy(page.bounds(for: .cropBox).contains) else { return nil }
            result.append(.init(page: page, regions: entry.regions))
            previousIndex = index
        }
        // The file fingerprint identifies the original scan, independent of any local OCR cache.
        return result
    }

    static func currentPage(in document: PDFDocument, index: Int, fingerprint: String, pageIDs: [String]) -> ReaderAICurrentText? {
        guard !document.isLocked, document.allowsCopying, (0..<document.pageCount).contains(index),
              let page = document.page(at: index),
              let source = page.string, !source.isEmpty else { return nil }
        let maximum = ReaderAICurrentText.maximumCharacters
        let prefix = source.prefix(maximum)
        let isPartial = prefix.endIndex != source.endIndex
        let length = isPartial ? min(page.numberOfCharacters, prefix.utf16.count) : page.numberOfCharacters
        guard length > 0, let selection = page.selection(for: NSRange(location: 0, length: length)),
              let passage = capture(selection, in: document, fingerprint: fingerprint, pageIDs: pageIDs),
              passage.text.count <= maximum else { return nil }
        return ReaderAICurrentText(label: String(appLocalized: "Page \(index + 1)"),
                                   isPartial: isPartial, passage: passage)
    }

    static func capture(_ selection: PDFSelection, in document: PDFDocument, fingerprint: String,
                        pageIDs: [String]) -> ReaderAITextPassage? {
        guard !document.isLocked, document.allowsCopying else { return nil }
        let text = ReaderPDFTranslation.text(for: selection)
        guard !text.isEmpty else { return nil }
        let unanchored = ReaderAITextPassage(text: text)
        guard (1...ReaderAICitationTarget.maximumPDFPages).contains(selection.pages.count) else { return unanchored }
        let ordered = selection.pages.map { (document.index(for: $0), $0) }.sorted { $0.0 < $1.0 }
        var pages: [ReaderAIPDFPageRanges] = []
        for (index, page) in ordered {
            let count = selection.numberOfTextRanges(on: page)
            guard pageIDs.indices.contains(index), (1...128).contains(count) else { return unanchored }
            var ranges: [Range<Int>] = []
            for offset in 0..<count {
                let range = selection.range(at: offset, on: page)
                guard range.location != NSNotFound, range.location <= page.numberOfCharacters,
                      range.length > 0, range.length <= page.numberOfCharacters - range.location else { return unanchored }
                ranges.append(range.location..<NSMaxRange(range))
            }
            pages.append(ReaderAIPDFPageRanges(pageID: pageIDs[index], ranges: ranges))
        }
        guard let first = ordered.first?.0, let last = ordered.last?.0 else { return unanchored }
        let label = first == last ? String(appLocalized: "Page \(first + 1)") : String(appLocalized: "Pages \(first + 1)–\(last + 1)")
        let target = ReaderAICitationTarget(label: label, anchor: .pdf(fingerprint: fingerprint, pages: pages), text: text)
        guard resolve(target, in: document, fingerprint: fingerprint, pageIDs: pageIDs) != nil else { return unanchored }
        return ReaderAITextPassage(text: text, citation: target)
    }

    static func verifiedSelectionText(_ target: ReaderAICitationTarget, data: Data, fingerprint: String,
                                      pageIDs: [String]) -> String? {
        guard let document = PDFDocument(data: data), document.pageCount == pageIDs.count else { return nil }
        return verifiedSelection(target, in: document, fingerprint: fingerprint, pageIDs: pageIDs)?.text
    }

    static func resolve(_ target: ReaderAICitationTarget, in document: PDFDocument, fingerprint: String,
                        pageIDs: [String]) -> PDFSelection? {
        verifiedSelection(target, in: document, fingerprint: fingerprint, pageIDs: pageIDs)?.selection
    }

    // Page offsets use UTF-16. A citation may split a grapheme, but never a scalar.
    static func validTextRanges(_ ranges: [Range<Int>], in source: NSString) -> Bool {
        func boundary(_ offset: Int) -> Bool {
            offset == source.length || !(0xDC00...0xDFFF).contains(source.character(at: offset))
        }
        return !ranges.isEmpty && ranges.allSatisfy { range in
            !range.isEmpty && range.lowerBound >= 0 && range.upperBound <= source.length
                && boundary(range.lowerBound) && boundary(range.upperBound)
        }
    }

    private static func verifiedSelection(_ target: ReaderAICitationTarget, in document: PDFDocument,
                                          fingerprint: String, pageIDs: [String]) -> (selection: PDFSelection, text: String)? {
        guard !document.isLocked, document.allowsCopying, target.isValid,
              case .pdf(let version, let pages) = target.anchor, fingerprint == version else { return nil }
        let result = PDFSelection(document: document)
        var pieces: [PDFSelection] = []
        var previous = -1
        for entry in pages {
            guard let index = pageIDs.firstIndex(of: entry.pageID), index > previous,
                  let page = document.page(at: index), let source = page.string,
                  validTextRanges(entry.ranges, in: source as NSString) else { return nil }
            previous = index
            for range in entry.ranges {
                guard range.upperBound <= page.numberOfCharacters, let selected = page.selection(for: NSRange(range)) else { return nil }
                pieces.append(selected)
            }
        }
        result.add(pieces)
        let text = ReaderPDFTranslation.text(for: result)
        return target.matches(text) ? (result, text) : nil
    }
}

extension ReaderPDFTranslation {
    static func text(for selection: PDFSelection) -> String {
        guard let document = selection.pages.first?.document, !document.isLocked, document.allowsCopying else { return "" }
        if let tagged = PDFTaggedSelection.content(for: selection, joining: ReaderTranslationText.append) {
            // A single tagged paragraph can contain several physical lines in one run.
            return segmentedText(tagged.passages.map { ReaderTranslationText.normalize($0.text) })
        }
        if let text = ReaderPDFSelectionCopies.textWithoutOverlaps(in: selection) { return segmentedText([text]) }
        return segmentedText(passages(for: selection).map(\.text))
    }

    static func passages(for selection: PDFSelection) -> [Passage] {
        guard let document = selection.pages.first?.document, !document.isLocked, document.allowsCopying else { return [] }
        let raw = normalizedBreaks(selection.string ?? "")
        var cursor = raw.startIndex
        var pageTexts: [Int: NSString] = [:]
        let lines = selection.selectionsByLine().flatMap { selection -> [Line] in
            guard let page = selection.pages.first, let pageIndex = page.document?.index(for: page),
                  let text = selection.string?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !text.isEmpty else { return [] }
            var blankBefore = false
            if let match = raw.range(of: text, range: cursor..<raw.endIndex) {
                let between = raw[cursor..<match.lowerBound]
                blankBefore = between.allSatisfy(\.isWhitespace) && between.filter(\.isNewline).count >= 2
                cursor = match.upperBound
            }
            let selected = selection.bounds(for: page)
            if pageTexts[pageIndex] == nil { pageTexts[pageIndex] = page.string.map { $0 as NSString } }
            let displayedRow = displayed(selected, rotation: page.rotation)
            guard let row = displayedRow, let source = pageTexts[pageIndex] else {
                return [Line(text: text, page: pageIndex, bounds: displayedRow,
                             startsParagraph: blankBefore)]
            }
            let pieces = fragments(in: selection, page: page, source: source, row: row)
            let range = selection.numberOfTextRanges(on: page) == 1 ? selection.range(at: 0, on: page) : nil
            let sourceRange = range.flatMap { range -> Range<Int>? in
                guard range.location <= source.length, range.length > 0,
                      range.length <= source.length - range.location else { return nil }
                return range.location..<NSMaxRange(range)
            }
            let selectedPieces = pieces.count > 1 ? pieces : [Fragment(text: text, bounds: row, range: sourceRange)]

            // At a selection endpoint PDFKit can return an entire two-column row as
            // the physical line. Borrow geometry only from the selected column.
            let at = CGPoint(x: selected.midX, y: selected.midY)
            var physicalBounds: [CGRect] = []
            if let full = page.selectionForLine(at: at),
               let fullRow = displayed(full.bounds(for: page), rotation: page.rotation),
               fullRow != row, fullRow.intersects(row) {
                let fullPieces = fragments(in: full, page: page, source: source, row: fullRow)
                physicalBounds = fullPieces.count > 1 ? fullPieces.map(\.bounds) : [fullRow]
            }
            return selectedPieces.map { piece in
                let part = piece.bounds
                let center = CGPoint(x: part.midX, y: part.midY)
                let bounds = physicalBounds.first { $0.contains(center) } ?? part
                return Line(text: piece.text, page: pageIndex, bounds: bounds, startsParagraph: blankBefore,
                            sourceRange: piece.range, highlightBounds: part)
            }
        }
        guard !lines.isEmpty else {
            return textWithoutGeometry(raw).split(whereSeparator: \.isNewline).map { Passage(text: String($0), bounds: []) }
        }
        var measuredPages: [Int: [Line]] = [:]
        func measurePage(_ pageIndex: Int) -> [Line] {
            if let cached = measuredPages[pageIndex] { return cached }
            guard let page = document.page(at: pageIndex),
                  let source = (pageTexts[pageIndex] ?? page.string.map { $0 as NSString }),
                  let wholePage = page.selection(for: page.bounds(for: .cropBox)) else { return [] }
            let measured = wholePage.selectionsByLine().flatMap { selection -> [Line] in
                guard let bounds = displayed(selection.bounds(for: page), rotation: page.rotation),
                      let text = selection.string?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else { return [] }
                let pieces = fragments(in: selection, page: page, source: source, row: bounds)
                return (pieces.count > 1 ? pieces : [Fragment(text: text, bounds: bounds, range: nil)]).map {
                    Line(text: $0.text, page: pageIndex, bounds: $0.bounds)
                }
            }
            measuredPages[pageIndex] = measured
            return measured
        }
        let pages = Set(lines.map(\.page)).sorted()
        let runningMatter = repeatedMargins(on: pages, page: { index in
            guard let page = document.page(at: index) else { return nil }
            return displayed(page.bounds(for: .cropBox), rotation: page.rotation)
        }, lines: measurePage)
        let body = lines.filter { !isRunningMatter($0, margins: runningMatter) }
        // A selection confined to the margins can be intentional.
        guard Set(body.map(\.page)).count > 1 else { return passages(from: lines, pageLines: measurePage) }
        return passages(from: body) { pageIndex in
            measurePage(pageIndex).filter { !isRunningMatter($0, margins: runningMatter) }
        }
    }

    private struct Fragment {
        let text: String
        let bounds: CGRect
        let range: Range<Int>?
    }

    private static func fragments(in selection: PDFSelection, page: PDFPage, source: NSString, row: CGRect)
        -> [Fragment] {
        let minimumGutter = row.height * 2.4
        guard row.width > minimumGutter else { return [] }
        var fragments: [Fragment] = []
        for rangeIndex in 0..<selection.numberOfTextRanges(on: page) {
            let range = selection.range(at: rangeIndex, on: page)
            guard range.location != NSNotFound, range.location <= source.length,
                  range.length <= source.length - range.location else { return [] }
            let end = NSMaxRange(range)
            var start = range.location
            var index = start
            var bounds: CGRect?
            var lastGlyph: CGRect?
            var wideGlyphs: [(index: Int, center: CGFloat)] = []
            func append(upTo endpoint: Int) {
                guard let bounds, endpoint > start else { return }
                let value = source.substring(with: NSRange(location: start, length: endpoint - start))
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if !value.isEmpty {
                    let rect = CGRect(x: bounds.minX, y: row.minY, width: bounds.width, height: row.height)
                    fragments.append(Fragment(text: value, bounds: rect, range: start..<endpoint))
                }
            }
            while index < end {
                let composed = source.rangeOfComposedCharacterSequence(at: index)
                let span = NSIntersectionRange(composed, range)
                defer { index = NSMaxRange(span) }
                let value = source.substring(with: span)
                // PDFKit may insert spaces in its text ranges that are absent from
                // the character-bounds index. Keep text and geometry in the same range.
                guard !value.allSatisfy(\.isWhitespace),
                      let selectedGlyph = page.selection(for: span),
                      let glyph = displayed(selectedGlyph.bounds(for: page), rotation: page.rotation),
                      (row.minY...row.maxY).contains(glyph.midY) else { continue }
                if glyph.width >= minimumGutter {
                    wideGlyphs.append((index, glyph.midX))
                    continue
                }
                // PDFKit can include even two columns in one selection line and
                // distribute the gutter across a space or surrounding glyphs.
                if let lastGlyph,
                   max(lastGlyph.minX - glyph.maxX, glyph.minX - lastGlyph.maxX) >= minimumGutter {
                    let forward = lastGlyph.midX < glyph.midX
                    let gutter = forward ? (lastGlyph.maxX + glyph.minX) / 2 : (glyph.maxX + lastGlyph.minX) / 2
                    let split = wideGlyphs.first { forward ? $0.center > gutter : $0.center < gutter }?.index ?? index
                    append(upTo: split)
                    start = split
                    bounds = nil
                }
                bounds = bounds.map { $0.union(glyph) } ?? glyph
                lastGlyph = glyph
                wideGlyphs.removeAll(keepingCapacity: true)
            }
            append(upTo: end)
        }
        return fragments
    }

    static func readingLines(on page: PDFPage, pageIndex: Int, selection: PDFSelection? = nil) -> [Line] {
        guard let source = page.string as NSString?,
              let selection = selection ?? page.selection(for: page.bounds(for: .cropBox)) else { return [] }
        return selection.selectionsByLine().flatMap { row -> [Line] in
            guard let bounds = displayed(row.bounds(for: page), rotation: page.rotation) else { return [] }
            let pieces = fragments(in: row, page: page, source: source, row: bounds)
            if !pieces.isEmpty {
                return pieces.map { Line(text: $0.text, page: pageIndex, bounds: $0.bounds, sourceRange: $0.range) }
            }
            return (0..<row.numberOfTextRanges(on: page)).compactMap { index in
                let range = row.range(at: index, on: page)
                guard range.location <= source.length, range.length > 0,
                      range.length <= source.length - range.location else { return nil }
                let text = source.substring(with: range).trimmingCharacters(in: .whitespacesAndNewlines)
                return text.isEmpty ? nil : Line(text: text, page: pageIndex, bounds: bounds,
                                                 sourceRange: range.location..<NSMaxRange(range))
            }
        }
    }

    static func searchColumns(on page: PDFPage, keepsWrappedSpanningRows: Bool = false) -> [[[Line]]] {
        searchColumns(in: readingLines(on: page, pageIndex: 0), keepsWrappedSpanningRows: keepsWrappedSpanningRows)
    }

    private static func textWithoutGeometry(_ raw: String) -> String {
        let lines = raw.components(separatedBy: "\n").map { Line(text: $0, page: 0, bounds: nil) }
        return text(from: lines)
    }

    private static func normalizedBreaks(_ raw: String) -> String {
        raw.replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .replacingOccurrences(of: "\u{2028}", with: "\n")
            .replacingOccurrences(of: "\u{2029}", with: "\n\n")
    }
}
