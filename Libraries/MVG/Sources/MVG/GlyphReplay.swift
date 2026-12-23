import CoreGraphics
import Metal

extension Geometry64 {
    func applying(_ matrix: Matrix64) throws -> Geometry64 {
        try Geometry64(path.map { element in
            switch element {
            case .move(let p): return .move(matrix.mapPoint(p))
            case .line(let p): return .line(matrix.mapPoint(p))
            case .quad(let a, let b): return .quad(matrix.mapPoint(a), matrix.mapPoint(b))
            case .cubic(let a, let b, let c): return .cubic(matrix.mapPoint(a), matrix.mapPoint(b), matrix.mapPoint(c))
            case .close: return .close
            }
        })
    }
}

extension PageReplay {
    func compositeText(_ layer: PageReplay) throws {
        guard !layer.scene.draws.isEmpty else { return }
        scene.fill(.rect(0, 0, Float(canvas.width), Float(canvas.height)), with: .image(textures.count))
        textures.append(.text(layer.scene, layer.textures))
    }

    func glyphs(_ run: GlyphRun, brush: Brush, state: GraphicsState, matrix: Matrix64,
                plan: PagePlan, indices: [Int]?) throws {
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
                func draw(_ paint: Brush, stroke: Stroke64? = nil) throws {
                    if let stroke, !stroke.dash.isEmpty {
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
                case .fillAndStroke(let stroke, let style):
                    try draw(brush)
                    try draw(stroke, stroke: style)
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
