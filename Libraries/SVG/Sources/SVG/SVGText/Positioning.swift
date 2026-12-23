import Foundation
import GraphicsCore

package protocol SVGTextShaper {
    func shape(_ input: GraphicsCore.TextRange, font: FontRequest) throws -> TextSnapshot
}

private typealias Span = GraphicsCore.TextRange

private struct Cell: Sendable {
    let source: Span
    let contour: [Point2D]
    let carets: [TextCaret]

    func contains(_ point: Point2D) -> Bool {
        let a = contour[0], u = contour[1] - a, v = contour[3] - a, p = point - a
        let det = u.x * v.y - u.y * v.x
        guard det != 0 else { return false }
        return (0...1).contains((p.x * v.y - p.y * v.x) / det)
            && (0...1).contains((u.x * p.y - u.y * p.x) / det)
    }
}

private struct PositionedGeometry: TextGeometry {
    let mapping: TextMapping
    let cells: [Cell]

    func hitTest(_ point: Point2D, nearest: Bool) throws -> TextHit? {
        var best: (Double, TextHit)?
        for cell in cells.reversed() {
            let inside = cell.contains(point)
            guard inside || nearest else { continue }
            func distance(_ c: TextCaret) -> Double {
                hypot(c.position.x - point.x, c.position.y - point.y)
            }
            guard let caret = cell.carets.min(by: { distance($0) < distance($1) }) else { continue }
            let delta = distance(caret)
            if inside || delta < (best?.0 ?? .infinity) {
                let hit = try TextHit(caret: caret, sources: [cell.source], inside: inside)
                if inside { return hit }
                best = (delta, hit)
            }
        }
        return best?.1
    }

    func carets(at point: Span) throws -> [TextCaret] {
        let edge = try mapping.coverage.source.convert(point, to: mapping.coverage.unit)
        guard edge.bounds.isEmpty else { throw TextIndexError.invalidMapping }
        return mapping.carets.filter { $0.point == edge }
    }

    func selection(_ range: Span) throws -> [TextSelectionGeometry] {
        let source = mapping.coverage.source
        let query = try source.convert(range, to: mapping.coverage.unit)
        let parts = try source.graphemes(overlapping: query)
        guard let first = parts.first, let last = parts.last else { return [] }
        let expanded = first.bounds.lowerBound..<last.bounds.upperBound
        return try cells.compactMap { cell in
            guard cell.source.bounds.overlaps(expanded) else { return nil }
            return try TextSelectionGeometry(range: cell.source, contours: [cell.contour])
        }
    }
}

extension SVGTextRequest {
    // The extractor supplies visual glyph order and logical ranges. Preserve the
    // source domain and apply the final placement once to glyphs and carets.
    package func positioned(_ shaped: TextSnapshot) throws -> SVGTextLayout {
        guard let original = shaped.mapping, original.coverage == input,
              font.orientation == .horizontal else { throw SVGError.unsupported("text orientation") }
        var placement: [Int: SVGTextPlacement] = [:]
        for p in positions { placement[p.point.bounds.lowerBound] = p }
        var edges: [Int: [TextCaret]] = [:]
        for c in original.carets { edges[c.point.bounds.lowerBound, default: []].append(c) }
        var runs: [GlyphRun] = [], clusters: [GlyphCluster] = [], cells: [Cell] = []
        var carets: [TextCaret] = []
        var widths: [Double] = []
        var total = 0.0
        for c in original.clusters {
            let glyphs = original.runs[c.runIndex].glyphs[c.glyphRange]
            let width = glyphs.reduce(0.0) { $0 + $1.advance.x }
            widths.append(width)
            total += width
        }
        total += positions.dropFirst().reduce(0.0) { $0 + ($1.dx ?? 0) }
        let factor: Double = anchor == .middle ? 0.5 : anchor == .end ? 1 : 0
        // The chunk origin belongs to the entire visual line, even when its
        // first logical character is at the right edge of a bidi run.
        let initial = positions.first
        var cursor = Point2D(initial?.x ?? 0, initial?.y ?? baseline)
        for (i, c) in original.clusters.enumerated() {
            if i.isMultiple(of: 128) { try Task.checkCancellation() }
            let run = original.runs[c.runIndex]
            let glyphs = run.glyphs[c.glyphRange]
            guard let first = glyphs.first else { throw SVGError.invalidGeometry }
            let lo = c.source.bounds.lowerBound, hi = c.source.bounds.upperBound
            let p = placement[lo]
            for j in c.source.bounds.dropFirst() {
                if let other = placement[j], other.x != nil || other.y != nil || other.dx != nil ||
                    other.dy != nil || other.radians != p?.radians {
                    throw SVGError.unsupported("position inside glyph cluster")
                }
            }
            let width = widths[i]
            let absolute = lo == input.bounds.lowerBound ? nil : p
            let x = (absolute?.x ?? cursor.x) + (p?.dx ?? 0)
            let y = (absolute?.y ?? cursor.y) + (p?.dy ?? 0)
            cursor = Point2D(x + width, y)
            let start = x - factor * total
            var angle = p?.radians ?? 0
            var origin = Point2D(start, y)
            if let path {
                let d = startOffset + start + width / 2
                guard d >= 0, d <= path.length else { continue }
                let sample = try path.sample(distance: d)
                let t = sample.tangent
                origin = sample.point + Point2D(-width / 2 * t.x - y * t.y, -width / 2 * t.y + y * t.x)
                angle += atan2(t.y, t.x)
            }
            let local = Affine2D(a: cos(angle), b: sin(angle), c: -sin(angle), d: cos(angle),
                                 tx: origin.x, ty: origin.y)
            let offset = Affine2D(translationX: -first.position.x, y: 0)
            let transform = try Geometry64.compose(local, Geometry64.compose(offset, run.runToUser))
            clusters.append(GlyphCluster(source: c.source, runIndex: runs.count, glyphRange: 0..<glyphs.count))
            runs.append(try GlyphRun(font: run.font, fontSize: run.fontSize, glyphs: Array(glyphs),
                                     orientation: run.orientation, runToUser: transform))
            let metrics = try shaped.fonts.face(run.font).metrics
            let top = -metrics.ascent * run.fontSize, bottom = metrics.descent * run.fontSize
            let corners = [Point2D(0, top), Point2D(width, top), Point2D(width, bottom), Point2D(0, bottom)]
            let graphemes = try input.source.graphemes(overlapping: c.source)
            guard let a = graphemes.first, let b = graphemes.last else { continue }
            let span = try input.source.range(a.bounds.lowerBound..<b.bounds.upperBound, in: input.unit)
            var stops: [TextCaret] = []
            for index in lo...hi {
                for caret in edges[index] ?? [] {
                    if index == lo && caret.affinity == .upstream || index == hi && caret.affinity == .downstream { continue }
                    let pos = local.map(offset.map(caret.position))
                    stops.append(TextCaret(point: caret.point, affinity: caret.affinity, position: pos))
                }
            }
            if stops.isEmpty {
                for (index, dx) in [(span.bounds.lowerBound, 0.0), (span.bounds.upperBound, width)] {
                    let point = try input.source.range(index..<index, in: input.unit)
                    stops.append(TextCaret(point: point, affinity: dx == 0 ? .downstream : .upstream,
                                           position: local.map(Point2D(dx, 0))))
                }
            }
            carets += stops
            cells.append(Cell(source: span, contour: corners.map(local.map), carets: stops))
        }
        let mapping = try TextMapping(runs: runs, coverage: input, clusters: clusters, carets: carets)
        let snapshot = try TextSnapshot(mapping: mapping, fonts: shaped.fonts)
        var layout = try SVGTextLayout(text: snapshot, geometry: PositionedGeometry(mapping: mapping, cells: cells))
        layout.next = cursor
        return layout
    }
}
