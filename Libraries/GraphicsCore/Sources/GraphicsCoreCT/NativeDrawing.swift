import CoreText
import GraphicsCore
import GraphicsCoreCG

extension CoreTextFonts {
    @_spi(EBook) public static func hasNativeFaces(_ fonts: any FontResources) -> Bool {
        fonts is FrozenFonts
    }

    @_spi(EBook) public static func nativeFont(_ id: FontID, in fonts: any FontResources) throws -> CTFont? {
        try (fonts as? FrozenFonts)?.nativeFont(id)
    }

    /// Draw already positioned glyphs with their original, frozen Core Text fonts.
    /// The caller supplies the ink and the user-space transform.
    @_spi(EBook) public static func drawPositioned(_ text: TextBlob, in context: CGContext) throws {
        guard let fonts = text.fonts as? FrozenFonts else { throw FontError.invalidResource }
        let textMatrix = context.textMatrix
        defer { context.textMatrix = textMatrix }
        for run in text.runs {
            try Task.checkCancellation()
            // runToUser already includes the line rotation and the Core Text run matrix.
            let font = try fonts.nativeFont(run.font)
            let transform = try GraphicsCG.transform(run.runToUser)
            let glyphs = try run.glyphs.map { glyph in
                guard glyph.transform == nil, let id = CGGlyph(exactly: glyph.id.value) else {
                    throw FontError.invalidResource
                }
                return id
            }
            let positions = run.glyphs.map { CGPoint(x: $0.position.x, y: -$0.position.y) }
            context.saveGState()
            context.concatenate(transform)
            context.scaleBy(x: 1, y: -1)
            context.textMatrix = .identity
            CTFontDrawGlyphs(font, glyphs, positions, glyphs.count, context)
            context.restoreGState()
        }
    }
}
