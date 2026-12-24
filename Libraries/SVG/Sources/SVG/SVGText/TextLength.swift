import GraphicsCore

struct TextLengthScope {
    let range: Range<Int>
    let length: Double
    let scalesGlyphs: Bool
}

struct TextLengthAdjustment: Sendable {
    var scale = 1.0
    var spacing = 0.0

    func advance(_ width: Double) -> Double { width * scale + spacing }
}

extension GlyphCluster {
    func inlineWidth(in mapping: TextMapping) -> Double {
        let run = mapping.runs[runIndex]
        return run.glyphs[glyphRange].reduce(0.0) { $0 + run.inlineAdvance(of: $1) }
    }
}

extension GlyphRun {
    func inlineAdvance(of glyph: PositionedGlyph) -> Double {
        // Core Text stores inline advances on x even for upright runs.
        // HarfBuzz supplies upright advances in the native downwards y axis.
        orientation != .horizontal && glyph.advance.x == 0 ? glyph.advance.y : glyph.advance.x
    }
}

private struct InlineCluster {
    let width: Double
    let offset: Double
    let chunk: Int
    var adjustment = TextLengthAdjustment()
    var resolved = false
}

extension TextContent {
    func lengthAdjustments(shaped: [Int: TextBlob]) throws -> [ArraySlice<TextLengthAdjustment>] {
        var clusters: [InlineCluster] = []
        var boundaries: [Int: Int] = [:]
        var partRanges: [Range<Int>] = []
        var chunk = 0
        for (index, part) in parts.enumerated() {
            guard let mapping = shaped[index]?.mapping, mapping.coverage.unit == .unicodeScalar,
                  mapping.coverage.bounds == part.range else { throw SVGError.invalidGeometry }
            let start = clusters.count
            let first = positions[part.range.lowerBound]
            if index > 0, part.pathID != parts[index - 1].pathID || first.x != nil || first.y != nil {
                chunk += 1
            }
            try builder.gradients.charge(mapping.clusters.count)
            for cluster in mapping.clusters {
                let position = positions[cluster.source.bounds.lowerBound]
                let offset = (part.font.orientation == .horizontal ? position.dx : position.dy) ?? 0
                clusters.append(InlineCluster(width: cluster.inlineWidth(in: mapping), offset: offset, chunk: chunk,
                                              adjustment: TextLengthAdjustment(spacing: part.pathLetterSpacing)))
            }
            boundaries[part.range.lowerBound] = start
            partRanges.append(start..<clusters.count)
        }
        boundaries[positions.count] = clusters.count

        // Each adjacent cluster contributes half its tracking to the gap.
        for i in clusters.indices {
            let next = i + 1
            if next == clusters.endIndex || clusters[i].chunk != clusters[next].chunk {
                clusters[i].adjustment.spacing = 0
            } else {
                let gap = clusters[i].adjustment.spacing / 2 + clusters[next].adjustment.spacing / 2
                clusters[i].adjustment.spacing = gap
            }
        }

        // The collector appends scopes as their elements close. Keep each
        // adjusted descendant's advance fixed when resolving its ancestor.
        for scope in lengths {
            let end = min(scope.range.upperBound, positions.count)
            guard scope.range.lowerBound < end else { continue }
            guard let first = boundaries[scope.range.lowerBound], let last = boundaries[end] else {
                throw SVGError.invalidGeometry
            }
            guard first < last else { continue }
            try Task.checkCancellation()
            try builder.gradients.charge(last - first)
            try Self.resolve(scope, across: first..<last, clusters: &clusters)
        }
        let adjustments = clusters.map(\.adjustment)
        return partRanges.map { adjustments[$0] }
    }

    private static func resolve(_ scope: TextLengthScope, across range: Range<Int>,
                                clusters: inout [InlineCluster]) throws {
        var extent = 0.0
        var scalableWidth = 0.0
        var gaps: [Int] = []
        for index in range {
            let cluster = clusters[index]
            extent += cluster.adjustment.advance(cluster.width)
            if index > range.lowerBound, clusters[index - 1].chunk == cluster.chunk {
                extent += cluster.offset
            }
            if scope.scalesGlyphs {
                if !cluster.resolved { scalableWidth += cluster.width }
            } else if index + 1 < range.upperBound, clusters[index + 1].chunk == cluster.chunk,
                      !cluster.resolved || !clusters[index + 1].resolved {
                gaps.append(index)
            }
        }
        let delta = scope.length - extent
        guard delta.isFinite else { throw SVGError.invalidGeometry }
        if scope.scalesGlyphs, scalableWidth > 0 {
            let scale = max(0, 1 + delta / scalableWidth)
            guard scale.isFinite else { throw SVGError.invalidGeometry }
            for index in range where !clusters[index].resolved { clusters[index].adjustment.scale = scale }
        } else if !gaps.isEmpty {
            let spacing = delta / Double(gaps.count)
            for index in gaps { clusters[index].adjustment.spacing += spacing }
        }
        for index in range { clusters[index].resolved = true }
    }
}
