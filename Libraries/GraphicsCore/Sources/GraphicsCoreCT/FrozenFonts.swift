import CoreText
import Foundation
import GraphicsCore
import GraphicsCoreCG

struct FrozenFonts: FontSnapshot {
    let scope: SIMD2<UInt64>
    let faces: [FontID: NativeFace]
    var fonts: Set<FontID> { Set(faces.keys) }

    private func lookup(_ id: FontID) throws -> NativeFace {
        guard id.scope == scope else { throw FontError.wrongScope }
        guard let face = faces[id] else { throw FontError.invalidResource }
        return face
    }

    func face(_ id: FontID) throws -> FontFace {
        try FontFace(id: id, metrics: lookup(id).metrics)
    }

    func outline(_ glyph: GraphicsCore.GlyphID, in font: FontID) throws -> [PathElement2D]? {
        try lookup(font).outline(glyph)
    }

    func bitmap(_ glyph: GraphicsCore.GlyphID, in font: FontID, pixelsPerEm: Double) throws -> GlyphImage {
        try lookup(font).bitmap(glyph, size: pixelsPerEm)
    }
}

// Each lease retains the actual immutable font, including any document-only data.
final class NativeFace: @unchecked Sendable {
    let font: CTFont
    let metrics: FontMetrics
    private let lock = NSLock()
    private var paths = [CGGlyph: [PathElement2D]]()
    private var elementCount = 0

    init(_ font: CTFont) throws {
        let size = CTFontGetSize(font)
        guard size.isFinite, size > 0 else { throw FontError.invalidResource }
        _ = try GraphicsCG.transform(CTFontGetMatrix(font))
        self.font = font
        metrics = try FontMetrics(unitsPerEm: Int(CTFontGetUnitsPerEm(font)),
                                  ascent: CTFontGetAscent(font) / size,
                                  descent: CTFontGetDescent(font) / size,
                                  leading: CTFontGetLeading(font) / size,
                                  capHeight: CTFontGetCapHeight(font) / size,
                                  xHeight: CTFontGetXHeight(font) / size)
    }

    private func checked(_ id: GraphicsCore.GlyphID) throws -> CGGlyph {
        try Task.checkCancellation()
        guard let glyph = CGGlyph(exactly: id.value), glyph != 0, glyph < CTFontGetGlyphCount(font)
        else { throw FontError.missingGlyph }
        return glyph
    }

    func outline(_ id: GraphicsCore.GlyphID) throws -> [PathElement2D]? {
        var glyph = try checked(id)
        if let cached = lock.withLock({ paths[glyph] }) { return cached }
        let scale = 1 / CTFontGetSize(font)
        var flip = CGAffineTransform(scaleX: scale, y: -scale)
        let path = CTFontCreatePathForGlyph(font, glyph, &flip)
        if path?.isEmpty != false || CTFontGetSymbolicTraits(font).contains(.traitColorGlyphs) {
            let box = CTFontGetBoundingRectsForGlyphs(font, .default, &glyph, nil, 1)
            if !box.isEmpty { return nil }
        }
        let elements = try path.map(GraphicsCG.path) ?? []
        try Task.checkCancellation()
        lock.withLock {
            guard paths[glyph] == nil, paths.count < 4096,
                  elements.count <= 65536 - elementCount else { return }
            paths[glyph] = elements
            elementCount += elements.count
        }
        return elements
    }

    func bitmap(_ id: GraphicsCore.GlyphID, size: Double) throws -> GlyphImage {
        var glyph = try checked(id)
        guard size > 0, size.isFinite else { throw FontError.invalidResource }
        guard size <= 16384 else { throw FontError.limitExceeded }
        let scaled = CTFontCreateCopyWithAttributes(font, size, nil, nil)
        let ink = CTFontGetBoundingRectsForGlyphs(scaled, .default, &glyph, nil, 1)
        guard !ink.isEmpty else { throw FontError.unsupported }
        let box = ink.integral.insetBy(dx: -2, dy: -2)
        let color = CTFontGetSymbolicTraits(scaled).contains(.traitColorGlyphs)
        let stride = color ? 4 : 1
        guard let width = Int(exactly: box.width), let height = Int(exactly: box.height),
              (1...16384).contains(width), (1...16384).contains(height),
              width * height * stride <= 64 << 20 else { throw FontError.limitExceeded }
        let bounds = try GraphicsCG.rect(CGRect(x: box.minX / size, y: -box.maxY / size,
                                                width: box.width / size, height: box.height / size))
        guard let space = CGColorSpace(name: CGColorSpace.sRGB) else { throw FontError.unsupported }
        let info = color ? CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
                         : CGImageAlphaInfo.none.rawValue
        var bytes = [UInt8](repeating: 0, count: width * height * stride)
        try bytes.withUnsafeMutableBytes { buffer in
            guard let context = CGContext(data: buffer.baseAddress, width: width, height: height,
                                          bitsPerComponent: 8, bytesPerRow: width * stride,
                                          space: color ? space : CGColorSpaceCreateDeviceGray(), bitmapInfo: info)
            else { throw FontError.unsupported }
            context.setShouldSmoothFonts(false)
            context.setFillColor(gray: 1, alpha: 1)
            var origin = CGPoint(x: -box.minX, y: -box.minY)
            CTFontDrawGlyphs(scaled, &glyph, &origin, 1, context)
        }
        try Task.checkCancellation()
        return try GlyphImage(format: color ? .premultipliedSRGBA8 : .alpha8, width: width,
                              height: height, bytes: bytes, emBounds: bounds)
    }
}
