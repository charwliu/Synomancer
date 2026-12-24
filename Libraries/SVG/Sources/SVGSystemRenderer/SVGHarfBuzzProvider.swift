#if canImport(GraphicsCoreHB)
import Foundation
import GraphicsCore
import GraphicsCoreHB
import SVG

/// SVG text layout using application-supplied fonts and HarfBuzz's native OpenType backend.
public struct SVGHarfBuzzProvider: SVGTextProvider, SVGTextShaper {
    package var imageScope: SIMD2<UInt64> { fonts.scope }
    private let fonts: HarfBuzzFonts
    private let genericFamilies: [String: String]

    public init(fontFiles: [URL], genericFamilies: [String: String] = [:]) throws {
        fonts = try HarfBuzzFonts(files: fontFiles)
        self.genericFamilies = genericFamilies
    }

    public func layout(_ request: SVGTextRequest) throws -> SVGTextLayout {
        try request.positioned(shape(request.input, font: request.font))
    }

    package func shape(_ input: GraphicsCore.TextRange, font: FontRequest) throws -> TextBlob {
        let spec = font.descriptor
        let descriptor = try FontDescriptor(families: spec.families.map { genericFamilies[$0.lowercased()] ?? $0 },
            face: spec.face, weight: spec.weight, width: spec.width, variations: spec.variations)
        return try fonts.shape(input, request: FontRequest(descriptor: descriptor, size: font.size, style: font.style,
            language: font.language, script: font.script, features: font.features, orientation: font.orientation))
    }
}
#endif
