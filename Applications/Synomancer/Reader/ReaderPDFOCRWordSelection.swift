import Foundation

struct ReaderPDFOCRWordSelection: Sendable {
    let text: String
    let regions: [CGRect]
    let excerpts: [String]
    let startLineID: UUID
    let startOffset: Int
    let endLineID: UUID
    let endOffset: Int
    let hitLineID: UUID
    let hitOffset: Int?

    private struct Row {
        let line: ReaderPDFRecognizedLine
        let logical: Range<Int>
    }

    static func word(at point: CGPoint, in lines: [ReaderPDFRecognizedLine], rotation: Int) -> Self? {
        let hits = lines.flatMap { line in
            (line.glyphs ?? []).filter { $0.bounds.contains(point) }.map { (line: line, glyph: $0) }
        }
        guard let hit = hits.min(by: { distance($0.glyph.bounds, from: point) < distance($1.glyph.bounds, from: point) }),
              let paragraph = ReaderPDFTranslation.recognitionParagraphs(lines, rotation: rotation)
                  .first(where: { $0.contains { $0.id == hit.line.id } }) else { return nil }
        var text = ""
        var length = 0
        var rows: [Row] = []
        for line in paragraph {
            if !rows.isEmpty {
                text.append("\n")
                length += 1
            }
            let end = length + line.text.utf16.count
            rows.append(Row(line: line, logical: length..<end))
            text.append(line.text)
            length = end
        }
        guard let row = rows.first(where: { $0.line.id == hit.line.id }),
              !hit.glyph.range.isEmpty, hit.glyph.range.lowerBound >= 0, hit.glyph.range.upperBound <= row.logical.count,
              let word = ReaderWordSelection.word(in: text, paragraph: 0..<length,
                                                  at: row.logical.lowerBound + hit.glyph.range.lowerBound) else { return nil }
        var regions: [CGRect] = []
        var excerpts: [String] = []
        for row in rows where row.logical.overlaps(word) {
            let overlap = row.logical.clamped(to: word)
            let selected = (overlap.lowerBound - row.logical.lowerBound)..<(overlap.upperBound - row.logical.lowerBound)
            guard let bounds = bounds(of: selected, in: row.line) else { return nil }
            regions.append(bounds)
            excerpts.append((row.line.text as NSString).substring(with: NSRange(selected)))
        }
        let result = ReaderTranslationText.text(text, paragraphs: [word])
            .replacingOccurrences(of: "\u{200B}", with: "")
        guard !result.isEmpty, !regions.isEmpty,
              let first = rows.first(where: { $0.logical.contains(word.lowerBound) }),
              let last = rows.first(where: { $0.logical.contains(word.upperBound - 1) }) else { return nil }
        let hitText = hit.line.text as NSString
        let sharesBox = hit.line.glyphs?.contains { $0.bounds == hit.glyph.bounds && $0.range != hit.glyph.range } == true
        let hitOffset = sharesBox ? nil : hitText.rangeOfComposedCharacterSequence(at: hit.glyph.range.lowerBound).location
        return Self(text: result, regions: regions, excerpts: excerpts,
                    startLineID: first.line.id, startOffset: word.lowerBound - first.logical.lowerBound,
                    endLineID: last.line.id, endOffset: word.upperBound - last.logical.lowerBound,
                    hitLineID: hit.line.id, hitOffset: hitOffset)
    }

    static func bounds(of selection: Range<Int>, in line: ReaderPDFRecognizedLine) -> CGRect? {
        guard let glyphs = line.glyphs else { return nil }
        let selected = glyphs.filter { $0.range.overlaps(selection) }
        let boxes = selected.map(\.bounds)
        // Vision may assign one word box to several characters. A tap or highlight
        // inside it is only unambiguous if the whole box belongs to our selected word.
        guard !boxes.isEmpty, glyphs.allSatisfy({ glyph in
            !boxes.contains(glyph.bounds) || (selection.lowerBound <= glyph.range.lowerBound && glyph.range.upperBound <= selection.upperBound)
        }) else { return nil }
        let source = line.text as NSString
        var offset = selection.lowerBound
        while offset < selection.upperBound {
            let cluster = source.rangeOfComposedCharacterSequence(at: offset)
            let range = cluster.location..<NSMaxRange(cluster)
            let value = source.substring(with: cluster)
            let invisible = value == "\u{00AD}" || value == "\u{200B}" || value.allSatisfy(\.isWhitespace)
            guard invisible || selected.contains(where: { $0.range == range }) else { return nil }
            offset = range.upperBound
        }
        return boxes.reduce(CGRect.null) { $0.union($1) }
    }

    private static func distance(_ rect: CGRect, from point: CGPoint) -> CGFloat {
        hypot(point.x - rect.midX, point.y - rect.midY)
    }
}

struct ReaderPDFOCRSelection: Sendable {
    struct Endpoint: Equatable, Sendable {
        let page: Int
        let line: UUID
        let offset: Int
    }

    struct Fragment: Sendable {
        let page: Int
        let regions: [CGRect]
        let excerpts: [String]
    }

    struct Page {
        let rotation: Int
        let bounds: CGRect
        let lines: [ReaderPDFRecognizedLine]
        let complete: Bool

        func endpoint(on page: Int, at point: CGPoint, requiresGlyph: Bool) -> Endpoint? {
            guard let position = ReaderPDFTranslation.displayed(
                CGRect(x: point.x, y: point.y, width: 0.01, height: 0.01), rotation: rotation
            )?.origin else { return nil }
            let row = lines.filter { line in
                guard let glyphs = line.glyphs, !glyphs.isEmpty else { return false }
                return !requiresGlyph || glyphs.contains(where: { $0.bounds.contains(point) })
            }.min { distance(from: position, to: $0.bounds) < distance(from: position, to: $1.bounds) }
            guard let row else { return nil }
            let glyphs = (row.glyphs ?? []).compactMap { glyph -> (ReaderPDFRecognizedLine.Glyph, CGRect)? in
                guard !glyph.range.isEmpty, glyph.range.lowerBound >= 0, glyph.range.upperBound <= row.text.utf16.count,
                      let rect = ReaderPDFTranslation.displayed(glyph.bounds, rotation: rotation),
                      !requiresGlyph || glyph.bounds.contains(point) else { return nil }
                return (glyph, rect)
            }
            guard let (glyph, rect) = glyphs.min(by: {
                abs($0.1.midX - position.x) < abs($1.1.midX - position.x)
            }) else { return nil }
            let sharesBox = (row.glyphs ?? []).filter { $0.bounds == glyph.bounds }
            let forward = row.text.first(where: \.isLetter).map { !Self.rightToLeft($0) } ?? true
            let after = (position.x >= rect.midX) == forward
            let offsets = sharesBox.map { after ? $0.range.upperBound : $0.range.lowerBound }
            let offset = (after ? offsets.max() : offsets.min()) ?? glyph.range.lowerBound
            return Endpoint(page: page, line: row.id, offset: offset)
        }

        func caret(for endpoint: Endpoint, after: Bool) -> CGRect? {
            guard let row = lines.first(where: { $0.id == endpoint.line }), let glyphs = row.glyphs else { return nil }
            let glyph = after
                ? glyphs.last { $0.range.upperBound == endpoint.offset }
                : glyphs.first { $0.range.lowerBound == endpoint.offset }
            guard let glyph, let bounds = ReaderPDFTranslation.displayed(glyph.bounds, rotation: rotation) else { return nil }
            let forward = row.text.first(where: \.isLetter).map { !Self.rightToLeft($0) } ?? true
            let x = after == forward ? bounds.maxX : bounds.minX
            let first = Self.unrotate(CGPoint(x: x, y: bounds.minY), rotation: rotation)
            let last = Self.unrotate(CGPoint(x: x, y: bounds.maxY), rotation: rotation)
            return CGRect(x: min(first.x, last.x), y: min(first.y, last.y),
                          width: max(abs(first.x - last.x), 0.01), height: max(abs(first.y - last.y), 0.01))
        }

        private func distance(from point: CGPoint, to rect: CGRect) -> CGFloat {
            guard let row = ReaderPDFTranslation.displayed(rect, rotation: rotation) else { return .infinity }
            let dy = max(row.minY - point.y, 0, point.y - row.maxY)
            let dx = max(row.minX - point.x, 0, point.x - row.maxX)
            return hypot(dx, dy * 2)
        }

        private static func rightToLeft(_ character: Character) -> Bool {
            character.unicodeScalars.contains { (0x0590...0x08ff).contains($0.value) }
        }

        private static func unrotate(_ point: CGPoint, rotation: Int) -> CGPoint {
            switch ((rotation % 360) + 360) % 360 {
            case 90: CGPoint(x: point.y, y: point.x)
            case 180: CGPoint(x: -point.x, y: point.y)
            case 270: CGPoint(x: -point.y, y: -point.x)
            default: CGPoint(x: point.x, y: -point.y)
            }
        }
    }

    let start: Endpoint
    let end: Endpoint
    let wordHit: Endpoint?
    let text: String
    let fragments: [Fragment]

    var extractedText: String { ReaderPDFTranslation.segmentedText([text], hasOCR: true) }

    func text(on fragment: Fragment) -> String {
        if fragments.count == 1 { return text }
        return fragment.excerpts.reduce(into: "") { ReaderTranslationText.append($1, to: &$0) }
    }

    func contains(_ point: CGPoint, on page: Int) -> Bool {
        fragments.contains { $0.page == page && $0.regions.contains { $0.contains(point) } }
    }

    init(word: ReaderPDFOCRWordSelection, page: Int) {
        start = Endpoint(page: page, line: word.startLineID, offset: word.startOffset)
        end = Endpoint(page: page, line: word.endLineID, offset: word.endOffset)
        wordHit = word.hitOffset.map { Endpoint(page: page, line: word.hitLineID, offset: $0) }
        text = word.text
        fragments = [Fragment(page: page, regions: word.regions, excerpts: word.excerpts)]
    }

    init?(from anchor: Endpoint, to head: Endpoint, pages: [Int: Page]) {
        let indices = min(anchor.page, head.page)...max(anchor.page, head.page)
        let measured = indices.reduce(into: [Int: [ReaderPDFTranslation.Line]]()) { result, index in
            guard let page = pages[index], page.complete else { return }
            result[index] = ReaderPDFTranslation.recognitionLines(page.lines, page: index, rotation: page.rotation)
        }
        guard measured.count == indices.count else { return nil }
        let ordered = indices.flatMap { ReaderPDFTranslation.readingOrder(measured[$0, default: []]) }
        guard let a = ordered.firstIndex(where: { $0.page == anchor.page && $0.recognition?.id == anchor.line }),
              let b = ordered.firstIndex(where: { $0.page == head.page && $0.recognition?.id == head.line }),
              a != b || anchor.offset != head.offset else { return nil }
        let forward = (a, anchor.offset) < (b, head.offset)
        start = forward ? anchor : head
        end = forward ? head : anchor
        wordHit = nil
        let first = min(a, b)
        let last = max(a, b)
        let margins = ReaderPDFTranslation.repeatedMargins(on: Array(indices), page: { index in
            guard let page = pages[index] else { return nil }
            return ReaderPDFTranslation.displayed(page.bounds, rotation: page.rotation)
        }, lines: { measured[$0, default: []] })
        let hasBodyOnMultiplePages = Set(ordered[first...last].filter {
            !ReaderPDFTranslation.isRunningMatter($0, margins: margins)
        }.map(\.page)).count > 1
        var selected: [ReaderPDFTranslation.Line] = []
        var regions: [Int: [CGRect]] = [:]
        var excerpts: [Int: [String]] = [:]
        for index in first...last {
            let line = ordered[index]
            guard let row = line.recognition else { return nil }
            if hasBodyOnMultiplePages, ReaderPDFTranslation.isRunningMatter(line, margins: margins) { continue }
            let source = row.text as NSString
            let lower = index == first ? start.offset : 0
            let upper = index == last ? end.offset : source.length
            guard lower >= 0, lower <= upper, upper <= source.length else { return nil }
            guard lower < upper else { continue }
            let range = NSRange(lower..<upper)
            guard NSEqualRanges(source.rangeOfComposedCharacterSequences(for: range), range) else { return nil }
            let value = source.substring(with: range).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !value.isEmpty else { continue }
            let full = lower == 0 && upper == source.length
            guard let bounds = full ? row.bounds : ReaderPDFOCRWordSelection.bounds(of: lower..<upper, in: row) else {
                return nil
            }
            regions[line.page, default: []].append(bounds)
            excerpts[line.page, default: []].append(value)
            selected.append(.init(text: value, page: line.page, bounds: line.bounds, startsParagraph: line.startsParagraph))
        }
        let value = ReaderPDFTranslation.text(from: selected) { index in
            measured[index, default: []].filter {
                !hasBodyOnMultiplePages || !ReaderPDFTranslation.isRunningMatter($0, margins: margins)
            }
        }.replacingOccurrences(of: "\u{200B}", with: "")
        guard !value.isEmpty else { return nil }
        text = value
        fragments = regions.keys.sorted().map {
            Fragment(page: $0, regions: regions[$0, default: []], excerpts: excerpts[$0, default: []])
        }
    }
}

extension ReaderPDFOCRSelection {
    func citation(fingerprint: String, pageIDs: [String]) -> ReaderAICitationTarget? {
        let text = extractedText
        guard !text.isEmpty, let first = fragments.first, let last = fragments.last,
              pageIDs.indices.contains(first.page),
              (1...ReaderAICitationTarget.maximumPDFPages).contains(fragments.count) else { return nil }
        var continuation: [ReaderAIPDFOCRPageRegions] = []
        for fragment in fragments.dropFirst() {
            guard pageIDs.indices.contains(fragment.page) else { return nil }
            continuation.append(.init(pageID: pageIDs[fragment.page], regions: fragment.regions))
        }
        let label = first.page == last.page ? String(appLocalized: "OCR · Page \(first.page + 1)")
            : String(appLocalized: "OCR · Pages \(first.page + 1)–\(last.page + 1)")
        let target = ReaderAICitationTarget(label: label,
            anchor: .pdfOCR(fingerprint: fingerprint, pageID: pageIDs[first.page], regions: first.regions),
            text: text, ocrContinuation: continuation.isEmpty ? nil : continuation
        )
        return target.isValid ? target : nil
    }
}
