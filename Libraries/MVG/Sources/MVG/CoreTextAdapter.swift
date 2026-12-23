import struct GraphicsCore.GlyphRun
import enum GraphicsCore.WritingOrientation
import GraphicsCoreCG
import struct GraphicsCore.Affine2D
import struct GraphicsCore.Rect2D
import struct GraphicsCore.Point2D
import CoreText
import Foundation

private extension CFRange {
    var indices: Range<Int> { location..<(location + length) }
}

struct CoreTextAdapter: CoreTextLayoutAdapter {
    let provider: CoreTextFontProvider

    func extract(_ line: CTLine, lineToUser: Affine2D) throws -> TextLine {
        try extract(line, transform: lineToUser, orientation: nil)
    }

    func extract(_ line: CTLine, transform: Affine2D, orientation: WritingOrientation?) throws -> TextLine {
        _ = try transform.checked()
        let range = CTLineGetStringRange(line).indices
        var ascent: CGFloat = 0, descent: CGFloat = 0, leading: CGFloat = 0
        let width = CTLineGetTypographicBounds(line, &ascent, &descent, &leading)
        let typographic = Rect2D(x: 0, y: -descent, width: width, height: ascent + descent)
        var runs = [GlyphRun]()
        var clusters = [CoreTextGlyphCluster]()
        var stops = [CaretStop]()
        let flip = Affine2D(scaleX: 1, y: -1)
        var ink = Rect2D.null
        for run in CTLineGetGlyphRuns(line) as! [CTRun] {
            try Task.checkCancellation()
            let attrs = CTRunGetAttributes(run) as NSDictionary
            let count = CTRunGetGlyphCount(run)
            if count == 0 || attrs[kCTRunDelegateAttributeName] != nil { continue }
            guard let attribute = attrs[kCTFontAttributeName] else { throw MVGError.invalidResource }
            let font = attribute as! CTFont
            let id = try provider.fontID(for: font)
            let all = CFRange(location: 0, length: count)
            var glyphs = [CGGlyph](repeating: 0, count: count)
            var points = [CGPoint](repeating: .zero, count: count)
            var advances = [CGSize](repeating: .zero, count: count)
            var indices = [CFIndex](repeating: 0, count: count)
            CTRunGetGlyphs(run, all, &glyphs)
            CTRunGetPositions(run, all, &points)
            CTRunGetAdvances(run, all, &advances)
            CTRunGetStringIndices(run, all, &indices)
            let matrix = try GraphicsCG.transform(CTRunGetTextMatrix(run))
            let placement = try transform.compose(matrix).compose(flip).checked()
            let vertical = (attrs[kCTVerticalFormsAttributeName] as? NSNumber)?.boolValue == true
            let runIndex = runs.count
            let output = try GlyphRun(font: id, fontSize: CTFontGetSize(font),
                glyphs: glyphs.indices.map { i in
                    .init(id: .init(UInt32(glyphs[i])), position: .init(points[i].x, -points[i].y),
                          advance: .init(advances[i].width, -advances[i].height))
                }, orientation: orientation ?? (vertical ? .verticalRightToLeft : .horizontal),
                runToUser: placement)
            runs.append(output)
            var boxes = [CGRect](repeating: .zero, count: count)
            CTFontGetBoundingRectsForGlyphs(font, .default, &glyphs, &boxes, count)
            for i in boxes.indices where !boxes[i].isEmpty {
                let box = boxes[i].offsetBy(dx: points[i].x, dy: points[i].y)
                ink = try ink.union(GraphicsCG.rect(box).applying(transform.compose(matrix)))
            }
            // Core Text returns visual glyph order. Compute logical endpoints
            // independently, including ligatures and decreasing RTL indices.
            let source = CTRunGetStringRange(run).indices
            let starts = Set(indices.filter { source.contains($0) }).sorted()
            let ends = Dictionary(uniqueKeysWithValues: zip(starts, starts.dropFirst() + [source.upperBound]))
            var start = 0
            while start < count {
                var end = start + 1
                while end < count && indices[end] == indices[start] { end += 1 }
                let index = indices[start]
                let span = ends[index].map { index..<$0 } ?? (source.lowerBound..<source.lowerBound)
                clusters.append(.init(sourceUTF16: span, runIndex: runIndex, glyphRange: start..<end))
                start = end
            }
        }
        CTLineEnumerateCaretOffsets(line) { offset, index, leadingEdge, _ in
            // Core Text reports the character at the edge. A trailing edge
            // is the insertion point immediately after that UTF-16 code unit.
            let index = leadingEdge ? index : index + 1
            guard index >= range.lowerBound && index <= range.upperBound else { return }
            stops.append(.init(sourceUTF16: index, position: transform.mapPoint(.init(offset, 0)),
                               affinity: leadingEdge ? .downstream : .upstream))
        }
        return TextLine(sourceUTF16: range, baseline: transform.mapPoint(.zero), ascent: ascent,
                        descent: descent, leading: leading, typographicBounds: typographic.applying(transform),
                        inkBounds: ink, shaped: .init(runs: runs, clusters: clusters, caretStops: stops), attachments: [])
    }

    func extract(_ frame: CTFrame, frameToUser: Affine2D) throws -> TextFrame {
        _ = try frameToUser.checked()
        let lines = CTFrameGetLines(frame) as! [CTLine]
        var origins = [CGPoint](repeating: .zero, count: lines.count)
        if !lines.isEmpty { CTFrameGetLineOrigins(frame, CFRange(location: 0, length: lines.count), &origins) }
        let box = CTFrameGetPath(frame).boundingBoxOfPath
        let attrs = CTFrameGetFrameAttributes(frame) as NSDictionary?
        let direction = (attrs?[kCTFrameProgressionAttributeName] as? NSNumber)?.uint32Value
        let orientation: WritingOrientation?
        switch direction {
        case CTFrameProgression.rightToLeft.rawValue: orientation = .verticalRightToLeft
        case CTFrameProgression.leftToRight.rawValue: orientation = .verticalLeftToRight
        default: orientation = nil
        }
        let extracted = try zip(lines, origins).map { line, origin in
            let base = frameToUser.translatedBy(x: box.minX + origin.x, y: box.minY + origin.y)
            // Vertical frames advance along -Y in Core Text space. The
            // individual run matrix counter-rotates upright glyphs.
            let axis = Affine2D(a: 0, b: -1, c: 1, d: 0, tx: 0, ty: 0)
            return try extract(line, transform: orientation == nil ? base : base.compose(axis),
                               orientation: orientation)
        }
        return TextFrame(lines: extracted, consumedUTF16: CTFrameGetVisibleStringRange(frame).indices)
    }
}
