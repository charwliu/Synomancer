import GraphicsCore

/// Glyphs and geometry use baseline-local coordinates. Add origin for paragraph coordinates.
public struct HBLine: TextGeometry {
    public let supplements: [HBSupplement]
    public let fragments: [HBFragment]
    public let blob: TextBlob
    public let mapping: TextMapping
    public internal(set) var origin: Point2D
    let blockRange: Range<Double>
    public let advance, ascent, descent, leading: Double
    /// Includes any terminating newline and overflow spaces omitted from the mapping.
    public let consumed: TextRange
    let vertical: Bool

    private func inline(_ point: Point2D) -> Double { vertical ? point.y : point.x }

    public func carets(at point: TextRange) throws -> [TextCaret] {
        let query = try mapping.coverage.source.convert(point, to: mapping.coverage.unit)
        guard query.bounds.isEmpty else { throw TextIndexError.invalidMapping }
        return mapping.carets.filter { $0.point == query }
    }

    // Shaping emits a downstream/upstream pair for each addressable interval,
    // including separate positions for the two affinities at bidi boundaries.
    private func cells() throws -> [(TextRange, TextCaret, TextCaret, ClosedRange<Double>)] {
        let stops = mapping.carets
        var index = 0
        return try stride(from: 1, to: stops.count, by: 2).map { i in
            while index < fragments.count && fragments[index].caretRange.upperBound <= i { index += 1 }
            guard index < fragments.count, fragments[index].caretRange.contains(i - 1) else {
                throw TextIndexError.unavailable
            }
            let rect = fragments[index].bounds
            let top = vertical ? rect.origin.x : rect.origin.y
            let bottom = top + (vertical ? rect.size.width : rect.size.height)
            let a = stops[i - 1], b = stops[i]
            guard a.affinity == .downstream, b.affinity == .upstream,
                  a.point.bounds.lowerBound < b.point.bounds.lowerBound else { throw TextIndexError.unavailable }
            let range = try a.point.source.range(a.point.bounds.lowerBound..<b.point.bounds.lowerBound,
                                                 in: a.point.unit)
            return (range, a, b, top...bottom)
        }
    }

    public func hitTest(_ point: Point2D, nearest: Bool) throws -> TextHit? {
        let cross = vertical ? point.x : point.y
        let x = inline(point)
        guard x.isFinite, cross.isFinite else { throw TextIndexError.invalidMapping }
        for mark in supplements {
            let rect = mark.bounds
            guard point.x >= rect.origin.x, point.x <= rect.origin.x + rect.size.width,
                  point.y >= rect.origin.y, point.y <= rect.origin.y + rect.size.height else { continue }
            let span = mark.source.bounds
            let stops = mapping.carets.filter { caret in
                let index = caret.point.bounds.lowerBound
                if mark.kind == .hyphen { return index == span.upperBound && caret.affinity == .upstream }
                return index >= span.lowerBound && index <= span.upperBound
                    && !(index == span.lowerBound && caret.affinity == .upstream)
                    && !(index == span.upperBound && caret.affinity == .downstream)
            }
            if let nearest = stops.min(by: { abs(inline($0.position) - x) < abs(inline($1.position) - x) }) {
                return try TextHit(caret: nearest, sources: [mark.source], inside: true)
            }
        }
        var best: (Double, TextHit)?
        for (range, a, b, band) in try cells() {
            let left = inline(a.position), right = inline(b.position)
            let inside = band.contains(cross) && (min(left, right)...max(left, right)).contains(x)
            guard inside || nearest else { continue }
            let da = abs(left - x), db = abs(right - x)
            let dy = max(band.lowerBound - cross, cross - band.upperBound, 0)
            let distance = min(da, db) * min(da, db) + dy * dy
            if inside || distance < (best?.0 ?? .infinity) {
                let hit = try TextHit(caret: da <= db ? a : b, sources: [range], inside: inside)
                if inside { return hit }
                best = (distance, hit)
            }
        }
        if nearest, best == nil, let caret = mapping.carets.first {
            return try TextHit(caret: caret, sources: [], inside: false)
        }
        return best?.1
    }

    public func selection(_ range: TextRange) throws -> [TextSelectionGeometry] {
        let query = try mapping.coverage.source.convert(range, to: mapping.coverage.unit)
        guard !query.bounds.isEmpty else { return [] }
        func point(_ x: Double, _ y: Double) -> Point2D {
            vertical ? Point2D(x: y, y: x) : Point2D(x: x, y: y)
        }
        var result: [TextSelectionGeometry] = try cells().compactMap { span, a, b, band in
            guard span.bounds.overlaps(query.bounds) else { return nil }
            let x = inline(a.position), y = inline(b.position)
            return try TextSelectionGeometry(range: span, contours: [[
                point(x, band.lowerBound), point(y, band.lowerBound), point(y, band.upperBound), point(x, band.upperBound)
            ]])
        }
        for mark in supplements where mark.source.bounds.overlaps(query.bounds) {
            let a = mark.bounds.origin
            let b = Point2D(x: a.x + mark.bounds.size.width, y: a.y + mark.bounds.size.height)
            result.append(try TextSelectionGeometry(range: mark.source, contours: [[
                a, Point2D(x: b.x, y: a.y), b, Point2D(x: a.x, y: b.y)
            ]]))
        }
        return result
    }
}
