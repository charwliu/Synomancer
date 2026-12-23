import struct GraphicsCore.StrokeStyle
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
                if let stroke = run.stroke, !stroke.dash.isEmpty || brush.isImage {
                    var fill = state
                    fill.fill = state.stroke
                    try paint(shape.stroked(stroke), brush: brush, rule: .nonZero, stroke: nil,
                              state: fill, matrix: matrix, plan: plan)
                } else {
                    try paint(shape, brush: brush, rule: .nonZero, stroke: run.stroke, state: state,
                              matrix: matrix, plan: plan)
                }
            } else {
                guard options.textRasterization != .outline, run.stroke == nil else {
                    throw MVGError.unsupportedFeature
                }
                let pixels = try matrix.compose(toUser).checked()
                let scale = max(hypot(pixels.a, pixels.b), hypot(pixels.c, pixels.d))
                guard let em = Int(exactly: ceil(scale)), (1...16384).contains(em) else {
                    throw MVGError.capacityExceeded
                }
                let bitmap = try self.bitmap(GlyphKey(font: run.font, glyph: glyph), size: em, plan: plan, fonts: run.lease)
                guard bitmap.boundsInEm.validMVGRect else { throw MVGError.invalidResource }
                // Bitmap bearings become known only at the requested scale.
                // Cull before reserving a texture slot.
                guard bitmap.boundsInEm.applying(pixels).intersects(canvas) else { continue }
                let image = bitmap.image
                var tint: RGBA?
                if !bitmap.isColor {
                    guard case .solid(let color) = brush else { throw MVGError.unsupportedFeature }
                    tint = color
                }
                try drawImage(image, rect: bitmap.boundsInEm, matrix: pixels, opacity: state.fill,
                              blend: state.blend, tint: tint)
            }
        }
    }
}
