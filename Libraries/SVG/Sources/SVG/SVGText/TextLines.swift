import Foundation
import GraphicsCore
import CSS

extension TextContent {
    /// Measure in logical order before bidi reordering. Keep the original scalar
    /// indices so hit testing, span paints and per-line anchors share one map.
    func layoutLines(_ map: TextIndexMap, shaper: any SVGTextShaper) throws {
        guard (forcedBreaks || inlineSize != nil), let first = parts.first else { return }
        let scalars = Array(value.unicodeScalars)
        try builder.gradients.charge(scalars.count)
        let vertical = first.font.orientation != .horizontal
        var widths = [Double](repeating: 0, count: scalars.count)
        var above = widths, below = widths
        var boundaries = Set<Int>()
        for part in parts {
            try Task.checkCancellation()
            let input = try map.range(part.range, in: .unicodeScalar)
            let font = try part.shapingFont()
            let blob = try shaper.shape(input, font: font, bidi: part.bidi)
            guard let mapping = blob.mapping else { throw SVGError.unsupported("line measurement") }
            let scales = try blob.sizeAdjustScales(part.fontSizeAdjust)
            let extents = try mapping.runs.enumerated().map { i, run in
                let metrics = try blob.fonts.face(run.font).metrics
                let size = part.font.size * (scales?[i] ?? 1)
                let height = lineHeights[part.node] ?? (metrics.ascent + metrics.descent + metrics.leading) * size
                let center = vertical ? 0 : (metrics.ascent - metrics.descent) * size / 2
                return (height / 2 + center, height / 2 - center)
            }
            for cluster in mapping.clusters {
                let j = cluster.source.bounds.lowerBound, i = cluster.runIndex
                guard part.range.contains(j), extents.indices.contains(i) else { throw SVGError.invalidGeometry }
                boundaries.insert(j)
                widths[j] += cluster.inlineWidth(in: mapping) * (scales?[i] ?? 1) + part.letterSpacing
                if scalars[j] == " " { widths[j] += part.wordSpacing }
                (above[j], below[j]) = extents[i]
            }
        }

        // Greedy wrapping at spaces and between ideographs. An unbreakable
        // word overflows as a unit. Never split a shaped cluster.
        let limit = inlineSize ?? .infinity
        var lines: [Range<Int>] = []
        var start = 0, width = 0.0, next: Int?
        func finish(_ end: Int) throws {
            guard lines.count < 4096 else { throw SVGError.limitExceeded }
            var upper = end
            while upper > start && scalars[upper - 1] == " " && !preservedSpaces.contains(upper - 1) { upper -= 1 }
            lines.append(start..<upper)
            start = end
            width = 0
            next = nil
        }
        for i in scalars.indices {
            if scalars[i] == "\n" {
                try finish(i)
                start = i + 1
                continue
            }
            if i > start, boundaries.contains(i),
               scalars[i - 1] == " " || (scalars[i - 1].properties.isIdeographic && scalars[i].properties.isIdeographic) {
                next = i
            }
            if scalars[i] != " ", width + widths[i] > limit, let cut = next {
                try finish(cut)
                width = widths[cut..<i].reduce(0, +)
            }
            width += widths[i]
        }
        if start < scalars.count { try finish(scalars.count) }
        guard lines.count > 1 || forcedBreaks else { return }
        let x = positions[0].x ?? 0, y = positions[0].y ?? 0
        let step = lineHeights[first.node] ?? first.font.size * 1.2
        var offset = 0.0, descent = 0.0, index = 0
        var fragments: [TextPart] = []
        for (ordinal, line) in lines.enumerated() {
            let before = above[line].max() ?? step / 2
            if ordinal > 0 { offset += descent + before }
            descent = below[line].max() ?? step / 2
            guard !line.isEmpty else { continue }
            if ordinal > 0 {
                let sign = first.font.orientation == .verticalLeftToRight ? 1.0 : -1.0
                positions[line.lowerBound].x = vertical ? x + sign * offset : x
                positions[line.lowerBound].y = vertical ? y : y + offset
            }
            while index < parts.count && parts[index].range.lowerBound < line.upperBound {
                var part = parts[index]
                let end = part.range.upperBound
                part.range = part.range.clamped(to: line)
                if !part.range.isEmpty {
                    guard fragments.count < 4096 else { throw SVGError.limitExceeded }
                    fragments.append(part)
                }
                if end > line.upperBound { break }
                index += 1
            }
        }
        parts = fragments
    }
}
