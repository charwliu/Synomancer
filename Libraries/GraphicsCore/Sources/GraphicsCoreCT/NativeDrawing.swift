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

    /// Draw already positioned horizontal glyphs with their original, frozen Core Text fonts.
    /// The caller supplies the ink and the user-space transform.
    @_spi(EBook) public static func drawHorizontal(_ text: TextBlob, in context: CGContext) throws {
        guard let fonts = text.fonts as? FrozenFonts else { throw FontError.invalidResource }
        let textMatrix = context.textMatrix
        defer { context.textMatrix = textMatrix }
        for run in text.runs {
            try Task.checkCancellation()
            guard run.orientation == .horizontal else { throw FontError.invalidResource }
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
