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
        guard let policy else { return try selected.shape(input, request: request) }
        let blob = try selected.shape(input, request: request,
                                      direction: policy.rightToLeft ? .rightToLeft : .leftToRight,
                                      overrideDirection: policy.overrideDirection)
        guard !policy.overrideDirection, input.unit == .unicodeScalar,
              blob.runs.count > 1 else { return blob }
        return try kernVisualPairs(blob, input: input, fonts: selected, request: request)
    }

    private func kernVisualPairs(_ blob: TextBlob, input: GraphicsCore.TextRange,
                                 fonts: HBFonts, request: FontRequest) throws -> TextBlob {
        guard let mapping = blob.mapping else { return blob }
        // Explicit embeddings split HB runs even when adjacent visual glyphs
        // still form a kerning pair. Recheck simple visual text in one run.
        // Never substitute glyphs or lose the original logical source ranges.
        let bytes = try input.source.convert(input, to: .utf8).bounds
        let slice = input.source.text.utf8.dropFirst(bytes.lowerBound).prefix(bytes.count)
        let scalars = Array(String(decoding: slice, as: UTF8.self).unicodeScalars)
        func control(_ s: Unicode.Scalar) -> Bool { (0x202a...0x202e).contains(s.value) }
        guard scalars.contains(where: control),
              scalars.allSatisfy({ control($0) || (32...126).contains($0.value) }) else { return blob }
        var visual = ""
        for cluster in mapping.clusters {
            guard cluster.source.bounds.count == 1, cluster.glyphRange.count == 1 else { return blob }
            let scalar = scalars[cluster.source.bounds.lowerBound - input.bounds.lowerBound]
            if !control(scalar) { visual.unicodeScalars.append(scalar) }
        }
        guard !visual.isEmpty else { return blob }
        let range = try TextIndexMap(visual).range(0..<visual.utf8.count, in: .unicodeScalar)
        let check = try fonts.shape(range, request: request, direction: .leftToRight, overrideDirection: true)
        guard check.runs.count == 1, let run = check.runs.first,
              run.glyphs.count == visual.utf8.count else { return blob }
        var glyphs: [PositionedGlyph] = []
        var clusters: [GlyphCluster] = []
        guard mapping.carets.count == mapping.clusters.count * 2 else { return blob }
        var carets: [TextCaret] = []
        var pen = 0.0, index = 0
        for cluster in mapping.clusters {
            let original = blob.runs[cluster.runIndex]
            let glyph = original.glyphs[cluster.glyphRange.lowerBound]
            let scalar = scalars[cluster.source.bounds.lowerBound - input.bounds.lowerBound]
            guard original.font == run.font else { return blob }
            let start = pen
            if control(scalar) {
                guard glyph.advance.x == 0, glyph.advance.y == 0 else { return blob }
                glyphs.append(PositionedGlyph(id: glyph.id, position: Point2D(x: pen, y: 0), advance: glyph.advance))
            } else {
                let replacement = run.glyphs[index]
                guard glyph.id == replacement.id else { return blob }
                glyphs.append(replacement)
                pen += replacement.advance.x
                index += 1
            }
            // Keep logical affinity at each visual edge, including RTL spans.
            let a = mapping.carets[carets.count], b = mapping.carets[carets.count + 1]
            guard a.point.bounds.lowerBound == cluster.source.bounds.lowerBound,
                  b.point.bounds.lowerBound == cluster.source.bounds.upperBound else { return blob }
            let rtl = a.position.x > b.position.x
            carets.append(TextCaret(point: a.point, affinity: a.affinity, position: Point2D(x: rtl ? pen : start, y: 0)))
            carets.append(TextCaret(point: b.point, affinity: b.affinity, position: Point2D(x: rtl ? start : pen, y: 0)))
            clusters.append(GlyphCluster(source: cluster.source, runIndex: 0,
                                         glyphRange: (glyphs.count - 1)..<glyphs.count))
        }
        let joined = try GlyphRun(font: run.font, fontSize: run.fontSize, glyphs: glyphs,
                                  orientation: run.orientation, runToUser: run.runToUser)
        let result = try TextMapping(runs: [joined], coverage: input, clusters: clusters, carets: carets)
        return try TextBlob(mapping: result, fonts: blob.fonts)
    }
}
