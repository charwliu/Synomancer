import GraphicsCore

struct SceneFonts: FontSnapshot {
    private var owners: [FontID: any FontSnapshot] = [:]
    var scope: SIMD2<UInt64>? { owners.keys.first?.scope }
    var fonts: Set<FontID> { Set(owners.keys) }

    mutating func retain(_ snapshot: TextSnapshot) throws {
        for run in snapshot.runs {
            guard scope == nil || run.font.scope == scope else { throw FontError.wrongScope }
            owners[run.font] = snapshot.fonts
        }
    }

    private func owner(_ font: FontID) throws -> any FontSnapshot {
        guard let owner = owners[font] else { throw FontError.invalidResource }
        return owner
    }

    func face(_ id: FontID) throws -> FontFace { try owner(id).face(id) }
    func outline(_ glyph: GlyphID, in font: FontID) throws -> [PathElement2D]? {
        try owner(font).outline(glyph, in: font)
    }
    func bitmap(_ glyph: GlyphID, in font: FontID, pixelsPerEm: Double) throws -> GlyphImage {
        try owner(font).bitmap(glyph, in: font, pixelsPerEm: pixelsPerEm)
    }
}

extension PathElement2D {
    func mapped(_ t: Affine2D) -> Self {
        switch self {
        case .move(let p): return .move(t.map(p))
        case .line(let p): return .line(t.map(p))
        case .quad(let a, let b): return .quad(t.map(a), t.map(b))
        case .cubic(let a, let b, let c): return .cubic(t.map(a), t.map(b), t.map(c))
        case .close: return .close
        }
    }
}

extension SceneBuilder {
    func outlines(_ snapshot: TextSnapshot) throws -> [PathElement2D] {
        var path: [PathElement2D] = []
        for run in snapshot.runs {
            let scale = Affine2D(scaleX: run.fontSize, y: run.fontSize)
            for glyph in run.glyphs {
                try gradients.charge()
                let position = Affine2D(translationX: glyph.position.x, y: glyph.position.y)
                let local = try Geometry64.compose(glyph.transform ?? .identity, scale)
                let t = try Geometry64.compose(run.runToUser, Geometry64.compose(position, local))
                let outline: [PathElement2D]
                if let vector = try snapshot.fonts.outline(glyph.id, in: run.font) {
                    outline = vector
                } else {
                    // Color glyphs remain glyph commands. Never use their bounding
                    // rectangle as clip ink.
                    guard remainingPixels > 0 else { throw SVGError.limitExceeded }
                    let image = try snapshot.fonts.bitmap(glyph.id, in: run.font, pixelsPerEm: min(128, run.fontSize))
                    guard image.width <= remainingPixels / image.height else { throw SVGError.limitExceeded }
                    remainingPixels -= image.width * image.height
                    outline = try output.clipping ? image.ink(limit: segments) : image.emBounds.outline
                }
                guard outline.count <= segments else { throw SVGError.limitExceeded }
                segments -= outline.count
                path.append(contentsOf: outline.map { $0.mapped(t) })
            }
        }
        return path
    }
}

// Convert contiguous non-transparent pixels of a color glyph into em-space
// spans. This path is only used by clipPath; normal replay keeps the color face.
private extension GlyphImage {
    func ink(limit: Int) throws -> [PathElement2D] {
        let stride = format == .alpha8 ? 1 : 4
        let dx = emBounds.size.width / Double(width)
        let dy = emBounds.size.height / Double(height)
        var result: [PathElement2D] = []
        for row in 0..<height {
            try Task.checkCancellation()
            func visible(_ x: Int) -> Bool { bytes[(row * width + x + 1) * stride - 1] > 0 }
            var x = 0
            while x < width {
                if !visible(x) { x += 1; continue }
                let first = x
                while x < width && visible(x) { x += 1 }
                guard result.count <= limit - 5 else { throw SVGError.limitExceeded }
                let origin = emBounds.origin + Point2D(Double(first) * dx, Double(row) * dy)
                let size = Size2D(width: Double(x - first) * dx, height: dy)
                result += Rect2D(origin: origin, size: size).outline
            }
        }
        return result
    }
}
