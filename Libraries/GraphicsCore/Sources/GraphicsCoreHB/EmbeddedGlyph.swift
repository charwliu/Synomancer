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
