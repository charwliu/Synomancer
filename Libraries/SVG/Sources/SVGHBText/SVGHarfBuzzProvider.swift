import Foundation
import GraphicsCore
@_spi(FontTables) import GraphicsCoreHB
import SVG

/// SVG text layout using application-supplied fonts and HarfBuzz's native OpenType backend.
public struct SVGHarfBuzzProvider: SVGTextProvider, SVGTextShaper {
    package var imageScope: SIMD2<UInt64> { fonts?.scope ?? HBSystemFonts.shared.scope }
    private let fonts: HBFonts?
    private let genericFamilies: [String: String]

    /// Resolve only the requested faces and grapheme fallbacks from the shared catalog.
    public init() {
        fonts = nil
        genericFamilies = ["serif": "Times New Roman", "sans-serif": "Helvetica",
                           "monospace": "Courier New", "system-ui": "Helvetica"]
    }

    public init(fontFiles: [URL], genericFamilies: [String: String] = [:]) throws {
        fonts = try HBFonts(files: fontFiles)
        self.genericFamilies = genericFamilies
    }

    package func bidiOrder(_ text: String, rtl: Bool) throws -> [(level: UInt8, slot: Int)]? {
        try HBFonts.bidiOrder(text, direction: rtl ? .rightToLeft : .leftToRight)
    }

    public func layout(_ request: SVGTextRequest) throws -> SVGTextLayout {
        try request.positioned(shape(request.input, font: request.font))
    }

    package func shape(_ input: GraphicsCore.TextRange, font: FontRequest) throws -> TextBlob {
        try shape(input, font: font, policy: nil)
    }

    package func shape(_ input: GraphicsCore.TextRange, font: FontRequest, bidi: SVGTextBidi) throws -> TextBlob {
        try shape(input, font: font, policy: bidi)
    }

    private func shape(_ input: GraphicsCore.TextRange, font: FontRequest, policy: SVGTextBidi?) throws -> TextBlob {
        let spec = font.descriptor
        let descriptor = try FontDescriptor(families: spec.families.map { genericFamilies[$0.lowercased()] ?? $0 },
            face: spec.face, weight: spec.weight, width: spec.width, variations: spec.variations)
        let selected: HBFonts
        if let fonts {
            selected = fonts
        } else {
            let bytes = try input.source.convert(input, to: .utf8).bounds
            let text = String(decoding: input.source.text.utf8.dropFirst(bytes.lowerBound).prefix(bytes.count), as: UTF8.self)
            selected = try HBSystemFonts.shared.fonts(for: text, families: descriptor.families,
                                                      languages: font.language.map { [$0] } ?? [])
        }
        let request = try FontRequest(descriptor: descriptor, size: font.size, style: font.style,
            language: font.language, script: font.script, features: font.features, orientation: font.orientation)
        if font.orientation != .horizontal {
            return try selected.shapeWithVerticalEmFallback(input, request: request)
        }
        if let policy {
            return try selected.shape(input, request: request,
                                      direction: policy.rightToLeft ? .rightToLeft : .leftToRight,
                                      overrideDirection: policy.overrideDirection)
        }
        return try selected.shape(input, request: request)
    }
}
