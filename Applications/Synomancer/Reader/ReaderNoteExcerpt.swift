import Foundation
import PDFKit

struct ReaderNoteExcerptDraft: Codable, Equatable, Sendable {
    let bookTitle: String
    let annotationID: String?
    let source: ReaderAIConversationSource
    private(set) var target: ReaderAICitationTarget
    let quote: String

    init(book: ReaderBook, revision: String?, target: ReaderAICitationTarget, quote: String, annotationID: String? = nil) {
        bookTitle = String(book.title.prefix(256))
        source = .book(book.generation, revision: revision?.lowercased())
        self.target = target
        self.quote = quote
        self.annotationID = annotationID
    }

    var citation: ReaderSourceCitation { .init(source: source, target: target) }

    func matchesAcrossOCRVersions(_ other: Self) -> Bool {
        bookTitle == other.bookTitle && annotationID == other.annotationID && source == other.source
            && quote.utf8.elementsEqual(other.quote.utf8) && target.matchesAcrossOCRVersions(other.target)
    }

    var withoutOCRContinuation: Self {
        var draft = self
        draft.target = target.withoutOCRContinuation
        return draft
    }

    var isValid: Bool {
        guard source.bookScope != nil, source.isValid, target.isValid, target.belongs(to: source),
              bookTitle.utf8.count <= 4096, quote.utf8.count <= 32_768,
              annotationID.map({ !$0.isEmpty && $0.utf8.count <= 256 }) ?? true else { return false }
        if case .pdfPosition = target.anchor { return quote.isEmpty }
        return !quote.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && target.matches(quote)
    }

    func markdown(comment: String) -> Data {
        func escape(_ line: String) -> String {
            line.reduce(into: "") { output, character in
                if character.isASCII, character.isPunctuation || character.isSymbol { output.append("\\") }
                output.append(character)
            }
        }
        let label = [bookTitle, target.label].filter { !$0.isEmpty }.joined(separator: " · ")
        let heading = label.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        let source = quote.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
            .map { "> " + escape(String($0)) }.joined(separator: "\n")
        return Data((escape(heading) + (quote.isEmpty ? "" : "\n\n" + source)
                     + (comment.isEmpty ? "" : "\n\n" + comment)).utf8)
    }
}

struct ReaderNoteExcerpt: Codable, Equatable, Identifiable, Sendable {
    let id: UUID
    var noteBytes: Range<Int>
    private(set) var draft: ReaderNoteExcerptDraft
    let comment: String
    var replacement: ReaderSourceCitation?

    var withoutOCRContinuation: Self {
        var excerpt = self
        excerpt.draft = draft.withoutOCRContinuation
        return excerpt
    }

    func validates(in note: Data) -> Bool {
        draft.isValid && comment.utf8.count <= 16_384 && note.startIndex == 0 && !noteBytes.isEmpty
            && noteBytes.lowerBound >= 0 && noteBytes.upperBound <= note.count
            && note[noteBytes].elementsEqual(draft.markdown(comment: comment))
            && (replacement.map {
                $0.source.isValid && $0.source.bookScope?.bookID == draft.source.bookScope?.bookID
                    && $0.target.isValid && $0.target.belongs(to: $0.source) && $0.target.matches(draft.quote)
            } ?? true)
    }

    static func matchesAcrossOCRVersions(_ first: [Self]?, _ second: [Self]?) -> Bool {
        if first == second { return true }
        guard let first, let second, first.count == second.count else { return false }
        return zip(first, second).allSatisfy { lhs, rhs in
            lhs.id == rhs.id && lhs.noteBytes == rhs.noteBytes && lhs.comment.utf8.elementsEqual(rhs.comment.utf8)
                && lhs.draft.matchesAcrossOCRVersions(rhs.draft)
                && (lhs.replacement == rhs.replacement || lhs.replacement == nil || rhs.replacement == nil)
        }
    }

    static func preserving(_ excerpts: [Self], from original: Data, in edited: Data) -> [Self] {
        guard original != edited, !excerpts.isEmpty else { return excerpts }
        let edit = ReaderNoteByteEdit(original: original, edited: edited)
        return excerpts.compactMap { originalExcerpt -> Self? in
            guard originalExcerpt.validates(in: original), let range = edit.relocated(originalExcerpt.noteBytes) else { return nil }
            var excerpt = originalExcerpt
            excerpt.noteBytes = range
            return excerpt.validates(in: edited) ? excerpt : nil
        }.sorted { $0.noteBytes.lowerBound < $1.noteBytes.lowerBound }
    }
}

struct ReaderNoteSourceSearch: Identifiable, Sendable {
    enum Reference: Equatable, Sendable {
        case excerpt(UUID)
        case answer(ReaderAINoteSourceBinding.Key)
    }

    struct Query: Sendable {
        let quote: String
        let target: ReaderAICitationTarget
    }

    enum Failure: LocalizedError {
        case originalTextUnavailable, textDoesNotMatch

        var errorDescription: String? {
            switch self {
            case .originalTextUnavailable: String(appLocalized: "The complete cited passage is unavailable.")
            case .textDoesNotMatch: String(appLocalized: "The text does not match the complete original passage.")
            }
        }
    }

    struct Match: Identifiable, Sendable {
        let id = UUID()
        let target: ReaderAICitationTarget
        let context: String
    }

    let id = UUID()
    let partition: UUID
    let noteID: UUID
    let revisionID: UUID
    let reference: Reference
    let edition: ReaderCitedBookEdition
    let matches: [Match]
    let hasMore: Bool

    static let maximumMatches = 80

    @concurrent
    static func originalText(for target: ReaderAICitationTarget, in edition: ReaderCitedBookEdition, at file: URL,
                             recognized: [String: [ReaderPDFRecognizedLine]]) async throws -> String? {
        try await ReaderLibrary.verifyCitedBookFile(file, identity: edition.file)
        if edition.book.format == .pdf {
            guard let document = PDFDocument(url: file) else { throw ReaderAINoteCitationError.invalidFile }
            guard !document.isEncrypted, !document.isLocked, document.allowsCopying
            else { throw ReaderAINoteCitationError.protectedPDF }
            let pageIDs: [String]
            if case .pdf(let revision) = edition.content { pageIDs = revision.pages }
            else { pageIDs = ReaderPDFAnchor.originalPages(count: document.pageCount) }
            if let selection = ReaderAIPDFCitation.resolve(target, in: document, fingerprint: edition.file.fingerprint,
                                                          pageIDs: pageIDs) {
                return ReaderPDFTranslation.text(for: selection)
            }
            return originalOCRText(for: target, document: document, fingerprint: edition.file.fingerprint,
                                   pageIDs: pageIDs, recognized: recognized)
        }
        let format: ReaderFormat = edition.revisionID == nil ? edition.book.format : .epub
        let package = try ReaderEPUBPackage.openReflow(file: file, format: format)
        guard let location = target.reflowLocation else { return nil }
        for (index, item) in package.spine.enumerated() {
            try Task.checkCancellation()
            guard location.spineID == nil || item.resource.id == location.spineID,
                  location.resource == item.resource.reference?.path
                    || location.resource == package.contentResource(for: item)?.reference?.path else { continue }
            let chapter = try package.chapter(at: index)
            if let range = target.reflowRange(in: chapter, revision: edition.file.fingerprint,
                                              requiringExactAnchor: true, spineID: item.resource.id) {
                return (chapter.text.string as NSString).substring(with: NSRange(range))
            }
        }
        return nil
    }

    private static func originalOCRText(for target: ReaderAICitationTarget, document: PDFDocument, fingerprint: String,
                                        pageIDs: [String], recognized: [String: [ReaderPDFRecognizedLine]]) -> String? {
        guard let matches = ReaderAIPDFCitation.resolveOCR(target, in: document, fingerprint: fingerprint, pageIDs: pageIDs),
              let first = matches.first, let last = matches.last, let firstRegion = first.regions.first,
              let lastRegion = last.regions.last else { return nil }
        let firstIndex = document.index(for: first.page)
        let lastIndex = document.index(for: last.page)
        let pages = Dictionary(uniqueKeysWithValues: (firstIndex...lastIndex).compactMap { index -> (Int, ReaderPDFOCRSelection.Page)? in
            guard let page = document.page(at: index), let lines = recognized[pageIDs[index]] else { return nil }
            return (index, ReaderPDFOCRSelection.Page(rotation: page.rotation, bounds: page.bounds(for: .cropBox),
                                                       lines: lines, complete: true))
        })
        func endpoint(_ region: CGRect, index: Int, upper: Bool) -> ReaderPDFOCRSelection.Endpoint? {
            let candidates = pages[index]?.lines.filter { $0.bounds.insetBy(dx: -0.01, dy: -0.01).contains(region) } ?? []
            guard candidates.count == 1, let line = candidates.first else { return nil }
            if line.bounds == region {
                return .init(page: index, line: line.id, offset: upper ? line.text.utf16.count : 0)
            }
            let ranges = line.glyphs?.filter { region.insetBy(dx: -0.01, dy: -0.01).contains($0.bounds) }.map(\.range) ?? []
            let offset = upper ? ranges.map(\.upperBound).max() : ranges.map(\.lowerBound).min()
            return offset.map { .init(page: index, line: line.id, offset: $0) }
        }
        guard let start = endpoint(firstRegion, index: firstIndex, upper: false),
              let end = endpoint(lastRegion, index: lastIndex, upper: true),
              let selection = ReaderPDFOCRSelection(from: start, to: end, pages: pages), target.matches(selection.text)
        else { return nil }
        return selection.text
    }

    @concurrent
    static func find(_ excerpt: Query, in edition: ReaderCitedBookEdition, at file: URL,
                     recognized: [String: [ReaderPDFRecognizedLine]]) async throws -> [Match] {
        try await ReaderLibrary.verifyCitedBookFile(file, identity: edition.file)
        try Task.checkCancellation()
        if edition.book.format == .pdf { return try pdfMatches(excerpt, in: edition, at: file, recognized: recognized) }
        return try reflowMatches(excerpt, in: edition, at: file)
    }

    private static func pdfMatches(_ excerpt: Query, in edition: ReaderCitedBookEdition,
                                   at file: URL, recognized: [String: [ReaderPDFRecognizedLine]]) throws -> [Match] {
        guard let document = PDFDocument(url: file) else { throw ReaderAINoteCitationError.invalidFile }
        guard !document.isLocked else { throw ReaderAINoteCitationError.protectedPDF }
        let pageIDs: [String]
        if case .pdf(let revision) = edition.content { pageIDs = revision.pages }
        else { pageIDs = ReaderPDFAnchor.originalPages(count: document.pageCount) }
        guard pageIDs.count == document.pageCount else { throw ReaderAINoteCitationError.invalidFile }
        if case .pdfPosition(let fingerprint, let pageID, let rect) = excerpt.target.anchor {
            guard let index = pageIDs.firstIndex(of: pageID) else { return [] }
            let target = ReaderAICitationTarget(label: String(appLocalized: "Page \(index + 1)"),
                                               anchor: .pdfPosition(fingerprint: edition.file.fingerprint, pageID: pageID,
                                                                    rect: fingerprint == edition.file.fingerprint ? rect : nil),
                                               text: "")
            return ReaderAIPDFCitation.resolvePosition(target, in: document, fingerprint: edition.file.fingerprint,
                                                      pageIDs: pageIDs) == nil ? [] : [.init(target: target, context: "")]
        }
        guard !document.isEncrypted, document.allowsCopying else { throw ReaderAINoteCitationError.protectedPDF }
        let query = ReaderSearchText.normalize(excerpt.quote)
        var matches: [Match] = []
        if case .pdf(_, let pages) = excerpt.target.anchor, pages.count > 1 {
            for range in document.findString(excerpt.quote, withOptions: .literal) where range.pages.count > 1 {
                try Task.checkCancellation()
                if let target = ReaderAIPDFCitation.capture(range, in: document, fingerprint: edition.file.fingerprint,
                                                          pageIDs: pageIDs)?.citation, target.matches(excerpt.quote) {
                    matches.append(.init(target: target, context: excerpt.quote))
                    if matches.count > maximumMatches { return matches }
                }
            }
        }
        for index in pageIDs.indices {
            try Task.checkCancellation()
            guard let page = document.page(at: index) else { continue }
            let hits = exactHits(page.string ?? "", query: query, excerpt: excerpt, unit: index)
            for hit in hits {
                guard NSMaxRange(hit.range) <= page.numberOfCharacters, let range = page.selection(for: hit.range),
                      let target = ReaderAIPDFCitation.capture(range, in: document, fingerprint: edition.file.fingerprint,
                                                              pageIDs: pageIDs)?.citation, target.matches(excerpt.quote)
                else { continue }
                matches.append(.init(target: target, context: hit.excerpt))
                if matches.count > maximumMatches { return matches }
            }
            let lines = recognized[pageIDs[index], default: []]
            if hits.isEmpty, !lines.isEmpty {
                matches += ocrMatches(lines, on: page, at: index, query: query, excerpt: excerpt,
                                      document: document, fingerprint: edition.file.fingerprint, pageIDs: pageIDs)
                if matches.count > maximumMatches { return matches }
            }
        }
        return matches
    }

    private static func ocrMatches(_ lines: [ReaderPDFRecognizedLine], on page: PDFPage, at index: Int, query: String,
                                   excerpt: Query, document: PDFDocument, fingerprint: String,
                                   pageIDs: [String]) -> [Match] {
        let geometry = ReaderPDFOCRSelection.Page(rotation: page.rotation, bounds: page.bounds(for: .cropBox),
                                                  lines: lines, complete: true)
        var matches: [Match] = []
        for paragraph in ReaderPDFTranslation.recognitionParagraphs(lines, rotation: page.rotation) {
            var offsets: [Range<Int>] = []
            var offset = 0
            for line in paragraph {
                let end = offset + line.text.utf16.count
                offsets.append(offset..<end)
                offset = end + 1
            }
            let text = paragraph.map(\.text).joined(separator: " ")
            for hit in exactHits(text, query: query, excerpt: excerpt, unit: index) {
                guard let first = offsets.firstIndex(where: { $0.contains(hit.range.location) }),
                      let last = offsets.firstIndex(where: { $0.contains(NSMaxRange(hit.range) - 1) }) else { continue }
                let start = ReaderPDFOCRSelection.Endpoint(page: index, line: paragraph[first].id,
                                                           offset: hit.range.location - offsets[first].lowerBound)
                let end = ReaderPDFOCRSelection.Endpoint(page: index, line: paragraph[last].id,
                                                         offset: NSMaxRange(hit.range) - offsets[last].lowerBound)
                guard let selection = ReaderPDFOCRSelection(from: start, to: end, pages: [index: geometry]),
                      let target = ReaderAIPDFCitation.captureOCR(selection, in: document, fingerprint: fingerprint,
                                                                 pageIDs: pageIDs)?.citation, target.matches(excerpt.quote)
                else { continue }
                matches.append(.init(target: target, context: hit.excerpt))
                if matches.count > maximumMatches { return matches }
            }
        }
        return matches
    }

    private static func reflowMatches(_ excerpt: Query, in edition: ReaderCitedBookEdition,
                                      at file: URL) throws -> [Match] {
        let format: ReaderFormat = edition.revisionID == nil ? edition.book.format : .epub
        let package = try ReaderEPUBPackage.openReflow(file: file, format: format)
        let query = ReaderSearchText.normalize(excerpt.quote)
        var matches: [Match] = []
        for (index, item) in package.spine.enumerated() {
            try Task.checkCancellation()
            let chapter: ReaderEPUBChapter
            do { chapter = try package.chapter(at: index) }
            catch is CancellationError { throw CancellationError() }
            catch { continue }
            for hit in exactHits(chapter.text.string, query: query, excerpt: excerpt, unit: index) {
                let range = hit.range.location..<NSMaxRange(hit.range)
                guard let location = ReaderEPUBAnchor.location(in: chapter, range: range, revision: edition.file.fingerprint,
                                                              spineID: item.resource.id, sectionCount: package.spine.count)
                else { continue }
                let target = ReaderAICitationTarget(label: String(appLocalized: "Section \(index + 1)"),
                                                   anchor: .reflow(location), text: excerpt.quote)
                guard target.isValid, target.reflowRange(in: chapter, revision: edition.file.fingerprint,
                                                        requiringExactAnchor: true, spineID: item.resource.id) == range
                else { continue }
                matches.append(.init(target: target, context: hit.excerpt))
                if matches.count > maximumMatches { return matches }
            }
        }
        return matches
    }

    private static func exactHits(_ text: String, query: String, excerpt: Query,
                                  unit: Int) -> [ReaderSearchHit] {
        ReaderSearchText.hits(in: text, normalizedQuery: query, unit: unit, passage: 0, limit: maximumMatches + 1) {
            excerpt.target.matches($0.match)
        }
    }
}
