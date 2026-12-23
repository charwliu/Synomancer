import CoreText
import GraphicsCore

public protocol CoreTextFontRegistry: FontProvider {
    func identify(_ actualFont: CTFont) throws -> FontID
    func makeExtractor() -> any CoreTextGlyphExtractor
}
public protocol CoreTextGlyphExtractor {
    func extract(_ line: CTLine, lineToUser: Affine2D, source: TextIndexMap,
        unit: TextIndexUnit) throws -> TextSnapshot
    func shape(_ input: TextRange, request: FontRequest) throws -> TextSnapshot
}
public enum CoreTextFonts {
    public static func makeRegistry() -> any CoreTextFontRegistry { Registry() }
}
