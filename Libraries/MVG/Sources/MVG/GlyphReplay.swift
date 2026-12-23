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

    func glyphs(_ run: GlyphRun, brush: RasterBrush, state: GraphicsState, matrix: Affine2D,
                plan: PagePlan, indices: [Int]?) throws {
        let secondary: RasterBrush?
        if case .fillAndStroke(let source, _) = run.drawingMode {
            secondary = try Ink(source).brush
        } else { secondary = nil }
        for offset in 0..<(indices?.count ?? run.glyphs.count) {
            try Task.checkCancellation()
            let i = indices?[offset] ?? offset
            let glyph = run.glyphs[i]
            let toUser = try run.placement(at: i)
            let path = plan.outlines[GlyphKey(font: run.font, glyph: glyph)]
            // Spacing glyphs carry advance only, even in native bitmap mode.
            if path?.path.isEmpty == true { continue }
            if options.textRasterization != .nativeBitmap, let outline = path {
                let shape = try outline.applying(toUser)
                func draw(_ paint: RasterBrush, stroke: StrokeStyle? = nil) throws {
                    if let stroke, !stroke.dash.isEmpty || paint.isImage {
                        var fill = state
                        fill.fill = state.stroke
                        try self.paint(shape.stroked(stroke), brush: paint, rule: .nonZero, stroke: nil,
                                       state: fill, matrix: matrix, plan: plan)
                    } else {
                        try self.paint(shape, brush: paint, rule: .nonZero, stroke: stroke, state: state,
                                       matrix: matrix, plan: plan)
                    }
                }
                switch run.drawingMode {
                case .fill: try draw(brush)
                case .stroke(let style): try draw(brush, stroke: style)
                case .fillAndStroke(_, let style):
                    guard let secondary else { throw MVGError.invalidState }
                    try draw(brush)
                    try draw(secondary, stroke: style)
                }
            } else {
                guard options.textRasterization != .outline, case .fill = run.drawingMode else {
                    throw MVGError.unsupportedFeature
                }
                let pixels = try matrix.compose(toUser).checked()
                let scale = max(hypot(pixels.a, pixels.b), hypot(pixels.c, pixels.d))
                guard let em = Int(exactly: ceil(scale)), (1...16384).contains(em) else {
                    throw MVGError.capacityExceeded
                }
                let resources = plan.recording.resources
                guard let bitmap = try resources.bitmap(font: run.font, glyph: glyph, pixelsPerEm: em)
                else { throw MVGError.missingGlyph }
                guard bitmap.boundsInEm.validMVGRect else { throw MVGError.invalidResource }
                // Bitmap bearings become known only at the requested scale.
                // Cull before fetching pixels or reserving a texture slot.
                guard bitmap.boundsInEm.applying(pixels).intersects(canvas) else { continue }
                let image = try bitmapImage(bitmap.image, plan: plan)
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
