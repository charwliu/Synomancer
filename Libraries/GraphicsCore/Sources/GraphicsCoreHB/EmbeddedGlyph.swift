import CHarfBuzz
import struct GraphicsCore.GlyphID
import GraphicsCore

extension HBFonts {
    /// Unshaped advance in ems for PDF base fonts with no explicit /Widths.
    @_spi(PDFText) public func nominalPDFAdvance(_ id: FontID, scalar: Unicode.Scalar) throws -> Double {
        guard let face = ordered.first(where: { $0.id == id }) else { throw FontError.invalidResource }
        let glyph = try embeddedGlyph(id, scalar: scalar, index: 0)
        return Double(hb_font_get_glyph_h_advance(face.font, glyph.value)) / face.scale
    }

    @_spi(PDFText) public func embeddedGlyphName(_ id: FontID, index: UInt32) -> String? {
        guard let face = ordered.first(where: { $0.id == id }) else { return nil }
        var name = [CChar](repeating: 0, count: 256)
        guard hb_font_get_glyph_name(face.font, index, &name, 256) != 0 else { return nil }
        return name.withUnsafeBufferPointer { String(validatingCString: $0.baseAddress!) }
    }

    /// Resolve an explicit PDF Encoding name, including names not represented
    /// in the Unicode cmap of a subset font.
    @_spi(PDFText) public func embeddedGlyph(_ id: FontID, name: String) throws -> GlyphID {
        guard let face = ordered.first(where: { $0.id == id }), !name.isEmpty, name.utf8.count <= 255,
              !name.utf8.contains(0) else { throw FontError.invalidResource }
        var glyph: UInt32 = 0
        guard hb_font_get_glyph_from_name(face.font, name, -1, &glyph) != 0,
              glyph < hb_face_get_glyph_count(hb_font_get_face(face.font)) else { throw FontError.invalidResource }
        return GlyphID(glyph)
    }

    /// PDF owns positioning. Resolve a simple font's character without shaping,
    /// or validate a CID font's already resolved glyph before drawing it.
    @_spi(PDFText) public func embeddedGlyph(_ id: FontID, scalar: Unicode.Scalar?, index: UInt32) throws -> GlyphID {
        guard let face = ordered.first(where: { $0.id == id }) else { throw FontError.invalidResource }
        var glyph = index
        if let scalar, hb_font_get_nominal_glyph(face.font, scalar.value, &glyph) == 0 {
            throw FontError.invalidResource
        }
        guard glyph < hb_face_get_glyph_count(hb_font_get_face(face.font)) else { throw FontError.invalidResource }
        return GlyphID(glyph)
    }
}
