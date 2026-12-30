import CoreGraphics
import Foundation
import GraphicsCore

func strokePath(_ path: CGPath, _ pen: StrokeStyle, _ space: PDFStrokeSpace?) throws -> CGPath {
    guard pen.startCap == pen.endCap else { throw PDFUnsupported("asymmetric stroke") }
    var forward = try space.map { try PDFGeometry.transform($0.userToPage) } ?? .identity
    var inverse = forward.inverted()
    let local = try require(path.copy(using: &inverse))
    let dashed = pen.dash.isEmpty ? local : local.copy(
        dashingWithPhase: pen.phase, lengths: pen.dash.map { CGFloat($0) })
    // For a hairline this outline is used only for conservative hit
    // testing. The output PDF retains a device-dependent zero width.
    let hairline = space?.hairline == true
    let center = hairline ? try require(dashed.copy(using: &forward)) : dashed
    let stroke = center.copy(strokingWithWidth: pen.width,
        lineCap: pen.startCap == .round ? .round : pen.startCap == .square ? .square : .butt,
        lineJoin: pen.join == .round ? .round : pen.join == .miter ? .miter : .bevel,
        miterLimit: pen.miterLimit)
    return try hairline || space == nil ? stroke : require(stroke.copy(using: &forward))
}

extension PageProgram {
    /// Rebuild from resolved paint operations. Never copy source streams, fonts,
    /// text strings, form resources or an image's original compressed bytes.
    func writeRedacted(to output: any PDFPaintTarget, masks: [CGRect], style: PDFRedactedCopy.Style) throws {
        let paper = CGRect(origin: .zero, size: geometry.size)
        var clips = [RedactionClip(paper)]
        var budget = 20_000_000
        var maskPixels = 256 << 20
        func beginGroup(_ opacity: Double, blend: PDFPaintBlend? = nil) {
            if let page = output as? PDFOutputPage {
                page.beginGroup(opacity: opacity, blend: blend)
            } else {
                output.setAlpha(opacity)
                if let blend { output.bitmapTarget?.setBlendMode(blend.cgMode) }
                output.beginTransparencyLayer(auxiliaryInfo: nil)
            }
        }
        func hits(_ bounds: CGRect) throws -> [CGRect] {
            budget -= masks.count
            guard budget >= 0 else { throw PDFUnsupported("native redaction complexity") }
            return masks.filter { $0.intersects(bounds) }
        }
        func fill(_ brush: Brush?) throws {
            guard case .solid(let color) = brush else {
                throw PDFUnsupported("native redaction requires solid fills")
            }
            output.setFillColor(try PDFGeometry.color(color))
        }
        func draw(_ path: CGPath, rule: FillRule, gradient: Gradient? = nil) throws {
            let clip = try require(clips.last)
            let retained = try clip.intersect(path, rule: rule, budget: &budget)
            guard !retained.isEmpty else { return }
            output.addPath(retained)
            let fillRule: CGPathFillRule = clip.contour == nil && rule == .evenOdd ? .evenOdd : .winding
            if let gradient {
                output.saveGState()
                defer { output.restoreGState() }
                output.clip(using: fillRule)
                let clean = try gradient.retainingColors(in: retained, rule: fillRule, budget: &budget)
                if let bitmap = output.bitmapTarget { try clean.writeShading(to: bitmap) }
                else { try require(output as? PDFOutputPage).shade(clean) }
            } else {
                output.fillPath(using: fillRule)
            }
        }
        func emit(_ path: CGPath, brush: Brush, rule: FillRule, clip: CGRect) throws {
            let bounds = path.boundingBoxOfPath
            guard clip.intersects(bounds) else { return }
            let cuts = try hits(bounds)
            if cuts.contains(where: { $0.contains(bounds) }) { return }
            let gradient: Gradient?
            if case .gradient(let value) = brush {
                gradient = value
            } else {
                try fill(brush)
                gradient = nil
            }
            if cuts.isEmpty && clip.contains(bounds) {
                try draw(path, rule: rule, gradient: gradient)
                return
            }
            // Don't serialize the original path behind a clip or a cover.
            var pieces = [bounds.intersection(clip)]
            for cut in cuts {
                budget -= pieces.count
                guard budget >= 0 else { throw PDFUnsupported("redaction fragments") }
                pieces = pieces.flatMap { piece -> [CGRect] in
                    let hole = piece.intersection(cut)
                    guard !hole.isEmpty else { return [piece] }
                    return [
                        CGRect(x: piece.minX, y: piece.minY, width: piece.width, height: hole.minY - piece.minY),
                        CGRect(x: piece.minX, y: hole.maxY, width: piece.width, height: piece.maxY - hole.maxY),
                        CGRect(x: piece.minX, y: hole.minY, width: hole.minX - piece.minX, height: hole.height),
                        CGRect(x: hole.maxX, y: hole.minY, width: piece.maxX - hole.maxX, height: hole.height)
                    ].filter { !$0.isEmpty }
                }
            }
            guard !pieces.isEmpty else { return }
            var rect = CGRect.zero
            if path.isRect(&rect) {
                if clips.last?.contour == nil && gradient == nil {
                    output.fill(pieces)
                } else {
                    let regions = CGMutablePath()
                    regions.addRects(pieces)
                    try draw(regions, rule: .nonZero, gradient: gradient)
                }
            } else {
                let parts = CGMutablePath()
                var count = 0
                path.applyWithBlock { _ in count += 1 }
                for piece in pieces {
                    budget -= count
                    guard budget >= 0 else { throw PDFUnsupported("redaction path complexity") }
                    let part = path.intersection(CGPath(rect: piece, transform: nil),
                                                 using: rule == .evenOdd ? .evenOdd : .winding)
                    guard !part.isEmpty else { continue }
                    // Only emit geometry in the retained region. Allow for
                    // rounding well within the extra 0.01 point mask margin.
                    guard piece.insetBy(dx: -0.001, dy: -0.001).contains(part.boundingBoxOfPath) else {
                        throw PDFUnsupported("redaction intersection bounds")
                    }
                    parts.addPath(part)
                }
                if !parts.isEmpty { try draw(parts, rule: .evenOdd, gradient: gradient) }
            }
        }
        func outlinePath(_ glyph: PositionedGlyph, in run: GlyphRun) throws -> CGPath {
            guard let fonts = resources.fonts, let outline = try fonts.outline(glyph.id, in: run.font),
                  let t = glyph.transform else { throw PDFUnsupported("redaction glyph") }
            var matrix = CGAffineTransform(a: t.a, b: t.b, c: t.c, d: t.d,
                                           tx: glyph.position.x, ty: glyph.position.y)
            return try require(PDFGeometry.path(outline).copy(using: &matrix))
        }
        func hairline(_ path: CGPath, _ paint: Paint, _ space: PDFStrokeSpace, trimmed: Bool = false) throws {
            guard clips.last?.contour == nil else { throw PDFUnsupported("complex hairline clip") }
            guard case .solid(let color) = paint.stroke, let pen = paint.style else {
                throw PDFUnsupported("hairline paint")
            }
            let forward = try trimmed ? CGAffineTransform.identity : PDFGeometry.transform(space.userToPage)
            var inverse = forward.inverted()
            output.saveGState()
            defer { output.restoreGState() }
            output.concatenate(forward)
            output.setStrokeColor(try PDFGeometry.color(color))
            output.setLineWidth(0)
            output.setLineCap(pen.startCap == .round ? .round : pen.startCap == .square ? .square : .butt)
            output.setLineJoin(pen.join == .round ? .round : pen.join == .miter ? .miter : .bevel)
            output.setMiterLimit(pen.miterLimit)
            if !trimmed { output.setLineDash(phase: pen.phase, lengths: pen.dash.map { CGFloat($0) }) }
            output.addPath(try require(path.copy(using: &inverse)))
            output.strokePath()
        }
        func glyphPaths(_ glyph: PositionedGlyph, _ run: GlyphRun, _ paint: Paint,
                        _ space: PDFStrokeSpace?) throws -> (CGPath, CGPath?, CGRect) {
            let path = try outlinePath(glyph, in: run)
            let stroke = try paint.style.map { try strokePath(path, $0, space) }
            return (path, stroke, path.boundingBoxOfPath.union(stroke?.boundingBoxOfPath ?? .null))
        }
        func procedureBounds(_ items: ArraySlice<PageCommand>) throws -> CGRect {
            // Use the actual painted geometry, not a possibly inaccurate FontBBox.
            var bounds = CGRect.null
            for item in items {
                try Task.checkCancellation()
                let (drawing, space) = item.drawing
                switch drawing {
                case .transformedStroke: throw PDFUnsupported("nested stroke space")
                case .path(let elements, let paint):
                    let path = try PDFGeometry.path(elements)
                    var box = path.boundingBoxOfPath
                    if let pen = paint.style {
                        box = try box.union(strokePath(path, pen, space).boundingBoxOfPath)
                    }
                    bounds = bounds.union(box)
                case .image(_, let transform, _):
                    bounds = try bounds.union(CGRect(x: 0, y: 0, width: 1, height: 1)
                        .applying(PDFGeometry.transform(transform)))
                case .text(let run, let paint):
                    for glyph in run.glyphs {
                        bounds = try bounds.union(glyphPaths(glyph, run, paint, space).2)
                    }
                case .beginSoftMask, .endSoftMask: break
                case .save, .restore, .clip, .beginTransparency, .endTransparency: break
                }
            }
            return bounds
        }
        func paintCommand(_ item: PageCommand, in clip: CGRect) throws {
            let (command, space) = item.drawing
            switch command {
            case .transformedStroke: throw PDFUnsupported("nested stroke space")
            case .beginSoftMask, .endSoftMask: throw PDFUnsupported("native soft mask redaction")
            case .save, .restore, .clip, .beginTransparency, .endTransparency: throw PDFUnsupported("unexpected clipping state")
            case .path(let elements, let paint):
                let path = try PDFGeometry.path(elements)
                if let brush = paint.fill { try emit(path, brush: brush, rule: paint.rule, clip: clip) }
                if let brush = paint.stroke, let pen = paint.style {
                    if let space, space.hairline {
                        let bounds = path.boundingBox.insetBy(dx: -0.5, dy: -0.5)
                        guard clip.intersects(bounds) else { return }
                        let cuts = try hits(bounds)
                        if cuts.contains(where: { $0.contains(bounds) }) { return }
                        if cuts.isEmpty && clip.contains(bounds) {
                            try hairline(path, paint, space)
                        } else {
                            let cutter = HairlineRedaction(clip: clip, masks: cuts)
                            let retained = try cutter.retained(path, pen: pen, space: space, budget: &budget)
                            guard !retained.isEmpty else { return }
                            output.saveGState()
                            defer { output.restoreGState() }
                            if !clip.contains(bounds) { output.clip(to: clip) }
                            try hairline(retained, paint, space, trimmed: true)
                        }
                    } else {
                        try emit(strokePath(path, pen, space), brush: brush, rule: .nonZero, clip: clip)
                    }
                }
            case .text(let run, let paint):
                for glyph in run.glyphs {
                    // A hit on either component removes the complete glyph.
                    let (path, stroke, bounds) = try glyphPaths(glyph, run, paint, space)
                    guard clip.intersects(bounds), try hits(bounds).isEmpty else { continue }
                    guard clip.contains(bounds) else { throw PDFUnsupported("partially clipped glyph") }
                    if let brush = paint.fill {
                        try fill(brush)
                        try draw(path, rule: paint.rule)
                    }
                    if let space, space.hairline {
                        try hairline(path, paint, space)
                    } else if let stroke {
                        try fill(paint.stroke)
                        try draw(stroke, rule: .nonZero)
                    }
                }
            case .image(let id, let transform, let nearest):
                let t = try PDFGeometry.transform(transform)
                let unit = CGRect(x: 0, y: 0, width: 1, height: 1)
                let bounds = unit.applying(t)
                guard clip.intersects(bounds) else { return }
                let cuts = try hits(bounds)
                if cuts.contains(where: { $0.contains(bounds) }) { return }
                guard (t.a == 0 && t.d == 0) || (t.b == 0 && t.c == 0),
                      abs(t.a * t.d - t.b * t.c) > 1e-12 else { throw PDFUnsupported("skewed image") }
                let image = try resources.image(id)
                let pixels = CGRect(x: 0, y: 0, width: image.width, height: image.height)
                let grid = t.inverted().concatenating(CGAffineTransform(scaleX: pixels.width, y: pixels.height))
                var bytes = image.bytes
                func clear(_ area: CGRect) throws {
                    guard !area.isEmpty else { return }
                    let row = Int(area.width) * 4
                    budget -= Int(area.height)
                    guard budget >= 0 else { throw PDFUnsupported("redaction image complexity") }
                    // Clear both the color and alpha samples before encoding.
                    bytes.withUnsafeMutableBytes { buffer in
                        for y in Int(area.minY)..<Int(area.maxY) {
                            let start = y * image.rowBytes + Int(area.minX) * 4
                            memset(buffer.baseAddress! + start, 0, row)
                        }
                    }
                }
                for cut in cuts {
                    let area = cut.applying(grid).integral.intersection(pixels)
                    guard !area.isEmpty else { throw PDFUnsupported("redaction image mapping") }
                    try clear(area)
                }
                if !clip.contains(bounds) {
                    // A PDF clipping operator alone would retain the entire original image.
                    // Keep only samples contributing to the visible rectangle.
                    let visible = clip.intersection(bounds).applying(grid).integral.intersection(pixels)
                    guard !visible.isEmpty else { throw PDFUnsupported("image clip mapping") }
                    try clear(CGRect(x: 0, y: 0, width: pixels.width, height: visible.minY))
                    try clear(CGRect(x: 0, y: visible.maxY, width: pixels.width, height: pixels.height - visible.maxY))
                    try clear(CGRect(x: 0, y: visible.minY, width: visible.minX, height: visible.height))
                    try clear(CGRect(x: visible.maxX, y: visible.minY,
                                     width: pixels.width - visible.maxX, height: visible.height))
                }
                let active = try require(clips.last)
                let remainingStart = budget
                var remaining = budget
                let shape = try active.imageContour(in: bounds.intersection(clip), grid: grid,
                                                    pixels: pixels, cuts: cuts, budget: &remaining, clear: clear)
                budget -= remainingStart - remaining
                guard budget >= 0 else { throw PDFUnsupported("redaction image clip budget") }
                if shape?.isEmpty == true { return }
                output.saveGState()
                if !clip.contains(bounds) { output.clip(to: clip) }
                if let shape {
                    output.addPath(shape)
                    output.clip(using: .winding)
                }
                output.concatenate(t)
                output.concatenate(CGAffineTransform(a: 1, b: 0, c: 0, d: -1, tx: 0, ty: 1))
                if let page = output as? PDFOutputPage {
                    // Keep the sanitized alpha plane independent of group opacity,
                    // including when every retained sample is opaque.
                    let (rgb, alpha) = try bytes.withUnsafeBytes {
                        try RasterPixels.unassociatedSamples(width: image.width, height: image.height, rgba: $0,
                                                stride: image.rowBytes, preserveAlpha: true)
                    }
                    try page.paintSamples(rgb, alpha: alpha, width: image.width, height: image.height,
                                          interpolate: !nearest, in: unit)
                } else {
                    let provider = try require(CGDataProvider(data: Data(bytes) as CFData))
                    let clean = try require(CGImage(width: image.width, height: image.height, bitsPerComponent: 8,
                        bitsPerPixel: 32, bytesPerRow: image.rowBytes, space: try require(CGColorSpace(name: CGColorSpace.sRGB)),
                        bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                        provider: provider, decode: nil, shouldInterpolate: !nearest, intent: .defaultIntent))
                    try output.paintImage(clean, in: unit)
                }
                output.restoreGState()
            }
        }
        func disjointRectangles(_ elements: [PathElement2D]) throws -> [CGRect]? {
            var rectangles = [CGRect]()
            var start = 0
            for (index, element) in elements.enumerated() {
                switch element {
                case .move:
                    if index != start { return nil }
                case .close:
                    var box = CGRect.zero
                    guard rectangles.count < 256,
                          try PDFGeometry.path(Array(elements[start...index])).isRect(&box),
                          !rectangles.contains(where: { !$0.intersection(box).isEmpty }) else { return nil }
                    rectangles.append(box)
                    start = index + 1
                default: break
                }
            }
            for tail in elements[start...] {
                guard case .move = tail else { return nil }
            }
            return rectangles
        }
        var maskEnds = [Int: Int](), starts = [Int]()
        for (index, command) in commands.enumerated() {
            switch command {
            case .beginSoftMask: starts.append(index)
            case .endSoftMask: maskEnds[try require(starts.popLast())] = index
            default: break
            }
        }
        guard starts.isEmpty else { throw PDFUnsupported("unclosed soft mask") }
        var resolved = [Int: RedactionMask.Resolved]()
        func resolveMask(_ id: Int) throws -> RedactionMask.Resolved {
            if let cached = resolved[id] { return cached }
            guard self.masks.indices.contains(id) else { throw PDFUnsupported("mask reference") }
            let mask = self.masks[id]
            // The interpreter appends a mask after all its dependencies.
            for case .beginSoftMask(let child) in mask.commands {
                guard child < id else { throw PDFUnsupported("cyclic mask reference") }
                _ = try resolveMask(child)
            }
            var builder = RedactionMask(paper: paper, luminosity: mask.luminosity, budget: budget)
            let result = try builder.resolve(mask, cuts: masks, nested: resolved, resources: resources,
                                             stroke: strokePath, glyph: glyphPaths, procedureBounds: procedureBounds)
            budget = result.remaining
            resolved[id] = result.mask
            return result.mask
        }
        func replay(_ range: Range<Int>, depth: Int) throws {
            // Unwind this scope before a parent gradient restores its clip.
            var openLayers = 0
            defer {
                for _ in 0..<openLayers {
                    output.endTransparencyLayer()
                    output.restoreGState()
                }
            }
            var index = range.lowerBound
            while index < range.upperBound {
                let command = commands[index]
                let currentIndex = index
                index += 1
                budget -= 1
                guard budget >= 0 else { throw PDFUnsupported("redaction command budget") }
                if !masks.isEmpty, let end = procedureRanges[currentIndex] {
                    let bounds = try procedureBounds(commands[currentIndex..<end])
                    if !bounds.isNull, try !hits(bounds).isEmpty {
                        index = end
                        continue
                    }
                }
                try Task.checkCancellation()
                guard let current = clips.last else { throw PDFUnsupported("redaction clip") }
                switch command {
                case .beginSoftMask(let id):
                    guard let end = maskEnds[currentIndex], end < range.upperBound,
                          self.masks.indices.contains(id), depth < 16 else { throw PDFUnsupported("soft mask nesting") }
                    for region in try resolveMask(id).regions {
                        var next = current
                        try next.constrain(region.path, rule: .nonZero, budget: &budget)
                        if next.rectangles.isEmpty { continue }
                        if let ramp = region.ramp {
                            let visible = try require(next.contour)
                            let clean = try ramp.retainingColors(in: visible, rule: .winding, budget: &budget)
                            output.saveGState()
                            defer { output.restoreGState() }
                            if let output = output.bitmapTarget {
                                try clean.clipPrintRamp(to: output, paper: paper, bounds: visible.boundingBoxOfPath,
                                                        opacity: region.opacity, pixels: &maskPixels)
                            } else {
                                try require(output as? PDFOutputPage).shade(clean, maskOpacity: region.opacity)
                            }
                            // A clip otherwise attenuates every child independently.
                            // Composite a masked form first, then apply coverage once.
                            let composite = end - index > 1
                            if composite { output.beginTransparencyLayer(auxiliaryInfo: nil) }
                            defer { if composite { output.endTransparencyLayer() } }
                            clips.append(next)
                            try replay(index..<end, depth: depth + 1)
                            clips.removeLast()
                            continue
                        }
                        clips.append(next)
                        if region.opacity < 1 {
                            output.saveGState()
                            beginGroup(region.opacity)
                            openLayers += 1
                        }
                        try replay(index..<end, depth: depth + 1)
                        if region.opacity < 1 {
                            openLayers -= 1
                            output.endTransparencyLayer()
                            output.restoreGState()
                        }
                        clips.removeLast()
                    }
                    index = end + 1
                case .endSoftMask: throw PDFUnsupported("unexpected soft mask end")
                case .beginTransparency(let opacity, let blend):
                    clips.append(current)
                    output.saveGState()
                    beginGroup(opacity, blend: blend)
                    openLayers += 1
                case .endTransparency:
                    guard clips.count > 1, openLayers > 0 else { throw PDFUnsupported("redaction transparency stack") }
                    openLayers -= 1
                    clips.removeLast()
                    output.endTransparencyLayer()
                    output.restoreGState()
                case .save: clips.append(current)
                case .restore:
                    guard clips.count > 1 else { throw PDFUnsupported("redaction stack") }
                    clips.removeLast()
                case .clip(let elements, let rule):
                    var next = current
                    if let glyphs = textClips[currentIndex] {
                        let retained = try TextClipGlyph.retainedPath(glyphs, cuts: masks, budget: &budget,
                                                                      stroke: strokePath)
                        try next.constrain(retained, rule: rule, budget: &budget)
                    } else if let rectangles = try disjointRectangles(elements) {
                        budget -= current.rectangles.count * rectangles.count
                        guard budget >= 0 else { throw PDFUnsupported("redaction clip complexity") }
                        next.rectangles = current.rectangles.flatMap { parent in
                            rectangles.map { parent.intersection($0) }.filter { !$0.isEmpty }
                        }
                        guard next.rectangles.count <= 256 else { throw PDFUnsupported("redaction clip count") }
                    } else {
                        try next.constrain(PDFGeometry.path(elements), rule: rule, budget: &budget)
                    }
                    clips[clips.count - 1] = next
                default:
                    for clip in current.rectangles { try paintCommand(command, in: clip) }
                }
            }
            guard openLayers == 0 else { throw PDFUnsupported("unbalanced mask layers") }
        }
        try replay(commands.indices, depth: 0)
        guard clips.count == 1 else { throw PDFUnsupported("unbalanced redaction stack") }
        output.setFillColor(gray: style == .blackout ? 0 : 1, alpha: 1)
        if !masks.isEmpty { output.fill(masks) }
    }
}
