import GraphicsCore
import GraphicsCoreCT
import SVG

/// Reuse a provider for one document so fallback faces share the same registry.
public struct SVGCoreTextProvider: SVGTextProvider, SVGTextShaper {
    private let registry: any CoreTextFontRegistry

    public init(registry: any CoreTextFontRegistry = CoreTextFonts.makeRegistry()) {
        self.registry = registry
    }

    public func layout(_ request: SVGTextRequest) throws -> SVGTextLayout {
        try request.positioned(shape(request.input, font: request.font))
    }

    package func shape(_ input: GraphicsCore.TextRange, font spec: FontRequest) throws -> TextSnapshot {
        let base = spec.descriptor
        let generic = ["serif": "Times New Roman", "sans-serif": "Helvetica",
                       "monospace": "Courier New", "system-ui": "Helvetica"]
        var families = base.families.map { generic[$0.lowercased()] ?? $0 }
        if !families.contains("Times New Roman") { families.append("Times New Roman") }
        let descriptor = try FontDescriptor(families: families, face: base.face, weight: base.weight,
                                            width: base.width, variations: base.variations)
        let font = try FontRequest(descriptor: descriptor, size: spec.size, style: spec.style,
                                   language: spec.language, script: spec.script,
                                   features: spec.features, orientation: spec.orientation)
        return try registry.makeExtractor().shape(input, request: font)
    }
}
