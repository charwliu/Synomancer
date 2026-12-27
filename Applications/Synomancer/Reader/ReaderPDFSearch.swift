import EBookSystemRenderer
import Foundation
import PDFKit

enum ReaderPDFMatchNavigation {
    // One row per matching page in increasing page order. Prefer the selected
    // hit over the viewport, which can report the other half of a spread.
    static func next<Page>(in pages: [Page], id: KeyPath<Page, Int>, selected: Int?,
                           visible: Int, forward: Bool) -> Page? {
        guard !pages.isEmpty else { return nil }
        func lowerBound(_ page: Int) -> Int {
            var low = 0, high = pages.count
            while low < high {
                let mid = low + (high - low) / 2
                if pages[mid][keyPath: id] < page { low = mid + 1 } else { high = mid }
            }
            return low
        }
        var pivot = selected ?? visible
        var index = lowerBound(pivot)
        if pivot != visible, index == pages.count || pages[index][keyPath: id] != pivot {
            pivot = visible
            index = lowerBound(pivot)
        }
        if !forward { return index == 0 ? pages.last : pages[index - 1] }
        if index < pages.count, pages[index][keyPath: id] == pivot { index += 1 }
        return index == pages.count ? pages.first : pages[index]
    }

    // PDFKit sometimes gives an offscreen page a valid text range but empty bounds.
    // Resolve the same range on a fresh page, never using that copy as the jump target.
    static func recoveredRegion(for selection: PDFSelection, on page: PDFPage, displayBox: PDFDisplayBox) -> CGRect? {
        guard selection.numberOfTextRanges(on: page) > 0, let document = page.document else { return nil }
        let range = selection.range(at: 0, on: page)
        guard range.location != NSNotFound, range.length > 0, let original = page.string,
              let sourceRange = Range(range, in: original) else { return nil }
        let copy: PDFDocument
        let index: Int
        if let url = document.documentURL, url.isFileURL, let reopened = PDFDocument(url: url), !reopened.isLocked {
            copy = reopened
            index = document.index(for: page)
        } else if let data = page.dataRepresentation, let single = PDFDocument(data: data) {
            copy = single
            index = 0
        } else {
            return nil
        }
        guard let fresh = copy.page(at: index), fresh.bounds(for: displayBox) == page.bounds(for: displayBox),
              let match = fresh.selection(for: range), match.string == String(original[sourceRange]) else { return nil }
        return region(for: match, on: fresh, displayBox: displayBox)
    }

    static func region(for selection: PDFSelection, on page: PDFPage, displayBox: PDFDisplayBox) -> CGRect? {
        let paper = page.bounds(for: displayBox)
        for line in selection.selectionsByLine() {
            let region = line.bounds(for: page).intersection(paper)
            if !region.isEmpty { return region }
        }
        let bounds = selection.bounds(for: page).intersection(paper)
        return bounds.isEmpty ? nil : bounds
    }
}

struct ReaderPDFOCRSearchResult: Identifiable, Sendable {
    struct Page: Sendable {
        let id: String
        let rotation: Int
        let bounds: CGRect
        let lines: [ReaderPDFRecognizedLine]
    }

    let pageID: String
    let hit: ReaderSearchHit
    let regions: [CGRect]
    let hasExactRegions: Bool

    var id: ReaderSearchHit.ID { hit.id }

    @concurrent
    static func find(_ query: String, on pages: [Page], limit: Int = 500) async throws -> [Self] {
        try await search(query, on: pages, limit: limit, countAll: false).matches
    }

    struct Results: Sendable {
        var matches: [ReaderPDFOCRSearchResult] = []
        var pages = ReaderPDFMatchSummary<String, ReaderPDFOCRSearchResult>()
    }

    @concurrent
    static func search(_ query: String, on pages: [Page], limit: Int = 500, countAll: Bool = true,
                       options: ReaderSearchOptions = .init()) async throws -> Results {
        let needle = ReaderSearchText.normalize(query)
        var results = Results()
        guard !needle.isEmpty, limit > 0 else { return results }
        for (unit, page) in pages.enumerated() {
            try Task.checkCancellation()
            let lines = page.lines.filter { $0.pageID == page.id && !$0.bounds.isEmpty && page.bounds.contains($0.bounds) }
            let paragraphs = ReaderPDFTranslation.recognitionParagraphs(lines, rotation: page.rotation)
            for (passage, paragraph) in paragraphs.enumerated() {
                try Task.checkCancellation()
                let mapped = mappedParagraph(paragraph)
                let hits = ReaderSearchText.hits(in: mapped.text, normalizedQuery: needle, unit: unit, passage: passage,
                                                 limit: countAll ? .max : limit - results.matches.count, options: options)
                for hit in hits {
                    let range = hit.range.location..<NSMaxRange(hit.range)
                    var regions: [CGRect] = []
                    var exact = true
                    for row in mapped.rows where row.range.overlaps(range) {
                        let overlap = row.range.clamped(to: range)
                        let lower = row.sourceStart + overlap.lowerBound - row.range.lowerBound
                        let upper = lower + overlap.count
                        let sourceRange = lower..<upper
                        let bounds = ReaderPDFOCRWordSelection.bounds(of: sourceRange, in: row.line)
                        if let bounds, !bounds.isEmpty, page.bounds.contains(bounds) {
                            regions.append(bounds)
                        } else {
                            regions.append(row.line.bounds)
                            // A legacy line box is exact only when the entire visible line matched.
                            exact = exact && overlap == row.range
                        }
                    }
                    if !regions.isEmpty {
                        let result = Self(pageID: page.id, hit: hit, regions: regions, hasExactRegions: exact)
                        if countAll { results.pages.record(result, on: page.id) }
                        if results.matches.count < limit { results.matches.append(result) }
                    }
                }
                if !countAll && results.matches.count == limit { return results }
            }
        }
        return results
    }

    private struct Row {
        let line: ReaderPDFRecognizedLine
        let sourceStart: Int
        var range: Range<Int>
    }

    private static func mappedParagraph(_ lines: [ReaderPDFRecognizedLine]) -> (text: String, rows: [Row]) {
        var text = ""
        var rows: [Row] = []
        for line in lines {
            let value = line.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !value.isEmpty else { continue }
            let count = value.utf16.count
            if text.isEmpty {
                text = value
            } else {
                // The text joiner removes a soft hyphen at a wrapped line ending.
                if text.last == "\u{00AD}", var previous = rows.popLast() {
                    previous.range = previous.range.dropLast()
                    if !previous.range.isEmpty { rows.append(previous) }
                }
                ReaderTranslationText.append(value, to: &text)
            }
            let end = text.utf16.count
            let sourceStart = line.text.prefix(while: \.isWhitespace).utf16.count
            rows.append(Row(line: line, sourceStart: sourceStart, range: (end - count)..<end))
        }
        return (text, rows)
    }
}

enum ReaderPDFNativeSearch {
    private struct Line {
        let text: String
        let range: Range<Int>
    }

    static func passages(on page: PDFPage, text: String) throws -> [ReaderSearchPassage] {
        let source = text as NSString
        var raw = ReaderSearchPassage(text: text)
        var projections: [ReaderSearchPassage] = []
        var placed: [(range: Range<Int>, column: Int)] = []
        for (column, paragraphs) in ReaderPDFTranslation.searchColumns(on: page).enumerated() {
            for paragraph in paragraphs {
                try Task.checkCancellation()
                let lines = paragraph.compactMap { line -> Line? in
                    guard let bounds = line.sourceRange, bounds.lowerBound >= 0, bounds.upperBound <= source.length else { return nil }
                    let range = source.range(of: line.text, options: .literal, range: NSRange(bounds))
                    guard range.location != NSNotFound, range.length > 0 else { return nil }
                    return Line(text: line.text, range: range.location..<NSMaxRange(range))
                }
                guard lines.count == paragraph.count, let first = lines.first else { continue }
                placed.append(contentsOf: lines.map { ($0.range, column) })
                var logical = first.text
                var spans = [ReaderPDFSearchGeometry.Span(local: 0..<logical.utf16.count, page: first.range,
                                                          followsInterleaving: false)]
                var removals: [Range<Int>] = []
                func finishProjection() {
                    if spans.contains(where: \.followsInterleaving) {
                        projections.append(ReaderSearchPassage(text: logical, layoutRemovals: removals,
                                                               pdfGeometry: ReaderPDFSearchGeometry(spans: spans)))
                    }
                }
                for (before, after) in zip(lines, lines.dropFirst()) {
                    let gap = before.range.upperBound <= after.range.lowerBound
                        ? before.range.upperBound..<after.range.lowerBound : nil
                    let between = gap.map { source.substring(with: NSRange($0)) }
                    let blank = between.map { $0.allSatisfy(\.isWhitespace) && $0.filter(\.isNewline).count > 1 } ?? false
                    if before.range.overlaps(after.range) || blank {
                        finishProjection()
                        logical = after.text
                        spans = [.init(local: 0..<logical.utf16.count, page: after.range, followsInterleaving: false)]
                        removals = []
                        continue
                    }
                    let interleaved = !(between?.allSatisfy(\.isWhitespace) ?? false)
                    let joins = after.text.first.map { removesLayout(after: before.text, before: $0) } ?? false
                    let leftEnd = logical.utf16.count
                    logical.append("\n")
                    let rightStart = leftEnd + 1
                    if joins {
                        let softHyphen = before.text.last == "\u{00AD}"
                        removals.append((softHyphen ? leftEnd - 1 : leftEnd)..<rightStart)
                        if let gap, !interleaved, between?.contains(where: \.isNewline) == true {
                            raw.layoutRemovals.append((softHyphen ? gap.lowerBound - 1 : gap.lowerBound)..<gap.upperBound)
                        }
                    }
                    logical.append(contentsOf: after.text)
                    spans.append(.init(local: rightStart..<logical.utf16.count, page: after.range, followsInterleaving: interleaved))
                }
                finishProjection()
            }
        }
        raw.layoutRemovals.sort { $0.lowerBound < $1.lowerBound }
        if !projections.isEmpty {
            let ordered = placed.sorted { $0.range.lowerBound < $1.range.lowerBound }
            let breaks = zip(ordered, ordered.dropFirst()).compactMap { before, after -> Int? in
                let end = before.range.upperBound
                guard before.column != after.column, end <= after.range.lowerBound,
                      source.substring(with: NSRange(end..<after.range.lowerBound)).allSatisfy(\.isWhitespace) else { return nil }
                return end
            }
            raw.pdfGeometry = ReaderPDFSearchGeometry(breaks: breaks)
        }
        return [raw] + projections
    }

    private static func removesLayout(after text: some StringProtocol, before start: Character) -> Bool {
        guard let end = text.last else { return false }
        if end == "\u{00AD}" { return start.isLetter }
        if ["-", "\u{2010}", "\u{2011}"].contains(end), text.dropLast().last?.isLetter == true, start.isLetter {
            return true
        }
        return ReaderTranslationText.isCJK(end) && ReaderTranslationText.isCJK(start)
    }

    static func selection(for hit: ReaderSearchHit, on page: PDFPage) -> PDFSelection? {
        func exact(_ range: NSRange, text expected: String) -> PDFSelection? {
            guard range.location >= 0, range.location <= page.numberOfCharacters,
                  range.length > 0, range.length <= page.numberOfCharacters - range.location,
                  let selection = page.selection(for: range), let text = selection.string,
                  ReaderSearchText.normalize(text) == ReaderSearchText.normalize(expected) else { return nil }
            return selection
        }
        if hit.pdfFragments.isEmpty { return exact(hit.range, text: hit.match) }
        guard let document = page.document else { return nil }
        var pieces: [PDFSelection] = []
        for fragment in hit.pdfFragments {
            guard let selection = exact(NSRange(fragment.range), text: fragment.text) else { return nil }
            pieces.append(selection)
        }
        let result = PDFSelection(document: document)
        result.add(pieces)
        return result
    }
}

/// Only ranges cross the actor boundary. Revalidate them against the live
/// document before composing a single copyable, multi-page selection.
struct ReaderPDFBoundaryMatch: Sendable {
    let firstPage: Int
    let fragments: [ReaderPDFSearchFragment]

    func selection(in document: PDFDocument) -> PDFSelection? {
        let result = PDFSelection(document: document)
        for (offset, fragment) in fragments.enumerated() {
            guard let page = document.page(at: firstPage + offset),
                  fragment.range.upperBound <= page.numberOfCharacters,
                  let piece = page.selection(for: NSRange(fragment.range)),
                  piece.string == fragment.text else { return nil }
            result.add(piece)
        }
        return result
    }
}

actor ReaderPDFSearchPages {
    private let file: URL
    private var document: PDFDocument?
    private let readingLease: ReaderReadingLease?

    init(file: URL, readingLease: ReaderReadingLease? = nil) {
        self.file = file
        self.readingLease = readingLease
    }

    func passages(on index: Int) async throws -> [ReaderSearchPassage] {
        try await PDFRenderScheduler.shared.waitForForeground()
        defer { withExtendedLifetime(readingLease) {} }
        try Task.checkCancellation()
        guard let page = try openDocument().page(at: index) else { throw ReaderFailure.missingBook }
        guard let text = page.string, !text.isEmpty else { return [] }
        return try ReaderPDFNativeSearch.passages(on: page, text: text)
    }

    private var curvedPages: IndexSet?

    // The persistent index stores each page independently. Supplement it only
    // for tagged books, without storing duplicate page text in the index.
    func boundaryMatches(_ query: String, options: ReaderSearchOptions) async throws -> [ReaderPDFBoundaryMatch] {
        let needle = ReaderSearchText.normalize(query)
        guard needle.count > 1 else { return [] }
        let pdf = try openDocument()
        guard pdf.pageCount > 1, let catalog = pdf.page(at: 0)?.pageRef?.document?.catalog,
              CGPDFDictionaryGetDictionary(catalog, "StructTreeRoot", nil) else { return [] }
        if curvedPages == nil {
            var pages = IndexSet()
            for index in 0..<pdf.pageCount {
                try Task.checkCancellation()
                try await PDFRenderScheduler.shared.waitForForeground()
                if let ref = pdf.page(at: index)?.pageRef, EBookPDFTextContours(page: ref) != nil {
                    pages.insert(index)
                }
            }
            curvedPages = pages
        }
        guard let curvedPages, !curvedPages.isEmpty else { return [] }
        var results: [ReaderPDFBoundaryMatch] = []
        var window: [(index: Int, text: String, length: Int)] = []
        let length = needle.utf16.count
        // Each nonempty page contributes at least one UTF-16 unit. Ignore
        // pages too far away to take part, even for a multi-page phrase.
        var candidates = IndexSet()
        for run in curvedPages.rangeView {
            candidates.insert(integersIn: max(0, run.lowerBound - length)..<min(pdf.pageCount, run.upperBound + length))
        }
        for index in candidates {
            if let last = window.last, last.index + 1 != index { window.removeAll() }
            try Task.checkCancellation()
            try await PDFRenderScheduler.shared.waitForForeground()
            guard let text = pdf.page(at: index)?.string, !text.isEmpty else {
                window.removeAll()
                continue
            }
            let count = ReaderSearchText.normalize(text).utf16.count
            guard count > 0 else { window.removeAll(); continue }
            window.append((index, text, count))
            if let first = window.first, first.index < index, curvedPages.intersects(integersIn: first.index...index) {
                var joined = ""
                var spans: [ReaderPDFSearchGeometry.Span] = []
                for page in window {
                    let trimmed = page.text.trimmingCharacters(in: .whitespacesAndNewlines)
                    let source = (page.text as NSString).range(of: trimmed, options: .literal)
                    // Include a character of context for whole-word checks.
                    let slice: Substring
                    if page.index == first.index { slice = trimmed.suffix(length + 1) }
                    else if page.index == index { slice = trimmed.prefix(length + 1) }
                    else { slice = trimmed[...] }
                    if let left = joined.last, let right = slice.first,
                       !ReaderTranslationText.isCJK(left) || !ReaderTranslationText.isCJK(right) {
                        joined.append("\n")
                    }
                    let offset = source.location + slice.startIndex.utf16Offset(in: trimmed)
                    let start = joined.utf16.count
                    joined += slice
                    spans.append(.init(local: start..<joined.utf16.count, page: offset..<(offset + slice.utf16.count),
                                       followsInterleaving: page.index == index))
                }
                let hits = ReaderSearchText.hits(in: joined, normalizedQuery: needle, unit: index, passage: 0,
                                                 limit: 1, pdfGeometry: .init(spans: spans), options: options)
                if let hit = hits.first {
                    let start = index + 1 - hit.pdfFragments.count
                    if curvedPages.intersects(integersIn: start...index) {
                        results.append(.init(firstPage: start, fragments: hit.pdfFragments))
                    }
                }
            }
            // Keep only pages needed to reach the next boundary.
            var remaining = length
            for page in window.reversed() {
                remaining -= page.length
                if remaining <= 0 {
                    window.removeAll { $0.index < page.index }
                    break
                }
            }
        }
        return results
    }

    func recognizedPassages(_ cache: [String: [ReaderPDFRecognizedLine]], pageIDs: [String])
        throws -> [Int: [ReaderAIPDFOCRPassage]] {
        defer { withExtendedLifetime(readingLease) {} }
        try Task.checkCancellation()
        guard !cache.isEmpty else { return [:] }
        let source = try openDocument()
        guard pageIDs.count == source.pageCount else { throw ReaderFailure.missingBook }
        var result: [Int: [ReaderAIPDFOCRPassage]] = [:]
        for (index, pageID) in pageIDs.enumerated() {
            try Task.checkCancellation()
            guard let lines = cache[pageID], let page = source.page(at: index) else { continue }
            let passages = ReaderAIPDFCitation.recognizedPassages(lines, on: page, pageID: pageID)
            if !passages.isEmpty { result[index] = passages }
        }
        return result
    }

    func summaryContents(on index: Int, fingerprint: String, pageIDs: [String],
                         recognized: [ReaderPDFRecognizedLine], completedOCR: Bool) throws -> ReaderAIBookSummary.Contents {
        defer { withExtendedLifetime(readingLease) {} }
        return try ReaderAIPDFCitation.summaryContents(in: openDocument(), index: index, fingerprint: fingerprint,
                                                        pageIDs: pageIDs, recognized: recognized, completedOCR: completedOCR)
    }

    private func openDocument() throws -> PDFDocument {
        if let document { return document }
        guard let opened = PDFDocument(url: file), !opened.isEncrypted, opened.allowsCopying else {
            throw ReaderFailure.missingBook
        }
        document = opened
        return opened
    }
}
