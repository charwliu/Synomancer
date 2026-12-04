import Foundation

struct ReaderPDFOCRWordSelection: Sendable {
    let text: String
    let regions: [CGRect]
    let startLineID: UUID
    let startOffset: Int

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
        for row in rows where row.logical.overlaps(word) {
            let overlap = row.logical.clamped(to: word)
            let selected = (overlap.lowerBound - row.logical.lowerBound)..<(overlap.upperBound - row.logical.lowerBound)
            guard let bounds = bounds(of: selected, in: row.line) else { return nil }
            regions.append(bounds)
        }
        let result = ReaderTranslationText.text(text, paragraphs: [word])
            .replacingOccurrences(of: "\u{200B}", with: "")
        guard !result.isEmpty, !regions.isEmpty, let first = rows.first(where: { $0.logical.contains(word.lowerBound) }) else { return nil }
        return Self(text: result, regions: regions, startLineID: first.line.id, startOffset: word.lowerBound - first.logical.lowerBound)
    }

    private static func bounds(of selection: Range<Int>, in line: ReaderPDFRecognizedLine) -> CGRect? {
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
