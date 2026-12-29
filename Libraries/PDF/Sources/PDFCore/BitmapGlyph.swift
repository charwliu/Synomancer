import CoreGraphics
import GraphicsCore
import GraphicsCoreCG

extension Interpreter {
    struct StrikeKey: Hashable {
        let face: FontID
        let glyph: GlyphID
        let size: Int
        var tint: SIMD3<Double>?
    }

    // Different requested sizes can resolve to the same embedded pixels.
    // Bearings and em bounds belong to the individual strike, not the image.
    struct StrikePixels: Hashable {
        let width, height: Int
        let bytes: [UInt8]
    }

    struct Strike {
        let image: ImageID?
        let placement: CGAffineTransform
        var contour: [PathElement2D]?
    }

    /// Resolve one bitmap strike per face, glyph and requested ppem. Keep the
    /// actual raster for fill and derive geometry only for stroke or clip.
    func strike(_ glyph: GlyphID, face: FontID, transform: CGAffineTransform,
                needsContour: Bool) throws -> Strike {
        let a = transform.a * (scale?.width ?? 1), b = transform.b * (scale?.height ?? 1)
        let c = transform.c * (scale?.width ?? 1), d = transform.d * (scale?.height ?? 1)
        let scale = max(hypot(a, b), hypot(c, d))
        guard scale.isFinite, scale > 0 else { throw PDFUnsupported("bitmap glyph scale") }
        // The provider limit applies to strike selection only. Keep the full transform.
        let size = Int(min(ceil(scale), 16384))
        var key = StrikeKey(face: face, glyph: glyph, size: size)
        if let cached = strikes[key], !needsContour || cached.contour != nil { return cached }
        // Colour strikes ignore the PDF ink. Coverage strikes reuse the
        // opaque tint and apply graphics-state opacity only at replay.
        let tint: SIMD3<Double>
        if case .solid(let ink) = state.fill {
            let c = ink.components
            tint = SIMD3(c.x, c.y, c.z)
        } else { tint = .zero }
        key.tint = tint
        if let cached = strikes[key], !needsContour || cached.contour != nil { return cached }
        var bitmap = try outlines.bitmap(glyph, in: face, pixelsPerEm: Double(size))
        // Metrics-only strikes have no painted bounds, even when clipping.
        if bitmap.width == 1, bitmap.height == 1, bitmap.bytes.last == 0 {
            key.tint = nil
            let empty = Strike(image: nil, placement: .identity, contour: [])
            strikes[key] = empty
            return empty
        }
        if bitmap.format == .alpha8 {
            var rgba = [UInt8]()
            rgba.reserveCapacity(bitmap.bytes.count * 4)
            for coverage in bitmap.bytes {
                let rgb = tint * Double(coverage)
                rgba.append(UInt8(rgb.x.rounded()))
                rgba.append(UInt8(rgb.y.rounded()))
                rgba.append(UInt8(rgb.z.rounded()))
                rgba.append(coverage)
            }
            bitmap = try GlyphImage(format: .premultipliedSRGBA8, width: bitmap.width, height: bitmap.height,
                                    bytes: rgba, emBounds: bitmap.emBounds)
        } else { key.tint = nil }
        let box = bitmap.emBounds
        let placement = CGAffineTransform(a: box.size.width, b: 0, c: 0, d: box.size.height,
                                          tx: box.origin.x, ty: box.origin.y)
        var strike: Strike
        if let existing = strikes[key] {
            strike = existing
        } else {
            guard bitmap.format == .premultipliedSRGBA8 else { throw PDFUnsupported("bitmap glyph format") }
            let pixels = StrikePixels(width: bitmap.width, height: bitmap.height, bytes: bitmap.bytes)
            let id: ImageID
            if let shared = strikeImages[pixels] {
                id = shared
            } else {
                guard bitmap.bytes.count <= (64 << 20) - imageBytes else {
                    throw PDFUnsupported("bitmap glyph resource")
                }
                imageBytes += bitmap.bytes.count
                id = try ImageID(scope: scope, key: String(images.count), revision: 0)
                images.append(try ImageResource(id: id, width: bitmap.width, height: bitmap.height,
                    rowBytes: bitmap.width * 4, format: .premultipliedRGBA8, space: .sRGB, orientation: .up,
                    bytes: bitmap.bytes))
                strikeImages[pixels] = id
            }
            strike = Strike(image: id, placement: placement)
        }
        if needsContour { strike.contour = try bitmap.inkContour() }
        strikes[key] = strike
        return strike
    }
}

private extension GlyphImage {
    /// As in MVG, use half of the glyph's peak coverage. Merge touching
    /// runs before stroking so adjacent pixels do not get internal borders.
    func inkContour() throws -> [PathElement2D] {
        var peak = 0
        for i in stride(from: 3, to: bytes.count, by: 4) { peak = max(peak, Int(bytes[i])) }
        guard peak > 0 else { return [] }
        let runs = CGMutablePath()
        var count = 0
        for y in 0..<height {
            try Task.checkCancellation()
            var x = 0
            while x < width {
                let start = x
                while x < width && 2 * Int(bytes[(y * width + x) * 4 + 3]) >= peak { x += 1 }
                if x == start { x += 1; continue }
                count += 1
                guard count <= 100_000 else { throw PDFUnsupported("bitmap contour complexity") }
                runs.addRect(CGRect(x: start, y: y, width: x - start, height: 1))
            }
        }
        var matrix = CGAffineTransform(a: emBounds.size.width / Double(width), b: 0,
            c: 0, d: emBounds.size.height / Double(height), tx: emBounds.origin.x, ty: emBounds.origin.y)
        return try GraphicsCG.path(require(runs.normalized(using: .winding).copy(using: &matrix)))
    }
}
