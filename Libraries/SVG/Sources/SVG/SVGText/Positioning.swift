/**
 * @file Positioning.swift
 * @brief 定义 SVG 文本塑形协议、逐簇绝对/相对/沿路径定位算法及交互选区命中几何。
 */

import Foundation
@_spi(FontTables) import GraphicsCore

/**
 * @brief 提供原始文本塑形能力的内部协议，供 SVG 文本定位管线与平台字体引擎解耦。
 */
package protocol SVGTextShaper {
    func bidiOrder(_ text: String, rtl: Bool) throws -> [(level: UInt8, slot: Int)]?
    /**
     * @brief 按给定字体请求对文本范围进行字形塑形。
     *
     * @param input 待塑形的源文本索引范围。
     * @param font 目标字体描述与排版特性请求。
     * @return 包含字形串、簇映射与插入符信息的 `TextBlob`。
     * @throws Error 当底层文本塑形引擎失败时抛出。
     */
    func shape(_ input: GraphicsCore.TextRange, font: FontRequest) throws -> TextBlob
    func shape(_ input: GraphicsCore.TextRange, font: FontRequest, bidi: SVGTextBidi) throws -> TextBlob
}

package struct SVGTextBidi: Sendable {
    package let rightToLeft: Bool
    package let overrideDirection: Bool
}

extension SVGTextShaper {
    package func bidiOrder(_ text: String, rtl: Bool) throws -> [(level: UInt8, slot: Int)]? { nil }

    package func shape(_ input: GraphicsCore.TextRange, font: FontRequest, bidi: SVGTextBidi) throws -> TextBlob {
        try shape(input, font: font)
    }
}

/// @brief 文本范围类型的文件内简写别名。
private typealias Span = GraphicsCore.TextRange

/**
 * @brief 表示单个字素簇在用户空间中的包围多边形及关联插入符集合。
 */
private struct Cell: Sendable {
    /// @brief 该单元格对应的源文本字素范围。
    let source: Span
    /// @brief 变换到用户空间后的包围轮廓。
    let contour: [Point2D]
    let curved: Bool
    /// @brief 该单元格内部及边界处的插入符列表。
    let carets: [TextCaret]

    /**
     * @brief 判断用户空间中的给定点是否落在当前单元轮廓内部。
     *
     * @param point 待检测的二维点坐标。
     * @return 若点位于单元轮廓内（含边界）则返回 `true`，否则返回 `false`。
     */
    func contains(_ point: Point2D) -> Bool {
        if curved {
            var inside = false
            var prev = contour[contour.count - 1]
            for q in contour {
                // Ray crossings alone exclude the right and bottom edges.
                if min(q.y, prev.y) <= point.y, point.y <= max(q.y, prev.y),
                   min(q.x, prev.x) <= point.x, point.x <= max(q.x, prev.x) {
                    let edge = prev - q, delta = point - q
                    if edge.x * delta.y == edge.y * delta.x { return true }
                }
                if (q.y > point.y) != (prev.y > point.y) {
                    let t = (point.y - q.y) / (prev.y - q.y)
                    if point.x < q.x + t * (prev.x - q.x) { inside.toggle() }
                }
                prev = q
            }
            return inside
        }
        let a = contour[0], u = contour[1] - a, v = contour[3] - a, p = point - a
        let det = u.x * v.y - u.y * v.x
        guard det != 0 else { return false }
        return (0...1).contains((p.x * v.y - p.y * v.x) / det)
            && (0...1).contains((u.x * p.y - u.y * p.x) / det)
    }
}

/**
 * @brief 基于逐簇定位单元格实现的 SVG 文本交互几何（命中测试、插入符查询与选区轮廓）。
 */
private struct PositionedGeometry: TextGeometry {
    /// @brief 最终定位后的文本到字形映射表。
    let mapping: TextMapping
    /// @brief 按视觉顺序排列的字素簇交互单元数组。
    let cells: [Cell]

    /**
     * @brief 对给定用户空间坐标执行文本命中测试。
     *
     * @param point 待测试的二维点坐标。
     * @param nearest 为 `true` 时，若点未落在任何单元内部则返回距离最近的插入符命中结果。
     * @return 命中的 `TextHit` 信息；未命中且不启用最近邻查找时返回 `nil`。
     * @throws Error 当 `TextHit` 构造校验失败时抛出。
     */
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

    /**
     * @brief 查询指定零长度文本位置处对应的全部插入符。
     *
     * @param point 目标文本位置（转换后必须为空范围边界）。
     * @return 位于该边界处的 `TextCaret` 数组。
     * @throws TextIndexError 当 `point` 非零长度或索引转换失败时抛出。
     */
    func carets(at point: Span) throws -> [TextCaret] {
        let edge = try mapping.coverage.source.convert(point, to: mapping.coverage.unit)
        guard edge.bounds.isEmpty else { throw TextIndexError.invalidMapping }
        return mapping.carets.filter { $0.point == edge }
    }

    /**
     * @brief 计算与给定文本范围重叠的所有完整字素簇选区几何轮廓。
     *
     * @param range 查询的源文本选区范围。
     * @return 按字素边界扩展后对应的 `TextSelectionGeometry` 列表。
     * @throws Error 当索引转换、字素扩展或选区几何构造失败时抛出。
     */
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
    private func pathDirection(_ path: PathMeasure, at center: Double, width: Double, tangent: Point2D) throws -> Point2D {
        let closed = closedPathAnchor != nil
        guard usesPathChord, width > 0, !closed || width < path.length else { return tangent }

        func endpoint(_ distance: Double) throws -> Point2D {
            if closed { return try path.sample(distance: path.wrappedDistance(distance)).point }
            // Open guides continue along their endpoint tangents for glyphs
            // whose centers are inside but whose advance overhangs an end.
            let clamped = min(max(distance, 0), path.length)
            let sample = try path.sample(distance: clamped)
            guard distance != clamped else { return sample.point }
            let overhang = distance - clamped
            return sample.point + Point2D(overhang * sample.tangent.x, overhang * sample.tangent.y)
        }

        let delta = try endpoint(center + width / 2) - endpoint(center - width / 2)
        let length = hypot(delta.x, delta.y)
        guard length.isFinite, length > width * 1e-12 else { return tangent }
        let direction = Point2D(delta.x / length, delta.y / length)
        if abs(tangent.x * direction.y - tangent.y * direction.x) < 1e-12,
           tangent.x * direction.x + tangent.y * direction.y > 0 {
            return tangent
        }
        return direction
    }

    /**
     * @brief 将原始塑形得到的 `TextBlob` 按 SVG `x`/`y`/`dx`/`dy`/`rotate`、文本锚点及可选路径定位为 `SVGTextLayout`。
     *
     * @param shaped 由文本塑形器生成的原始文本绘制对象，其覆盖范围必须与请求 `input` 一致。
     * @return 包含最终定位文本绘制对象、交互几何与下一笔游标位置的 `SVGTextLayout`。
     * @throws SVGError 当文本方向不受支持、路径采样失败或几何无效时抛出。
     * @note 塑形结果提供视觉字形顺序与逻辑文本范围；本方法保持源索引域不变，并将最终变换一次性应用于字形与插入符。
     */
    package func positioned(_ shaped: TextBlob) throws -> SVGTextLayout {
        var unused = 0
        return try positioned(shaped, warp: nil, remaining: &unused)
    }

    func positioned(_ shaped: TextBlob, warp: TextWarp?, remaining: inout Int) throws -> SVGTextLayout {
        guard let original = shaped.mapping, original.coverage == input else { throw SVGError.invalidGeometry }
        let fontScales = try shaped.sizeAdjustScales(fontSizeAdjust)
        let vertical = font.orientation != .horizontal
        var pen = 0.0
        let nativeVertical = vertical ? original.runs.map { run in
            run.orientation != .horizontal && run.glyphs.contains { $0.advance.y != 0 && $0.advance.x == 0 }
        } : []
        var baselines: [Affine2D] = []
        var decorationSpacing: [Double] = []
        var placement: [Int: SVGTextPlacement] = [:]
        for p in positions { placement[p.point.bounds.lowerBound] = p }
        var edges: [Int: [TextCaret]] = [:]
        for c in original.carets { edges[c.point.bounds.lowerBound, default: []].append(c) }
        var runs: [GlyphRun] = [], clusters: [GlyphCluster] = [], cells: [Cell] = []
        var cellMin, cellMax: Point2D?
        var carets: [TextCaret] = []
        var widths: [Double] = []
        var total = 0.0
        func adjustment(at index: Int) -> TextLengthAdjustment {
            guard let lengthAdjustments else { return TextLengthAdjustment() }
            return lengthAdjustments[lengthAdjustments.startIndex + index]
        }
        guard lengthAdjustments.map({ $0.count == original.clusters.count }) ?? true else {
            throw SVGError.invalidGeometry
        }
        var carried: [Int: Point2D] = [:]
        for (index, cluster) in original.clusters.enumerated() {
            let width = cluster.inlineWidth(in: original)
            widths.append(width)
            total += adjustment(at: index).advance(width * (fontScales?[cluster.runIndex] ?? 1))
            let end = cluster.source.bounds.upperBound
            guard end < input.bounds.upperBound else { continue }
            for offset in cluster.source.bounds.dropFirst() {
                guard let position = placement[offset], position.dx != nil || position.dy != nil else { continue }
                carried[end, default: .zero] = carried[end, default: .zero] + Point2D(position.dx ?? 0, position.dy ?? 0)
            }
        }
        func delta(at offset: Int) -> Point2D {
            let position = placement[offset]
            return Point2D(position?.dx ?? 0, position?.dy ?? 0) + (carried[offset] ?? .zero)
        }
        var extent = TextAnchorExtent()
        for (index, cluster) in original.clusters.enumerated() {
            let start = cluster.source.bounds.lowerBound
            // Relative positions follow their clusters through bidi reordering.
            // The first visual delta moves the anchor, not the measured span.
            let offset = index == 0 ? Point2D.zero : delta(at: start)
            let inlineOffset = vertical ? offset.y : offset.x
            total += inlineOffset
            if anchor != .start, lengthAdjustments != nil {
                let width = widths[index] * (fontScales?[cluster.runIndex] ?? 1)
                extent.append(width: width, adjustment: adjustment(at: index), offset: inlineOffset)
            }
        }
        let anchorShift = extent.shift(for: anchor, advance: total)
        // The chunk origin belongs to the entire visual line, even when its
        // first logical character is at the right edge of a bidi run.
        let initial = positions.first
        var cursor = Point2D(initial?.x ?? 0, initial?.y ?? baseline)
        let normalShift = path == nil && font.orientation == .verticalLeftToRight ? -baselineShift : baselineShift
        var faces: [FontID: FontFace] = [:]
        for (i, c) in original.clusters.enumerated() {
            if i.isMultiple(of: 128) { try Task.checkCancellation() }
            let run = original.runs[c.runIndex]
            let glyphs = run.glyphs[c.glyphRange]
            guard let first = glyphs.first else { throw SVGError.invalidGeometry }
            let lo = c.source.bounds.lowerBound, hi = c.source.bounds.upperBound
            let p = placement[lo]
            let adjust = adjustment(at: i)
            let fontScale = fontScales?[c.runIndex] ?? 1
            let fontSize = run.fontSize * fontScale
            let unadjustedWidth = widths[i]
            let naturalWidth = unadjustedWidth * fontScale
            let width = naturalWidth * adjust.scale
            let advance = adjust.advance(naturalWidth)
            let absolute = lo == input.bounds.lowerBound ? nil : p
            let relative = delta(at: lo)
            let x = (absolute?.x ?? cursor.x) + relative.x
            let y = (absolute?.y ?? cursor.y) + relative.y
            cursor = vertical ? Point2D(x, y + advance) : Point2D(x + advance, y)
            let start = (vertical ? y : x) + adjust.leading - anchorShift
            let upright = run.orientation != .horizontal
            let face = try faces[run.font] ?? shaped.fonts.face(run.font)
            faces[run.font] = face
            let metrics = face.metrics
            let needsScript = face.baselines != nil && (baselineTable.map { !$0.usesScriptDefault } ?? vertical)
            let script = needsScript ? try TextBaseline.scriptTag(for: c.source) : nil
            var shift = 0.0
            if let baselineTable {
                shift = baselineTable.displacement(for: face, script: script, vertical: vertical, upright: upright)
            } else if vertical,
                      let row = face.baselines?.coordinates(script: script, vertical: true),
                      let center = TextBaseline.central.coordinate(in: row, units: metrics.unitsPerEm,
                                                                   vertical: true, upright: upright, usesScriptDefault: false) {
                shift = center * fontSize
            } else if vertical && !upright {
                shift = (metrics.ascent - metrics.descent) * fontSize / 2
            }
            let cross = (vertical ? -x : y) + shift - normalShift
            let base = pen
            pen += unadjustedWidth
            guard adjust.scale > 0, fontSize > 0 else { continue }
            let rotation = p?.radians ?? 0
            var inlineAngle = 0.0
            var origin = vertical ? Point2D(-cross, start) : Point2D(start, cross)
            if vertical && path == nil { inlineAngle = .pi / 2 }
            if let path {
                let mid = start + width / 2
                let distance = startOffset + start + width / 2
                let sampleDistance: Double
                if let closedPathAnchor {
                    // A closed contour admits one circuit relative to the
                    // text anchor, even when the glyph crosses its seam.
                    let lower = closedPathAnchor == .start ? 0 : -path.length * (closedPathAnchor == .middle ? 0.5 : 1)
                    guard mid >= lower, mid <= lower + path.length else { continue }
                    sampleDistance = path.wrappedDistance(distance)
                } else {
                    guard distance >= 0, distance <= path.length else { continue }
                    sampleDistance = distance
                }
                if warp != nil {
                    origin = Point2D(startOffset + start, cross)
                } else {
                    let sample = try path.sample(distance: sampleDistance)
                    let t = try pathDirection(path, at: sampleDistance, width: width, tangent: sample.tangent)
                    // The shifted alignment point stays fixed as the glyph's
                    // supplemental rotation is added to the path angle.
                    origin = sample.point + Point2D(-width / 2 * t.x - cross * t.y, -width / 2 * t.y + cross * t.x)
                    inlineAngle = atan2(t.y, t.x)
                }
            }
            let angle = rotation + inlineAngle
            let glyphFrame: Affine2D
            if adjust.scale == 1 || rotation == 0 {
                glyphFrame = Affine2D(a: cos(angle) * adjust.scale, b: sin(angle) * adjust.scale,
                                      c: -sin(angle), d: cos(angle), tx: origin.x, ty: origin.y)
            } else {
                // textLength scales in the inline frame; an authored rotation
                // turns the glyph inside that frame without turning the axis.
                let inline = Affine2D(a: cos(inlineAngle) * adjust.scale, b: sin(inlineAngle) * adjust.scale,
                                     c: -sin(inlineAngle), d: cos(inlineAngle), tx: origin.x, ty: origin.y)
                let rotate = Affine2D(a: cos(rotation), b: sin(rotation), c: -sin(rotation), d: cos(rotation), tx: 0, ty: 0)
                glyphFrame = try Geometry64.compose(inline, rotate)
            }
            // Express vertical glyph coordinates in the inline/normal
            // frame. Carets lie on the baseline, independent of glyph bearings.
            // A leading mark can have a GPOS offset. Anchor the cluster to its
            // visual pen edge, including when a styled slice retains the full
            // run's coordinates. A provider without carets keeps its own origin.
            var inlineOrigin = first.position.x
            if !vertical, !upright,
               let begin = edges[lo]?.first(where: { $0.affinity == .downstream }),
               let end = edges[hi]?.first(where: { $0.affinity == .upstream }) {
                inlineOrigin = min(begin.position.x, end.position.x)
            }
            let offset = upright
                ? Affine2D(a: 0, b: -1, c: 1, d: 0, tx: -base * fontScale, ty: 0)
                : Affine2D(translationX: -inlineOrigin * fontScale, y: 0)
            var placement = offset
            if upright && !(vertical && nativeVertical[c.runIndex]) && first.position.x == 0 {
                // Faces lacking a horizontal vertical-origin inset.
                placement = Affine2D(a: 0, b: -1, c: 1, d: 0, tx: -base * fontScale, ty: fontSize / 2)
            }
            if upright { baselines.append(glyphFrame) }
            if lengthAdjustments != nil {
                let nextLeading = i + 1 < original.clusters.count ? adjustment(at: i + 1).leading : 0
                decorationSpacing.append(adjust.spacing + nextLeading)
            }
            func scale(_ point: Point2D) -> Point2D { Point2D(point.x * fontScale, point.y * fontScale) }
            func scaleTranslation(_ t: Affine2D) -> Affine2D {
                Affine2D(a: t.a, b: t.b, c: t.c, d: t.d, tx: t.tx * fontScale, ty: t.ty * fontScale)
            }
            let transform = try Geometry64.compose(glyphFrame, Geometry64.compose(placement, scaleTranslation(run.runToUser)))
            let positionedGlyphs = fontScale == 1 ? Array(glyphs) : glyphs.map { glyph in
                PositionedGlyph(id: glyph.id, position: scale(glyph.position), advance: scale(glyph.advance),
                                transform: glyph.transform.map(scaleTranslation))
            }
            clusters.append(GlyphCluster(source: c.source, runIndex: runs.count, glyphRange: 0..<glyphs.count))
            runs.append(try GlyphRun(font: run.font, fontSize: fontSize, glyphs: positionedGlyphs,
                                     orientation: run.orientation, runToUser: transform))
            let top = upright ? -fontSize / 2 : -metrics.ascent * fontSize
            let bottom = upright ? fontSize / 2 : metrics.descent * fontSize
            let corners = [Point2D(0, top), Point2D(naturalWidth, top),
                           Point2D(naturalWidth, bottom), Point2D(0, bottom)]
            let graphemes = try input.source.graphemes(overlapping: c.source)
            guard let a = graphemes.first, let b = graphemes.last else { continue }
            let span = try input.source.range(a.bounds.lowerBound..<b.bounds.upperBound, in: input.unit)
            var stops: [TextCaret] = []
            for index in lo...hi {
                for caret in edges[index] ?? [] {
                    if index == lo && caret.affinity == .upstream || index == hi && caret.affinity == .downstream { continue }
                    let pos = glyphFrame.map(offset.map(scale(caret.position)))
                    stops.append(TextCaret(point: caret.point, affinity: caret.affinity, position: pos))
                }
            }
            if stops.isEmpty {
                for (index, dx) in [(span.bounds.lowerBound, 0.0), (span.bounds.upperBound, naturalWidth)] {
                    let point = try input.source.range(index..<index, in: input.unit)
                    stops.append(TextCaret(point: point, affinity: dx == 0 ? .downstream : .upstream,
                                           position: glyphFrame.map(Point2D(dx, 0))))
                }
            }
            var contour = corners.map(glyphFrame.map)
            if let warp {
                stops = try stops.map {
                    TextCaret(point: $0.point, affinity: $0.affinity, position: try warp.point($0.position))
                }
                let box: [PathElement2D] = [.move(contour[0]), .line(contour[1]), .line(contour[2]),
                                             .line(contour[3]), .close]
                contour = try warp.path(box, remaining: &remaining).compactMap {
                    switch $0 {
                    case .move(let p), .line(let p): return p
                    default: return nil
                    }
                }
            }
            carets += stops
            cells.append(Cell(source: span, contour: contour, curved: warp != nil, carets: stops))
            for point in contour {
                cellMin = cellMin.map { Point2D(min($0.x, point.x), min($0.y, point.y)) } ?? point
                cellMax = cellMax.map { Point2D(max($0.x, point.x), max($0.y, point.y)) } ?? point
            }
        }
        let mapping = try TextMapping(runs: runs, coverage: input, clusters: clusters, carets: carets)
        let blob = try TextBlob(mapping: mapping, fonts: shaped.fonts)
        var layout = try SVGTextLayout(text: blob, geometry: PositionedGeometry(mapping: mapping, cells: cells))
        layout.next = cursor
        layout.uprightBaselines = baselines
        layout.decorationSpacing = decorationSpacing
        if let cellMin, let cellMax {
            layout.cellBounds = Rect2D(origin: cellMin, size: .init(width: cellMax.x - cellMin.x, height: cellMax.y - cellMin.y))
        }
        return layout
    }
}

// Borrow the built-in cells or retain the provider's selection for this span.
// Local bounds and all ancestor projections must use the same contours.
struct TextCellProjection {
    private let cells: [Cell]
    private let selections: [TextSelectionGeometry]

    init(_ layout: SVGTextLayout, range: GraphicsCore.TextRange) throws {
        if let positioned = layout.geometry as? PositionedGeometry {
            cells = positioned.cells
            selections = []
        } else {
            cells = []
            selections = try layout.geometry.selection(range)
        }
    }

    func bounds(in transform: Affine2D, charge: (Int) throws -> Void) throws -> Rect2D? {
        var low = Point2D(.infinity, .infinity), high = Point2D(-.infinity, -.infinity)
        func include(_ contour: [Point2D]) throws {
            try charge(contour.count)
            for vertex in contour {
                let point = transform.map(vertex)
                guard point.x.isFinite, point.y.isFinite else { throw SVGError.invalidGeometry }
                low = Point2D(min(low.x, point.x), min(low.y, point.y))
                high = Point2D(max(high.x, point.x), max(high.y, point.y))
            }
        }
        for cell in cells { try include(cell.contour) }
        for selection in selections {
            for contour in selection.contours { try include(contour) }
        }
        guard low.x.isFinite else { return nil }
        return Rect2D(origin: low, size: .init(width: high.x - low.x, height: high.y - low.y))
    }
}
