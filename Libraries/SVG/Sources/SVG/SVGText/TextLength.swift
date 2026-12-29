import Foundation
import GraphicsCore

struct TextLengthScope {
    let range: Range<Int>
    let length: Double
    let scalesGlyphs: Bool
}

struct TextLengthAdjustment: Sendable {
    var scale = 1.0
    var leading = 0.0
    var spacing = 0.0

    func advance(_ width: Double) -> Double { width * scale + leading + spacing }
}

/// The final pen position only describes the extent of a forward-moving chunk.
struct TextAnchorExtent {
    private var pen = 0.0
    private var low = Double.infinity
    private var high = -Double.infinity
    private var reverses = false

    mutating func append(width: Double, adjustment: TextLengthAdjustment, offset: Double) {
        pen += offset
        let start = pen + adjustment.leading
        let end = start + width * adjustment.scale
        low = min(low, start, end)
        high = max(high, start, end)
        let advance = adjustment.advance(width)
        reverses = reverses || advance < 0
        pen += advance
    }

    func shift(for anchor: SVGTextAnchor, advance: Double) -> Double {
        switch anchor {
        case .start: return 0
        case .middle: return reverses ? low / 2 + high / 2 : advance / 2
        case .end: return reverses ? high : advance
        }
    }
}

extension GlyphCluster {
    func inlineWidth(in mapping: TextMapping) -> Double {
        let run = mapping.runs[runIndex]
        return run.glyphs[glyphRange].reduce(0.0) { $0 + run.inlineAdvance(of: $1) }
    }
}

extension GlyphRun {
    func inlineAdvance(of glyph: PositionedGlyph) -> Double {
        // Custom shapers may express inline advances on x for upright runs.
        // HarfBuzz supplies upright advances in the native downwards y axis.
        orientation != .horizontal && glyph.advance.x == 0 ? glyph.advance.y : glyph.advance.x
    }
}

extension TextBlob {
    func sizeAdjustScales(_ aspect: Double?) throws -> [Double]? {
        guard let aspect else { return nil }
        var scales: [FontID: Double] = [:]
        return try runs.map { run in
            if let scale = scales[run.font] { return scale }
            let metrics = try fonts.face(run.font).metrics
            let scale = metrics.sizeAdjustScale(aspect)
            guard scale.isFinite, scale >= 0 else { throw SVGError.invalidGeometry }
            scales[run.font] = scale
            return scale
        }
    }
}

extension FontMetrics {
    func sizeAdjustScale(_ aspect: Double?) -> Double {
        if aspect == 0 { return 0 }
        guard let aspect, let xHeight, xHeight > 0 else { return 1 }
        return aspect / xHeight
    }
}

private struct InlineCluster {
    let width: Double
    let offset: Double
    let chunk: Int
    let cursive: Bool
    let kerning: Double
    let tracking: Double
    var adjustment = TextLengthAdjustment()
    var resolved = false
}

extension TextContent {
    private static let joiningLetters = try! NSRegularExpression(pattern: #"[\p{jt=D}\p{jt=R}\p{jt=L}]"#)

    private func cursiveScalars(in source: TextIndexMap) throws -> IndexSet {
        let full = NSRange(value.startIndex..<value.endIndex, in: value)
        var joining = IndexSet()
        for match in Self.joiningLetters.matches(in: value, range: full) {
            let span = try source.range(match.range.location..<(match.range.location + match.range.length), in: .utf16)
            joining.insert(integersIn: try source.convert(span, to: .unicodeScalar).bounds)
        }
        return joining
    }

    private func wordSeparators() throws -> IndexSet {
        guard parts.contains(where: { $0.wordSpacing != 0 }) else { return IndexSet() }
        var separators = IndexSet()
        for (index, scalar) in value.unicodeScalars.enumerated() {
            if index.isMultiple(of: 256) { try Task.checkCancellation() }
            switch scalar.value {
            case 0x20, 0xA0, 0x1361, 0x202F, 0x10100, 0x10101, 0x1039F, 0x1091F:
                separators.insert(index)
            default: break
            }
        }
        return separators
    }

    func lengthAdjustments(shaped: [Int: TextBlob], traversal: [Int]) throws -> [ArraySlice<TextLengthAdjustment>] {
        let separators = try wordSeparators()
        let joining: IndexSet
        if let source = shaped[0]?.mapping?.coverage.source,
           parts.contains(where: { $0.pathID == nil && $0.letterSpacing != 0 }) {
            joining = try cursiveScalars(in: source)
        } else {
            joining = IndexSet()
        }
        var clusters: [InlineCluster] = []
        var boundaries: [Int: Int] = [:]
        var partRanges: [Range<Int>] = []
        var chunk = 0
        for (index, part) in parts.enumerated() {
            guard let blob = shaped[index], let mapping = blob.mapping, mapping.coverage.unit == .unicodeScalar,
                  mapping.coverage.bounds == part.range else { throw SVGError.invalidGeometry }
            let fontScales = try blob.sizeAdjustScales(part.fontSizeAdjust)
            let start = clusters.count
            let first = positions[part.range.lowerBound]
            if index > 0, part.pathID != parts[index - 1].pathID || first.x != nil || first.y != nil {
                chunk += 1
            }
            try builder.gradients.charge(mapping.clusters.count)
            var cursiveRuns = Set<Int>()
            if part.pathID == nil, !joining.isEmpty {
                for cluster in mapping.clusters where joining.intersects(integersIn: cluster.source.bounds) {
                    cursiveRuns.insert(cluster.runIndex)
                }
            }
            for cluster in mapping.clusters {
                let position = positions[cluster.source.bounds.lowerBound]
                let offset = (part.font.orientation == .horizontal ? position.dx : position.dy) ?? 0
                let width = cluster.inlineWidth(in: mapping) * (fontScales?[cluster.runIndex] ?? 1)
                let half = width != 0 && part.wordSpacing != 0
                    ? part.wordSpacing / 2 * Double(separators.count(in: cluster.source.bounds)) : 0
                clusters.append(InlineCluster(width: width, offset: offset, chunk: chunk,
                                              cursive: cursiveRuns.contains(cluster.runIndex),
                                              kerning: part.kerning ?? 0, tracking: part.letterSpacing,
                                              adjustment: TextLengthAdjustment(leading: half, spacing: half)))
            }
            boundaries[part.range.lowerBound] = start
            partRanges.append(start..<clusters.count)
        }
        boundaries[positions.count] = clusters.count

        // Each adjacent cluster contributes half its tracking to the gap.
        // Without a cursive elongation pass, keep joined shaped runs intact.
        let visual = traversal.flatMap { partRanges[$0] }
        for (i, next) in zip(visual, visual.dropFirst()) {
            guard clusters[i].chunk == clusters[next].chunk else { continue }
            let tracking = clusters[i].cursive || clusters[next].cursive
                ? 0 : clusters[i].tracking / 2 + clusters[next].tracking / 2
            clusters[i].adjustment.spacing += tracking + clusters[i].kerning / 2 + clusters[next].kerning / 2
        }

        // The collector appends scopes as their elements close. Keep each
        // adjusted descendant's advance fixed when resolving its ancestor.
        // Scope membership is logical, but spaces belong to visual neighbours.
        var rank: [Int] = []
        if !lengths.isEmpty && !traversal.elementsEqual(parts.indices) {
            rank = Array(repeating: 0, count: clusters.count)
            for (slot, index) in visual.enumerated() { rank[index] = slot }
        }
        for scope in lengths {
            let end = min(scope.range.upperBound, positions.count)
            guard scope.range.lowerBound < end else { continue }
            guard let first = boundaries[scope.range.lowerBound], let last = boundaries[end] else {
                throw SVGError.invalidGeometry
            }
            guard first < last else { continue }
            try Task.checkCancellation()
            try builder.gradients.charge(last - first)
            if rank.isEmpty {
                try Self.resolve(scope, across: first..<last, clusters: &clusters)
            } else {
                let indices = (first..<last).sorted { rank[$0] < rank[$1] }
                var ordered = indices.map { clusters[$0] }
                try Self.resolve(scope, across: ordered.indices, clusters: &ordered)
                for (index, cluster) in zip(indices, ordered) { clusters[index] = cluster }
            }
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
