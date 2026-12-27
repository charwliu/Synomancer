import Foundation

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
        if edition.book.format == .pdf {
            let source = try ReaderCitedPDFSource(file: file, edition: edition)
            do {
                let passage = try source.resolve(target)
                if let text = passage.text { return text }
                return try originalOCRText(for: target, source: source, recognized: recognized)
            } catch ReaderAINoteCitationError.passageUnavailable { return nil }
        }
        try await ReaderLibrary.verifyCitedBookFile(file, identity: edition.file)
        let format: ReaderFormat = edition.revisionID == nil ? edition.book.format : .epub
        let package = try EPUBPackage.openReflow(file: file, format: format)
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

    private static func ocrPage(_ index: Int, source: ReaderCitedPDFSource,
                                recognized: [String: [ReaderPDFRecognizedLine]]) throws -> ReaderPDFOCRSelection.Page? {
        let id = source.ids[index]
        guard let lines = recognized[id], lines.allSatisfy({ $0.pageID == id }) else { return nil }
        let geometry = try source.reader.geometry(index + 1)
        return .init(rotation: geometry.rotation, bounds: geometry.userBounds, lines: lines, complete: true)
    }

    private static func originalOCRText(for target: ReaderAICitationTarget, source: ReaderCitedPDFSource,
                                        recognized: [String: [ReaderPDFRecognizedLine]]) throws -> String? {
        guard let matches = target.ocrPages, let first = matches.first, let last = matches.last,
              let firstRegion = first.regions.first, let lastRegion = last.regions.last,
              let firstIndex = source.ids.firstIndex(of: first.pageID),
              let lastIndex = source.ids.firstIndex(of: last.pageID), firstIndex <= lastIndex else { return nil }
        var pages = [Int: ReaderPDFOCRSelection.Page]()
        for index in firstIndex...lastIndex {
            try Task.checkCancellation()
            guard let page = try ocrPage(index, source: source, recognized: recognized) else { return nil }
            pages[index] = page
        }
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
              let selection = ReaderPDFOCRSelection(from: start, to: end, pages: pages),
              selection.citation(fingerprint: source.fingerprint, pageIDs: source.ids)?.ocrPages == matches
        else { return nil }
        if target.matches(selection.text) { return selection.text }
        let extracted = selection.extractedText
        return target.matches(extracted) ? extracted : nil
    }

    @concurrent
    static func find(_ excerpt: Query, in edition: ReaderCitedBookEdition, at file: URL,
                     recognized: [String: [ReaderPDFRecognizedLine]]) async throws -> [Match] {
        try Task.checkCancellation()
        if edition.book.format == .pdf {
            return try pdfMatches(excerpt, source: ReaderCitedPDFSource(file: file, edition: edition), recognized: recognized)
        }
        try await ReaderLibrary.verifyCitedBookFile(file, identity: edition.file)
        return try reflowMatches(excerpt, in: edition, at: file)
    }

    /// Keep only the tail that can participate in a match ending on the next page.
    private struct Window {
        struct Span {
            let page: Int
            let line: UUID?
            var range: Range<Int>
            var offset: Int = 0
        }

        var text = ""
        var spans = [Span]()

        mutating func append(_ value: String, page: Int, quote: String, line: UUID? = nil) {
            guard !value.isEmpty else { return }
            if let end = text.last, let start = value.first {
                // A page boundary inside CJK prose need not introduce a space.
                let continuous = (ReaderTranslationText.isCJK(end) || ReaderTranslationText.isCJK(start))
                    && quote.contains(String([end, start]))
                if !continuous { text += "\n" }
            }
            let start = text.utf16.count
            text += value
            spans.append(Span(page: page, line: line, range: start..<text.utf16.count))
        }

        mutating func trim(after page: Int, budget: Int) {
            let earliest = page + 2 - ReaderAICitationTarget.maximumPDFPages
            guard let first = spans.first(where: { $0.page >= earliest }) else { self = Window(); return }
            let string = text as NSString
            let cut = max(first.range.lowerBound, string.length - budget)
            guard cut > 0 else { return }
            let base = string.rangeOfComposedCharacterSequence(at: cut).location
            text = string.substring(from: base)
            spans = spans.compactMap { span in
                guard span.range.upperBound > base else { return nil }
                var result = span
                result.offset += max(0, base - span.range.lowerBound)
                result.range = max(0, span.range.lowerBound - base)..<(span.range.upperBound - base)
                return result
            }
        }

        func hits(page: Int, query: String, excerpt: Query) -> [ReaderSearchHit] {
            guard let start = spans.first(where: { $0.page == page })?.range.lowerBound else { return [] }
            return ReaderSearchText.hits(in: text, normalizedQuery: query, unit: page, passage: 0,
                                         limit: maximumMatches + 1) {
                NSMaxRange($0.range) > start && excerpt.target.matches($0.match)
            }
        }
    }

    private static func pdfMatches(_ excerpt: Query, source: ReaderCitedPDFSource,
                                   recognized: [String: [ReaderPDFRecognizedLine]]) throws -> [Match] {
        let pageIDs = source.ids
        if case .pdfPosition(let fingerprint, let pageID, let rect) = excerpt.target.anchor {
            guard let index = pageIDs.firstIndex(of: pageID) else { return [] }
            let target = ReaderAICitationTarget(label: String(appLocalized: "Page \(index + 1)"),
                                               anchor: .pdfPosition(fingerprint: source.fingerprint, pageID: pageID,
                                                                    rect: fingerprint == source.fingerprint ? rect : nil),
                                               text: "")
            do { _ = try source.resolve(target) }
            catch ReaderAINoteCitationError.passageUnavailable { return [] }
            return [.init(target: target, context: "")]
        }
        guard !source.reader.isEncrypted, source.reader.allowsCopying else { throw ReaderAINoteCitationError.protectedPDF }
        let query = ReaderSearchText.normalize(excerpt.quote)
        guard !query.isEmpty else { return [] }
        let budget = excerpt.quote.utf16.count * 2 + 64
        var matches: [Match] = []
        var native = Window()
        var scanned = Window()
        var layouts = [Int: ReaderPDFOCRSelection.Page]()
        for index in pageIDs.indices {
            try Task.checkCancellation()
            native.append(try source.reader.text(index + 1).text, page: index, quote: excerpt.quote)
            let before = matches.count
            for hit in native.hits(page: index, query: query, excerpt: excerpt) {
                let range = hit.range.location..<NSMaxRange(hit.range)
                var entries = [ReaderAIPDFPageRanges]()
                var first = index
                for span in native.spans where span.range.overlaps(range) {
                    let part = span.range.clamped(to: range)
                    let start = span.offset + part.lowerBound - span.range.lowerBound
                    entries.append(.init(pageID: pageIDs[span.page], ranges: [start..<(start + part.count)]))
                    first = min(first, span.page)
                }
                let label = first == index ? String(appLocalized: "Page \(index + 1)")
                    : String(appLocalized: "Pages \(first + 1)–\(index + 1)")
                let target = ReaderAICitationTarget(label: label,
                    anchor: .pdf(fingerprint: source.fingerprint, pages: entries), text: excerpt.quote)
                do { _ = try source.resolve(target) }
                catch ReaderAINoteCitationError.passageUnavailable { continue }
                matches.append(.init(target: target, context: hit.excerpt))
                if matches.count > maximumMatches { return matches }
            }
            native.trim(after: index, budget: budget)
            guard let page = try ocrPage(index, source: source, recognized: recognized) else {
                scanned = Window()
                layouts.removeAll()
                continue
            }
            layouts[index] = page
            for paragraph in ReaderPDFTranslation.recognitionParagraphs(page.lines, rotation: page.rotation) {
                for line in paragraph {
                    scanned.append(line.text, page: index, quote: excerpt.quote, line: line.id)
                }
            }
            let hasNative = matches.count > before
            for hit in scanned.hits(page: index, query: query, excerpt: excerpt) {
                let lower = hit.range.location
                let upper = NSMaxRange(hit.range)
                guard let first = scanned.spans.first(where: { $0.range.contains(lower) }),
                      first.page != index || !hasNative,
                      let last = scanned.spans.last(where: { $0.range.contains(upper - 1) }),
                      let a = first.line, let b = last.line else { continue }
                let start = ReaderPDFOCRSelection.Endpoint(page: first.page, line: a,
                    offset: first.offset + lower - first.range.lowerBound)
                let end = ReaderPDFOCRSelection.Endpoint(page: index, line: b,
                    offset: last.offset + upper - last.range.lowerBound)
                guard let selection = ReaderPDFOCRSelection(from: start, to: end, pages: layouts),
                      let target = selection.citation(fingerprint: source.fingerprint, pageIDs: pageIDs),
                      target.matches(excerpt.quote) else { continue }
                do { _ = try source.resolve(target) }
                catch ReaderAINoteCitationError.passageUnavailable { continue }
                matches.append(.init(target: target, context: hit.excerpt))
                if matches.count > maximumMatches { return matches }
            }
            scanned.trim(after: index, budget: budget)
            layouts.removeValue(forKey: index + 1 - ReaderAICitationTarget.maximumPDFPages)
        }
        return matches
    }

    private static func reflowMatches(_ excerpt: Query, in edition: ReaderCitedBookEdition,
                                      at file: URL) throws -> [Match] {
        let format: ReaderFormat = edition.revisionID == nil ? edition.book.format : .epub
        let package = try EPUBPackage.openReflow(file: file, format: format)
        let query = ReaderSearchText.normalize(excerpt.quote)
        var matches: [Match] = []
        for (index, item) in package.spine.enumerated() {
            try Task.checkCancellation()
            let chapter: EBookChapter
            do { chapter = try package.chapter(at: index) }
            catch is CancellationError { throw CancellationError() }
            catch { continue }
            for hit in exactHits(chapter.text.string, query: query, excerpt: excerpt, unit: index) {
                let range = hit.range.location..<NSMaxRange(hit.range)
                guard let location = EBookAnchor.location(in: chapter, range: range, revision: edition.file.fingerprint,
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
