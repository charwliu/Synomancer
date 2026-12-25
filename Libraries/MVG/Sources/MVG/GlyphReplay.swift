@_spi(Rendering) import struct GraphicsCore.StrokeStyle
import struct GraphicsCore.Point2D
import struct GraphicsCore.Rect2D
import enum GraphicsCore.PathElement2D
import Foundation
import struct GraphicsCore.Affine2D
import CoreGraphics
import Metal

extension PageReplay {
    func compositeText(_ layer: PageReplay) throws {
        guard !layer.scene.draws.isEmpty else { return }
        scene.fill(.rect(0, 0, Float(canvas.width), Float(canvas.height)), with: .image(textures.count))
        textures.append(.text(layer.scene, layer.textures))
    }

    func glyphs(_ run: RecordedRun, brush: RasterBrush, state: GraphicsState, matrix: Affine2D,
                plan: PagePlan, indices: [Int]?) throws {
        for offset in 0..<(indices?.count ?? run.glyphs.count) {
            try Task.checkCancellation()
            let i = indices?[offset] ?? offset
            let glyph = run.glyphs[i].id.value
            let toUser = try run.placement(at: i)
            let path = plan.outlines[GlyphKey(font: run.font, glyph: glyph)]
            // Spacing glyphs carry advance only, even in native bitmap mode.
            if path?.path.isEmpty == true { continue }
            if options.textRasterization != .nativeBitmap, let outline = path {
                let shape = try outline.applying(toUser)
                if let stroke = run.stroke, stroke.outlineJoin != nil || !stroke.dash.isEmpty || brush.isImage {
                    var fill = state
                    fill.fill = state.stroke
                    try paint(shape.stroked(stroke), brush: brush, rule: .nonZero, stroke: nil,
                              state: fill, matrix: matrix, plan: plan)
                } else {
                    try paint(shape, brush: brush, rule: .nonZero, stroke: run.stroke, state: state,
                              matrix: matrix, plan: plan)
                }
            } else {
                guard options.textRasterization != .outline else {
                    throw MVGError.unsupportedFeature
                }
                let pixels = try matrix.compose(toUser).checked()
                let scale = max(hypot(pixels.a, pixels.b), hypot(pixels.c, pixels.d))
                guard let em = Int(exactly: ceil(scale)), (1...16384).contains(em) else {
                    throw MVGError.capacityExceeded
                }
                let bitmap = try self.bitmap(GlyphKey(font: run.font, glyph: glyph), size: em, plan: plan, fonts: run.lease)
                guard bitmap.boundsInEm.validMVGRect else { throw MVGError.invalidResource }
                if let stroke = run.stroke {
                    // A transformed brush is not the pen. Expand before returning
                    // to paint coordinates, including when only bitmap ink exists.
                    let pen = try run.penToPaint.inverted().compose(toUser)
                    let ink = bitmap.boundsInEm.applying(pen).expanded(for: stroke)
                    guard try ink.applying(matrix.compose(run.penToPaint)).intersects(canvas) else { continue }
                    let path = try contour(for: bitmap).applying(pen).stroked(stroke).applying(run.penToPaint)
                    var fill = state
                    fill.fill = state.stroke
                    try paint(path, brush: brush, rule: .nonZero, stroke: nil, state: fill, matrix: matrix, plan: plan)
                    continue
                }
                guard bitmap.boundsInEm.applying(pixels).intersects(canvas) else { continue }
                if bitmap.isColor {
                    try drawImage(bitmap.image, rect: bitmap.boundsInEm, matrix: pixels, opacity: state.fill,
                                  blend: state.blend)
                } else if case .solid(let ink) = brush {
                    try drawImage(bitmap.image, rect: bitmap.boundsInEm, matrix: pixels, opacity: state.fill,
                                  blend: state.blend, tint: ink)
                } else {
                    try maskedGlyph(bitmap, pixels: pixels, brush: brush, matrix: matrix, state: state, plan: plan)
                }
            }
        }
    }

    private func maskedGlyph(_ bitmap: GlyphBitmap, pixels: Affine2D, brush: RasterBrush,
                             matrix: Affine2D, state: GraphicsState, plan: PagePlan) throws {
        let box = bitmap.boundsInEm.applying(pixels).intersection(canvas).integral
        guard box.validMVGRect else { return }
        let size = PixelRect(x: 0, y: 0, width: Int(box.width), height: Int(box.height))
        let local = RenderOptions(canvas: size, pageToPixels: .identity, region: size)
        let shift = Affine2D(translationX: -box.minX, y: -box.minY)
        let toLayer = try shift.compose(matrix).checked()
        let ink = PageReplay(options: local, wide: wide, atlas: atlasCache)
        // Shade the full device box. Apply the glyph's fractional edges only once.
        let shape = try RecordedPath(ink.canvas.mvgPath).applying(toLayer.inverted())
        try ink.paint(shape, brush: brush, rule: .nonZero, stroke: nil, state: GraphicsState(),
                      matrix: toLayer, plan: plan)
        let mask = PageReplay(options: local, wide: wide, atlas: atlasCache)
        try mask.drawImage(bitmap.image, rect: bitmap.boundsInEm, matrix: shift.compose(pixels),
                           opacity: 1, blend: .normal)
        let layer = EffectRaster(content: .init(scene: ink.scene, inputs: ink.textures), clip: nil,
                                 mask: .init(scene: mask.scene, inputs: mask.textures), mode: .alpha,
                                 filters: [], width: size.width, height: size.height, scale: .init(1, 1))
        withBlend(state.blend) {
            scene.fill(.rect(0, 0, Float(box.width), Float(box.height)),
                       with: .image(textures.count, opacity: state.fill),
                       transform: .translation(Float(box.minX), Float(box.minY)))
        }
        textures.append(.effect(layer))
    }
}

extension GlyphBitmap {
    // Trace directed texel edges, with ink on the right. At diagonal contacts
    // turn right first so distinct islands stay separate and holes stay closed.
    func contour() throws -> RecordedPath {
        let w = image.width, h = image.height
        guard let data = image.dataProvider?.data, let bytes = CFDataGetBytePtr(data),
              CFDataGetLength(data) == w * h * 4 else { throw MVGError.invalidResource }
        defer { withExtendedLifetime(data) {} }
        var peak: UInt8 = 0
        for y in 0..<h {
            try Task.checkCancellation()
            for x in 0..<w { peak = max(peak, bytes[4 * (y * w + x) + 3]) }
        }
        guard peak > 0 else { return try RecordedPath([]) }
        func inside(_ x: Int, _ y: Int) -> Bool {
            x >= 0 && y >= 0 && x < w && y < h && Int(bytes[4 * (y * w + x) + 3]) * 2 >= Int(peak)
        }
        let pitch = w + 1
        let steps = [1, pitch, -1, -pitch]
        func point(_ v: Int) -> Point2D {
            .init(boundsInEm.minX + Double(v % pitch) * boundsInEm.width / Double(w),
                  boundsInEm.minY + Double(v / pitch) * boundsInEm.height / Double(h))
        }
        var edges = [Int: UInt8]()
        var starts = [Int]()
        func edge(_ v: Int, _ d: Int) throws {
            guard starts.count < 500_000 else { throw MVGError.capacityExceeded }
            edges[v, default: 0] |= 1 << d
            starts.append(v)
        }
        for y in 0..<h {
            try Task.checkCancellation()
            for x in 0..<w where inside(x, y) {
                let v = y * pitch + x
                if !inside(x, y - 1) { try edge(v, 0) }
                if !inside(x + 1, y) { try edge(v + 1, 1) }
                if !inside(x, y + 1) { try edge(v + pitch + 1, 2) }
                if !inside(x - 1, y) { try edge(v + pitch, 3) }
            }
        }
        var path = [PathElement2D]()
        var visited = 0
        for start in starts {
            guard let bits = edges[start], bits != 0 else { continue }
            try Task.checkCancellation()
            path.append(.move(point(start)))
            var v = start, d = bits.trailingZeroBitCount
            repeat {
                visited += 1
                if visited.isMultiple(of: 1024) { try Task.checkCancellation() }
                edges[v, default: 0] &= ~(1 << d)
                v += steps[d]
                if v == start { break }
                let next = edges[v, default: 0]
                let right = (d + 1) % 4
                if next & (1 << right) != 0 {
                    d = right
                } else if next & (1 << d) != 0 {
                    continue
                } else {
                    d = (d + 3) % 4
                    guard next & (1 << d) != 0 else { throw MVGError.invalidResource }
                }
                path.append(.line(point(v)))
            } while v != start
            path.append(.close)
        }
        return try RecordedPath(path)
    }
}
