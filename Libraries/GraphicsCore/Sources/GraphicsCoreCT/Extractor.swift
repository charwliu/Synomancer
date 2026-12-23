import CoreText
import Foundation
import GraphicsCore
import GraphicsCoreCG

private typealias Span = GraphicsCore.TextRange
private let flip = Affine2D(a: 1, b: 0, c: 0, d: -1, tx: 0, ty: 0)
private let vertical = Affine2D(a: 0, b: 1, c: 1, d: 0, tx: 0, ty: 0)

extension Registry {
    func match(_ input: GraphicsCore.TextRange, request: FontRequest) throws -> [FontMatch] {
        try Task.checkCancellation()
        guard !input.bounds.isEmpty else { return [] }
        let source = input.source
        func boundary(after offset: Int) throws -> Int {
            let point = try source.range(offset..<offset, in: input.unit)
            return try source.caret(at: point, affinity: .downstream).bounds.lowerBound
        }
        guard try boundary(after: input.bounds.lowerBound) == input.bounds.lowerBound,
              try boundary(after: input.bounds.upperBound) == input.bounds.upperBound
        else { throw TextIndexError.splitGrapheme }

        let (line, base) = try Extractor(registry: self).makeLine(input, request: request)
        var logical = [(source: Span, id: FontID)]()
        let length = try input.source.convert(input, to: .utf16).bounds.count
        for run in CTLineGetGlyphRuns(line) as! [CTRun] {
            try Task.checkCancellation()
            guard let native = try NativeRun(run, within: 0..<length) else { continue }
            let bounds = (base + native.range.lowerBound)..<(base + native.range.upperBound)
            let span = try source.convert(source.range(bounds, in: .utf16), to: input.unit)
            logical.append((span, try identify(native.font)))
        }
        logical.sort { $0.source.bounds.lowerBound < $1.source.bounds.lowerBound }
        let fonts = try freeze(Set(logical.map(\.id)))
        var result = [FontMatch]()
        var cursor = input.bounds.lowerBound
        // A grapheme crossing a font boundary belongs to the face of its first
        // scalar for matching. Drawing still uses all actual Core Text runs.
        for (span, id) in logical {
            try Task.checkCancellation()
            guard span.bounds.lowerBound <= cursor else { throw FontError.missingGlyph }
            guard span.bounds.upperBound > cursor else { continue }
            let end = try boundary(after: span.bounds.upperBound)
            var start = cursor
            if let last = result.last, last.face.id == id {
                start = last.range.bounds.lowerBound
                result.removeLast()
            }
            let range = try source.range(start..<end, in: input.unit)
            result.append(FontMatch(range: range, face: try fonts.face(id)))
            cursor = end
        }
        guard cursor == input.bounds.upperBound else { throw FontError.missingGlyph }
        return result
    }
}

struct Extractor: CoreTextGlyphExtractor {
    let registry: Registry

    fileprivate func makeLine(_ input: Span, request: FontRequest) throws -> (CTLine, Int) {
        let source = input.source
        let bounds = try source.convert(input, to: .utf16).bounds
        let string = (source.text as NSString).substring(with: NSRange(bounds))
        let font = try registry.font(for: request)
        var attributes = [NSAttributedString.Key(kCTFontAttributeName as String): font as Any]
        if let language = request.language ?? request.script.map({ "und-" + $0 }) {
            attributes[NSAttributedString.Key(kCTLanguageAttributeName as String)] = language
        }
        if request.orientation != .horizontal {
            attributes[NSAttributedString.Key(kCTVerticalFormsAttributeName as String)] = true
        }
        let line = CTLineCreateWithAttributedString(NSAttributedString(string: string, attributes: attributes))
        return (line, bounds.lowerBound)
    }

    func shape(_ input: GraphicsCore.TextRange, request: FontRequest) throws -> TextSnapshot {
        let (line, base) = try makeLine(input, request: request)
        let transform = request.orientation == .horizontal ? flip : vertical
        return try read(line, transform: transform, source: input.source, unit: input.unit,
                        base: base, orientation: request.orientation)
    }

    func extract(_ line: CTLine, lineToUser: Affine2D, source: TextIndexMap,
                 unit: TextIndexUnit) throws -> TextSnapshot {
        try read(line, transform: lineToUser, source: source, unit: unit, base: 0, orientation: nil)
    }

    private func read(_ line: CTLine, transform: Affine2D, source: TextIndexMap,
                      unit: TextIndexUnit, base: Int, orientation: WritingOrientation?) throws -> TextSnapshot {
        try Task.checkCancellation()
        let affine = try GraphicsCG.transform(transform)
        let range = try checked(CTLineGetStringRange(line))
        guard range.upperBound <= Int.max - base else { throw TextIndexError.outOfBounds }
        func span(_ native: Range<Int>) throws -> Span {
            let absolute = (base + native.lowerBound)..<(base + native.upperBound)
            return try source.convert(source.range(absolute, in: .utf16), to: unit)
        }
        let coverage = try span(range)
        var utf16: NSString?
        func clusterSpan(_ start: Int, _ end: Int) throws -> Span {
            // In the middle of a run Core Text can omit U+200B entirely.
            // Keep those bytes out of the preceding glyph's source, without
            // stripping combining marks, variation selectors or ZWJ.
            var stop = end
            if end - start > 1 {
                let text = utf16 ?? (source.text as NSString)
                utf16 = text
                while stop > start + 1 && text.character(at: base + stop - 1) == 0x200B {
                    stop -= 1
                }
            }
            return try span(start..<stop)
        }
        var runs = [GlyphRun]()
        var clusters = [GlyphCluster]()
        for run in CTLineGetGlyphRuns(line) as! [CTRun] {
            try Task.checkCancellation()
            guard let native = try NativeRun(run, within: range) else { continue }
            let local = native.range
            _ = try span(local)
            let ids = native.ids
            let count = ids.count
            let all = CFRange(location: 0, length: count)
            var points = [CGPoint](repeating: .zero, count: count)
            var advances = [CGSize](repeating: .zero, count: count)
            var indices = [Int](repeating: 0, count: count)
            CTRunGetPositions(run, all, &points)
            CTRunGetAdvances(run, all, &advances)
            CTRunGetStringIndices(run, all, &indices)
            guard indices.allSatisfy(local.contains) else { throw TextIndexError.unavailable }
            var glyphs = [PositionedGlyph]()
            glyphs.reserveCapacity(count)
            // Delimit clusters in logical order, then emit consecutive glyphs
            // in visual order. RTL indices can decrease or be non-monotonic.
            let starts = Set(indices).sorted()
            var spans = [Int: Span]()
            for (start, end) in zip(starts, starts.dropFirst() + [local.upperBound]) {
                spans[start] = try clusterSpan(start, end)
            }
            var start = 0
            while start < count {
                var end = start + 1
                while end < count && indices[end] == indices[start] { end += 1 }
                guard let logical = spans[indices[start]] else { throw TextIndexError.unavailable }
                // Core Text emits 0xffff for invisible controls such as U+200B.
                // Preserve its logical boundary but never replay it as a glyph.
                let first = glyphs.count
                for i in start..<end where ids[i] != .max {
                    glyphs.append(PositionedGlyph(id: GraphicsCore.GlyphID(UInt32(ids[i])),
                                                  position: Point2D(x: points[i].x, y: -points[i].y),
                                                  advance: Point2D(x: advances[i].width, y: -advances[i].height)))
                }
                if first < glyphs.count {
                    clusters.append(GlyphCluster(source: logical, runIndex: runs.count, glyphRange: first..<glyphs.count))
                }
                start = end
            }
            guard !glyphs.isEmpty else { continue }
            let matrix = try GraphicsCG.transform(CTRunGetTextMatrix(run))
            let placement = try Geometry64.compose(transform, Geometry64.compose(matrix, flip))
            let font = native.font
            runs.append(try GlyphRun(font: registry.identify(font), fontSize: CTFontGetSize(font),
                                     glyphs: glyphs, orientation: orientation ?? (native.upright ? .verticalRightToLeft : .horizontal),
                                     runToUser: placement))
        }
        var carets = [TextCaret]()
        var failure: Error?
        CTLineEnumerateCaretOffsets(line) { offset, index, leading, stop in
            do {
                guard range.contains(index) else { throw TextIndexError.unavailable }
                let edge = leading ? index : index + 1
                let affinity: TextAffinity = leading ? .downstream : .upstream
                let point = try span(edge..<edge)
                guard try source.caret(at: point, affinity: affinity) == point else { return }
                let position = try GraphicsCG.point(CGPoint(x: offset, y: 0).applying(affine))
                carets.append(TextCaret(point: point, affinity: affinity, position: position))
            } catch {
                failure = error
                stop.pointee = true
            }
        }
        if let failure { throw failure }
        let mapping = try TextMapping(runs: runs, coverage: coverage, clusters: clusters, carets: carets)
        return try TextSnapshot(mapping: mapping, fonts: registry.freeze(Set(runs.map(\.font))))
    }
}

private func checked(_ range: CFRange) throws -> Range<Int> {
    guard range.location >= 0, range.length >= 0, range.length <= Int.max - range.location
    else { throw TextIndexError.unavailable }
    return range.location..<(range.location + range.length)
}

private struct NativeRun {
    let range: Range<Int>
    let font: CTFont
    let ids: [CGGlyph]
    let upright: Bool

    init?(_ run: CTRun, within line: Range<Int>) throws {
        let attributes = CTRunGetAttributes(run) as NSDictionary
        let count = CTRunGetGlyphCount(run)
        if count == 0 || attributes[kCTRunDelegateAttributeName] != nil { return nil }
        range = try checked(CTRunGetStringRange(run))
        guard range.lowerBound >= line.lowerBound, range.upperBound <= line.upperBound,
              let raw = attributes[kCTFontAttributeName], CFGetTypeID(raw as CFTypeRef) == CTFontGetTypeID()
        else { throw TextIndexError.unavailable }
        font = raw as! CTFont
        upright = (attributes[kCTVerticalFormsAttributeName] as? NSNumber)?.boolValue == true
        var glyphs = [CGGlyph](repeating: 0, count: count)
        CTRunGetGlyphs(run, CFRange(location: 0, length: count), &glyphs)
        let limit = CTFontGetGlyphCount(font)
        let name = (CTFontCopyPostScriptName(font) as String).lowercased()
        guard name != "lastresort", name != ".lastresort",
              glyphs.allSatisfy({ $0 == .max || ($0 != 0 && $0 < limit) })
        else { throw FontError.missingGlyph }
        ids = glyphs
    }
}
