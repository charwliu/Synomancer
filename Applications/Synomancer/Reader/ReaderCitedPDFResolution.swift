import CryptoKit
import Foundation
import PDFCore
import SwiftText

extension ReaderCitedPDF {
    @concurrent static func open(file: URL, fingerprint: String, pages: [String]?,
                                 target: ReaderAICitationTarget) async throws -> Self {
        let source = try ReaderCitedPDFSource(file: file, fingerprint: fingerprint, pages: pages)
        let passage = try source.resolve(target)
        let reader = source.reader
        var sizes = [CGSize]()
        for n in 1...reader.count {
            try Task.checkCancellation()
            sizes.append(try reader.geometry(n).size)
        }
        return Self(data: source.data, sizes: sizes, page: passage.page,
                    focus: passage.focus, highlights: passage.highlights)
    }

    /// Older selection copying collapsed repeated characters sharing a
    /// single glyph. It also joined raised note numbers to following CJK text.
    /// Apply those rules solely to the digest input, never to page text or quads.
    private static func legacySelection(_ fragment: PDFTextFragment, on page: PDFReadingPage) -> String? {
        let bytes = Array(fragment.text.utf8)
        var value = ""
        var cursor = 0
        for cluster in page.clusters where cluster.utf8.overlaps(fragment.utf8) {
            let lower = cluster.utf8.lowerBound - fragment.utf8.lowerBound
            let upper = cluster.utf8.upperBound - fragment.utf8.lowerBound
            guard lower >= cursor, upper <= bytes.count else { return nil }
            let token = String(decoding: bytes[lower..<upper], as: UTF8.self)
            let gap = String(decoding: bytes[cursor..<lower], as: UTF8.self)
            if !(gap == " " && !value.isEmpty && value.utf8.count <= 4 && value.allSatisfy(\.isNumber)
                 && token.first.map(ReaderTranslationText.isCJK) == true) {
                value += gap
            }
            if cluster.quads.count == 1, token.utf8.count > 1 {
                var previous: Character?
                for character in token {
                    if character != previous { value.append(character) }
                    previous = character
                }
            } else {
                value += token
            }
            cursor = upper
        }
        value += String(decoding: bytes[cursor...], as: UTF8.self)
        return value == fragment.text ? nil : value
    }

    /// Existing single-range citations can use a different inferred word gap
    /// or content order. Never relocate to another page or a repeated phrase.
    static func resolveRange(_ range: Range<Int>, on page: PDFReadingPage, target: ReaderAICitationTarget)
        throws -> (fragments: [PDFTextFragment], text: String) {
        let unavailable = ReaderAINoteCitationError.passageUnavailable
        if let direct = try? page.passage(utf16: [range]), let fragment = direct.first {
            let value = fragment.text
            if target.matches(value) { return (direct, value) }
            if let legacy = legacySelection(fragment, on: page), target.matches(legacy) {
                return (direct, legacy)
            }
            if let segmented = try? PDFTextSegmenter(passages: [value], hasOCR: false).text(),
               target.matches(segmented) { return (direct, segmented) }
        }
        try Task.checkCancellation()
        guard (4...512).contains(range.count), page.text.utf16.count <= 64_000 else { throw unavailable }
        let source = page.text as NSString
        // Only retry overlap handling where a single glyph actually spans
        // several characters. Avoid rescanning all glyphs for each offset.
        let bytes = Array(page.text.utf8)
        var joined = IndexSet()
        for cluster in page.clusters where cluster.quads.count == 1 && cluster.utf8.count > 1 {
            let token = String(decoding: bytes[cluster.utf8], as: UTF8.self)
            guard token.count > 1 else { continue }
            let index = page.text.utf8.index(page.text.startIndex, offsetBy: cluster.utf8.lowerBound)
            let start = index.utf16Offset(in: page.text)
            joined.insert(integersIn: start..<(start + token.utf16.count))
        }
        var match: (Range<Int>, String)?
        for legacy in [false, true] {
            // Project the separator before a dotted leader and the line break
            // after a stand-alone footnote number back to the older offsets.
            var removed = IndexSet()
            if legacy {
                let pattern = #"(?<=[^\s.]) (?=\.(?: \.)+)|(?m)(?<=^\d)\n(?=\S)"#
                let regex = try NSRegularExpression(pattern: pattern)
                for gap in regex.matches(in: page.text, range: NSRange(location: 0, length: source.length)) {
                    removed.insert(gap.range.location)
                }
                if removed.isEmpty { continue }
            }
            var offsets = (0..<source.length).filter { !removed.contains($0) }
            let projected = legacy ? String(decoding: offsets.map { source.character(at: $0) }, as: UTF16.self) : page.text
            let text = projected as NSString
            offsets.append(source.length)
            let lower = max(0, range.lowerBound - 256)
            let upper = min(text.length - range.count, range.lowerBound + 256)
            guard lower <= upper else { continue }
            for start in lower...upper {
                if start % 32 == 0 { try Task.checkCancellation() }
                let span = NSRange(location: start, length: range.count)
                guard let indices = Range(span, in: projected) else { continue }
                let value = String(projected[indices])
                let verified: String
                if target.matches(value) {
                    verified = value
                } else if !legacy, joined.intersects(integersIn: start..<NSMaxRange(span)),
                          let fragment = try? page.passage(utf16: [start..<NSMaxRange(span)]).first,
                          let folded = legacySelection(fragment, on: page), target.matches(folded) {
                    verified = folded
                } else { continue }
                let normalized = EBookAnchor.normalize(value)
                guard !normalized.isEmpty else { throw unavailable }
                let whole = EBookAnchor.normalize(projected)
                guard let first = whole.range(of: normalized),
                      first == whole.range(of: normalized, options: .backwards) else { throw unavailable }
                var left = start, right = NSMaxRange(span)
                while left < right, let unit = UnicodeScalar(text.character(at: left)), unit.properties.isWhitespace { left += 1 }
                while right > left, let unit = UnicodeScalar(text.character(at: right - 1)), unit.properties.isWhitespace { right -= 1 }
                guard left < right else { throw unavailable }
                let original = offsets[left]..<(offsets[right - 1] + 1)
                if let match, original != match.0 { throw unavailable }
                match = (original, verified)
            }
        }
        guard let (original, value) = match else { throw unavailable }
        return (try page.passage(utf16: [original]), value)
    }
}

/// Verification and extraction always operate on the same immutable file snapshot.
struct ReaderCitedPDFSource {
    let data: Data
    let reader: PDFReadingSnapshot
    let fingerprint: String
    let ids: [String]

    struct Passage {
        let page: Int
        let focus: CGRect?
        let highlights: [Int: [[CGPoint]]]
        let text: String?
    }

    init(file: URL, edition: ReaderCitedBookEdition) throws {
        let pages: [String]?
        if case .pdf(let revision) = edition.content { pages = revision.pages }
        else { pages = nil }
        try self.init(file: file, fingerprint: edition.file.fingerprint, pages: pages, expectedBytes: edition.file.bytes)
    }

    init(file: URL, fingerprint: String, pages: [String]?, expectedBytes: Int64? = nil) throws {
        try self.init(data: Data(contentsOf: file), fingerprint: fingerprint, pages: pages, expectedBytes: expectedBytes)
    }

    init(data: Data, fingerprint: String, pages: [String]?, expectedBytes: Int64? = nil) throws {
        try Task.checkCancellation()
        guard expectedBytes == nil || expectedBytes == Int64(data.count),
              SHA256.hash(data: data).map({ String(format: "%02x", $0) }).joined() == fingerprint else {
            throw ReaderAINoteCitationError.invalidFile
        }
        let reader: PDFReadingSnapshot
        do { reader = try PDFReadingSnapshot(data: data) }
        catch is PDFOpenError { throw ReaderAINoteCitationError.protectedPDF }
        catch { throw ReaderAINoteCitationError.invalidFile }
        guard reader.count <= 100_000 else { throw ReaderAINoteCitationError.invalidFile }
        let ids = pages ?? ReaderPDFAnchor.originalPages(count: reader.count)
        guard ids.count == reader.count, Set(ids).count == reader.count else {
            throw ReaderAINoteCitationError.invalidFile
        }
        self.data = data
        self.reader = reader
        self.fingerprint = fingerprint
        self.ids = ids
    }

    /// Create a citation only if its stored range resolves to visible geometry
    /// in the same immutable edition. Ranges are UTF-16, not glyph indices.
    private func nativePassage(on page: PDFReadingPage, range: Range<Int>) throws -> ReaderAITextPassage? {
        let index = page.number - 1
        guard ids.indices.contains(index), let indices = Range(NSRange(range), in: page.text) else { return nil }
        let text = String(page.text[indices])
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !text.contains("\u{fffd}") else { return nil }
        let label = String(appLocalized: "Page \(page.number)")
        let entry = ReaderAIPDFPageRanges(pageID: ids[index], ranges: [range])
        let target = ReaderAICitationTarget(label: label, anchor: .pdf(fingerprint: fingerprint, pages: [entry]), text: text)
        do {
            guard try resolve(target).text == text else { return nil }
            return ReaderAITextPassage(text: text, citation: target)
        } catch is CancellationError { throw CancellationError() }
        catch { return nil }
    }

    /// Check exact source offsets again when a stored search result becomes a citation.
    func indexedPassage(_ hit: ReaderSearchHit, context: Bool) throws -> ReaderAITextPassage? {
        guard ids.indices.contains(hit.unit), !reader.isEncrypted, reader.allowsCopying else { return nil }
        let page = try reader.text(hit.unit + 1)
        let source = page.text as NSString
        let limit = ReaderAIBookSearch.passageCharacters
        var ranges = [Range<Int>]()
        let text: String
        if hit.pdfFragments.isEmpty {
            guard hit.passage == 0, hit.range.location >= 0, hit.range.location < source.length,
                  hit.range.length > 0, hit.range.length <= source.length - hit.range.location,
                  source.substring(with: hit.range).utf8.elementsEqual(hit.match.utf8) else { return nil }
            var range = hit.range.location..<NSMaxRange(hit.range)
            if context {
                guard let expanded = ReaderAICurrentText.boundedRange(in: source, within: 0..<source.length,
                    at: range.lowerBound, limit: limit), expanded.upperBound >= range.upperBound else { return nil }
                range = expanded
            }
            if hit.normalizedMatch == nil { return try nativePassage(on: page, range: range) }
            // Keep every source character except the measured layout gaps.
            // Store the surviving ranges so reopening requires no layout heuristics.
            let raw = try ReaderPDFNativeSearch.passages(on: page, geometry: reader.geometry(page.number)).first
            var cursor = range.lowerBound
            for gap in raw?.layoutRemovals ?? [] where gap.overlaps(range) {
                if cursor < gap.lowerBound { ranges.append(cursor..<gap.lowerBound) }
                cursor = max(cursor, gap.upperBound)
            }
            if cursor < range.upperBound { ranges.append(cursor..<range.upperBound) }
            guard (1...128).contains(ranges.count) else { return nil }
            text = try page.passage(utf16: ranges).map(\.text).joined()
        } else {
            ranges = hit.pdfFragments.map(\.range)
            let fragments = try page.passage(utf16: ranges)
            guard fragments.count == hit.pdfFragments.count, let first = fragments.first,
                  zip(fragments, hit.pdfFragments).allSatisfy({ $0.text.utf8.elementsEqual($1.text.utf8) }) else { return nil }
            text = fragments.dropFirst().reduce(into: first.text) { ReaderTranslationText.append($1.text, to: &$0) }
        }
        guard !text.isEmpty, !text.contains("\u{fffd}"), !context || text.count <= limit,
              ReaderSearchText.normalize(text).contains(hit.normalizedMatch ?? ReaderSearchText.normalize(hit.match))
        else { return nil }
        let entry = ReaderAIPDFPageRanges(pageID: ids[hit.unit], ranges: ranges)
        let target = ReaderAICitationTarget(label: String(appLocalized: "Page \(page.number)"),
            anchor: .pdf(fingerprint: fingerprint, pages: [entry]), text: text)
        guard try resolve(target).text == text else { return nil }
        return ReaderAITextPassage(text: text, citation: target)
    }

    func currentText(at index: Int) throws -> ReaderAICurrentText? {
        guard ids.indices.contains(index), !reader.isEncrypted, reader.allowsCopying else { return nil }
        let page = try reader.text(index + 1)
        let prefix = page.text.prefix(ReaderAICurrentText.maximumCharacters)
        guard let passage = try nativePassage(on: page, range: 0..<prefix.utf16.count),
              let label = passage.citation?.label else { return nil }
        return .init(label: label, isPartial: prefix.endIndex != page.text.endIndex, passage: passage)
    }

    private func summaryParagraphs(on page: PDFReadingPage, geometry: PageGeometry) throws -> [[ReaderPDFTranslation.Line]]? {
        let number = page.number
        let neighbors = Array(max(1, number - 2)...min(ids.count, number + 2))
        var linesByPage: [Int: [ReaderPDFTranslation.Line]] = [:]
        var frames: [Int: CGRect] = [:]
        for neighbor in neighbors {
            try Task.checkCancellation()
            let candidates = neighbor == number ? page : try? reader.text(neighbor)
            let bounds = neighbor == number ? geometry : try? reader.geometry(neighbor)
            guard let candidates, let bounds, let lines = try? candidates.lines(geometry: bounds) else { continue }
            frames[neighbor] = CGRect(origin: .zero, size: bounds.size)
            linesByPage[neighbor] = lines.map {
                .init(text: $0.text, page: neighbor, bounds: $0.bounds.applying(bounds.userToPage), sourceRange: $0.range)
            }
        }
        try Task.checkCancellation()
        guard let lines = linesByPage[number], !lines.isEmpty else { return nil }
        let margins = ReaderPDFTranslation.repeatedMargins(on: neighbors, page: { frames[$0] }, lines: { linesByPage[$0] ?? [] })
        return ReaderPDFTranslation.readingParagraphs(lines.filter { !ReaderPDFTranslation.isRunningMatter($0, margins: margins) })
    }

    private func summaryPackets(_ paragraphs: [[ReaderPDFTranslation.Line]], on page: PDFReadingPage, headings: [String])
        throws -> (passages: [ReaderAITextPassage], formatted: [String], complete: Bool) {
        var passages: [ReaderAITextPassage] = []
        var formatted: [String] = []
        var ranges: [Range<Int>] = []
        var text = ""
        var followsHeading = false
        var complete = true
        let source = page.text as NSString

        func finish() throws {
            guard !ranges.isEmpty else { return }
            defer {
                ranges.removeAll(keepingCapacity: true)
                text = ""
                followsHeading = false
            }
            let original = ranges.map { source.substring(with: NSRange($0)) }.joined(separator: "\n")
            let entry = ReaderAIPDFPageRanges(pageID: ids[page.number - 1], ranges: ranges)
            let target = ReaderAICitationTarget(label: String(appLocalized: "Page \(page.number)"),
                anchor: .pdf(fingerprint: fingerprint, pages: [entry]), text: original)
            do {
                guard try resolve(target).text == original else { complete = false; return }
                passages.append(.init(text: original, citation: target))
                formatted.append(text)
            } catch is CancellationError { throw CancellationError() }
            catch { complete = false }
        }

        for paragraph in paragraphs {
            for (index, line) in paragraph.enumerated() {
                try Task.checkCancellation()
                guard let range = line.sourceRange, !range.isEmpty, range.lowerBound >= 0, range.upperBound <= source.length else {
                    complete = false
                    continue
                }
                // Citations store ascending offsets. A jump between interleaved columns starts a new packet.
                if let last = ranges.last, last.upperBound > range.lowerBound || ranges.count == 128
                    || text.utf16.count + line.text.utf16.count + 2 > ReaderAIBookSummary.passageUnits {
                    try finish()
                }
                ranges.append(range)
                let heading = ReaderAIBookSummary.markdownHeading(for: line.text, matching: headings)
                if text.isEmpty { text = heading ?? line.text }
                else if index == 0 || heading != nil || followsHeading { text += "\n\n" + (heading ?? line.text) }
                else { ReaderTranslationText.append(line.text, to: &text) }
                followsHeading = heading != nil
            }
        }
        try finish()
        return (passages, formatted, complete)
    }

    func summaryContents(at index: Int, recognized: [ReaderPDFRecognizedLine],
                         completedOCR: Bool, headings: [String] = []) throws -> ReaderAIBookSummary.Contents {
        try Task.checkCancellation()
        guard ids.indices.contains(index), !reader.isEncrypted, reader.allowsCopying else { return .missing }
        let geometry = try reader.geometry(index + 1)
        var passages = [ReaderAITextPassage]()
        var formatted = [String]()
        var nativeComplete = true
        do {
            let page = try reader.text(index + 1)
            if let paragraphs = try summaryParagraphs(on: page, geometry: geometry) {
                (passages, formatted, nativeComplete) = try summaryPackets(paragraphs, on: page, headings: headings)
            } else {
                let raw = page.text as NSString
                for range in ReaderAIBookSummary.partitions(in: raw) {
                    try Task.checkCancellation()
                    if raw.substring(with: NSRange(range)).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { continue }
                    if let passage = try nativePassage(on: page, range: range) { passages.append(passage) }
                    else { nativeComplete = false }
                }
                formatted = passages.map(\.text)
            }
        } catch is PDFUnsupported {
            // OCR can still be useful but cannot establish complete native coverage.
            nativeComplete = false
        }
        let ocr = ReaderAIPDFCitation.recognizedPassages(recognized, crop: geometry.userBounds,
                                                        rotation: geometry.rotation, pageID: ids[index])
        let ocrPassages = ocr.compactMap {
            ReaderAIPDFCitation.recognizedText([$0], crop: geometry.userBounds, index: index,
                                              fingerprint: fingerprint, pageIDs: ids)
        }
        let complete = nativeComplete && ((completedOCR && ocrPassages.count == ocr.count)
                                       || (!passages.isEmpty && ocr.isEmpty))
        passages += ocrPassages
        formatted += ocrPassages.map(\.text)
        if complete { return .init(coverage: .complete, passages: passages, formattedPassages: formatted) }
        return passages.isEmpty ? .missing : .init(coverage: .partial, passages: passages, formattedPassages: formatted)
    }

    func resolve(_ target: ReaderAICitationTarget) throws -> Passage {
        try Task.checkCancellation()
        do { return try resolveGeometry(target, verifiedSelection: nil) }
        catch ReaderAINoteCitationError.passageUnavailable {
            // Older excerpts can be in structure-tree or column order. Rebuild
            // only their exact ranges, never search another page for a match.
            try Task.checkCancellation()
            guard target.isValid, case .pdf(let version, _) = target.anchor, version == fingerprint,
                  !reader.isEncrypted, reader.allowsCopying,
                  let text = ReaderAIPDFCitation.verifiedSelectionText(target, data: data, fingerprint: fingerprint,
                                                                      pageIDs: ids) else {
                throw ReaderAINoteCitationError.passageUnavailable
            }
            return try resolveGeometry(target, verifiedSelection: text)
        }
    }

    private func resolveGeometry(_ target: ReaderAICitationTarget, verifiedSelection: String?) throws -> Passage {
        var text: String?
        let unavailable = ReaderAINoteCitationError.passageUnavailable
        guard target.isValid else { throw unavailable }
        let positionOnly = if case .pdfPosition = target.anchor { true } else { false }
        if !positionOnly && (reader.isEncrypted || !reader.allowsCopying) {
            throw ReaderAINoteCitationError.protectedPDF
        }
        var first: Int?
        var previous = 0
        var focus: CGRect?
        var highlights = [Int: [[CGPoint]]]()
        func page(_ id: String) throws -> Int {
            guard let index = ids.firstIndex(of: id), index + 1 > previous else { throw unavailable }
            previous = index + 1
            if first == nil { first = previous }
            return previous
        }
        func mapped(_ rect: CGRect, _ geometry: PageGeometry) throws -> CGRect {
            let result = rect.applying(geometry.userToPage)
            let crop = CGRect(origin: .zero, size: geometry.size)
            guard !result.isEmpty, crop.insetBy(dx: -0.0001, dy: -0.0001).contains(result) else { throw unavailable }
            return crop.intersection(result)
        }
        switch target.anchor {
        case .pdfPosition(let version, let id, let rect):
            guard version == fingerprint else { throw unavailable }
            let n = try page(id)
            if let rect { focus = try mapped(rect, reader.geometry(n)) }
        case .pdfOCR(let version, _, _):
            guard version == fingerprint, let entries = target.ocrPages else { throw unavailable }
            for entry in entries {
                let n = try page(entry.pageID)
                let geometry = try reader.geometry(n)
                for rect in entry.regions {
                    let r = try mapped(rect, geometry)
                    if focus == nil { focus = r }
                    highlights[n, default: []].append([
                        CGPoint(x: r.minX, y: r.minY), CGPoint(x: r.maxX, y: r.minY),
                        CGPoint(x: r.maxX, y: r.maxY), CGPoint(x: r.minX, y: r.maxY)
                    ])
                }
            }
        case .pdf(let version, let entries):
            guard version == fingerprint else { throw unavailable }
            var pieces = [String]()
            var budget = 100_000
            for entry in entries {
                let n = try page(entry.pageID)
                let fragments: [PDFTextFragment]
                do {
                    let page = try reader.text(n)
                    if verifiedSelection == nil, entries.count == 1, entry.ranges.count == 1, let range = entry.ranges.first {
                        let resolved = try ReaderCitedPDF.resolveRange(range, on: page, target: target)
                        fragments = resolved.fragments
                        pieces.append(resolved.text)
                    } else {
                        fragments = try page.passage(utf16: entry.ranges)
                        pieces += fragments.map(\.text)
                    }
                }
                catch is CancellationError { throw CancellationError() }
                catch { throw unavailable }
                let bounds = CGRect(origin: .zero, size: try reader.geometry(n).size)
                for fragment in fragments {
                    budget -= fragment.quads.count
                    guard budget >= 0 else { throw unavailable }
                    for quad in fragment.quads {
                        let points = quad.points
                        let rect = points.reduce(CGRect.null) { $0.union(CGRect(origin: $1, size: .zero)) }
                            .intersection(bounds)
                        guard !rect.isEmpty else { continue }
                        if focus == nil { focus = rect }
                        highlights[n, default: []].append(points)
                    }
                }
                guard highlights[n] != nil else { throw unavailable }
            }
            let segmented = try? PDFTextSegmenter(passages: pieces, hasOCR: false).text()
            let joined = pieces.joined(separator: "\n")
            if let verifiedSelection { text = verifiedSelection }
            else if target.matches(joined) { text = joined }
            else if let segmented, target.matches(segmented) { text = segmented }
            else if entries.count == 1, target.matches(pieces.joined()) { text = pieces.joined() }
            else if entries.count == 1 || entries.allSatisfy({ $0.ranges.count == 1 }), let first = pieces.first {
                let continuous = pieces.dropFirst().reduce(into: first) { ReaderTranslationText.append($1, to: &$0) }
                guard target.matches(continuous) else { throw unavailable }
                text = continuous
            } else { throw unavailable }
        default: throw unavailable
        }
        guard let first else { throw unavailable }
        return Passage(page: first, focus: focus, highlights: highlights, text: text)
    }
}

extension ReaderLibrary {
    /// Quotes belong to the immutable edition. Never use a physical page index
    /// after a move, or attach newly edited text to the original book.
    func independentPDFExcerpt(book: ReaderBook, original: URL, live: PDFReadingDocument,
                               selection: [PDFTextFragment], sourcePages: [Int]) async throws -> ReaderNoteExcerptDraft {
        let invalid = ReaderNoteError.invalidExcerpt
        guard !live.isEncrypted, live.allowsCopying,
              (1...ReaderAICitationTarget.maximumPDFPages).contains(selection.count),
              selection.count == sourcePages.count,
              Set(sourcePages).count == sourcePages.count,
              selection.reduce(0, { $0 + $1.text.utf8.count }) + selection.count - 1 <= 32_768 else { throw invalid }
        var liveText = [String]()
        for fragment in selection {
            try Task.checkCancellation()
            liveText.append(try await live.text(fragment.page).text)
        }
        let (data, prefix) = try independentPDFEdition(book: book, original: original)
        guard let prefix else { throw invalid }
        let revision = try book.pdfRevisionID.map { id in
            guard let value = try pdfRevision(id, for: book.id) else { throw ReaderFailure.pdfRevisionChanged }
            return value
        }
        let source = try ReaderCitedPDFSource(data: data.prefix(prefix), fingerprint: revision?.file.fingerprint ?? book.id,
                                              pages: revision?.pages)
        guard !source.reader.isEncrypted, source.reader.allowsCopying else { throw invalid }
        var entries = [ReaderAIPDFPageRanges]()
        for (i, fragment) in selection.enumerated() {
            try Task.checkCancellation()
            let number = sourcePages[i]
            guard (1...source.reader.count).contains(number), !fragment.text.contains("\u{fffd}") else { throw invalid }
            let page = try source.reader.text(number)
            let bytes = page.text.utf8
            guard bytes.elementsEqual(liveText[i].utf8), fragment.utf8.lowerBound >= 0,
                  fragment.utf8.upperBound <= bytes.count else { throw invalid }
            let lower = bytes.index(bytes.startIndex, offsetBy: fragment.utf8.lowerBound)
            let upper = bytes.index(bytes.startIndex, offsetBy: fragment.utf8.upperBound)
            guard let start = String.Index(lower, within: page.text), let end = String.Index(upper, within: page.text),
                  bytes[lower..<upper].elementsEqual(fragment.text.utf8) else { throw invalid }
            let range = start.utf16Offset(in: page.text)..<end.utf16Offset(in: page.text)
            entries.append(.init(pageID: source.ids[number - 1], ranges: [range]))
        }
        let text = selection.map(\.text).joined(separator: "\n")
        let label = String(appLocalized: "Page \(sourcePages[0])")
        let target = ReaderAICitationTarget(label: label, anchor: .pdf(fingerprint: source.fingerprint, pages: entries), text: text)
        let draft = ReaderNoteExcerptDraft(book: book, revision: book.pdfRevisionID, target: target, quote: text)
        guard draft.isValid, try source.resolve(target).text?.utf8.elementsEqual(text.utf8) == true else { throw invalid }
        return draft
    }
}
