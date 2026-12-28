import Foundation
import GraphicsCore

// SVG 1.1 path glyphs use a y-up coordinate system. Keep their resources local
// to this scene, including when two documents declare the same family.
struct SVGOutlineFont: FontResources {
    private let faceInfo: FontFace
    private let glyphs: [UInt32: (advance: Double, path: [PathElement2D])]
    private let pairs: [SIMD2<UInt32>: Double]
    var fonts: Set<FontID> { [faceInfo.id] }

    init?(_ source: SVGDocument, index: Int, range: ClosedRange<UInt32>, scope: SIMD2<UInt64>, budget: SceneBuilder) throws {
        let node = source.nodes[index]
        guard node.name == "font",
              let info = node.children.first(where: { source.nodes[$0].name == "font-face" }),
              let advance = Double(node.attributes["horiz-adv-x"] ?? ""), advance.isFinite else { return nil }
        let attrs = source.nodes[info].attributes
        guard let units = Int(attrs["units-per-em"] ?? "1000"), units > 0 else { return nil }
        let em = Double(units)
        let ascent = Double(attrs["ascent"] ?? "") ?? em
        let descent = abs(Double(attrs["descent"] ?? "") ?? 0)
        guard let metrics = try? FontMetrics(unitsPerEm: units, ascent: ascent / em, descent: descent / em,
                                            leading: 0, capHeight: nil, xHeight: nil) else { return nil }
        let id = FontID(scope: scope, instance: SIMD2(.random(in: 0...UInt64.max), .random(in: 0...UInt64.max)))
        faceInfo = FontFace(id: id, metrics: metrics)
        let scale = Affine2D(scaleX: 1 / em, y: -1 / em)
        var names = [String: UInt32]()
        var shapes = [UInt32: (Double, [PathElement2D])]()
        var remaining = source.limits.pathElements
        try budget.gradients.charge(node.children.count)
        for child in node.children {
            let entry = source.nodes[child], a = entry.attributes
            guard entry.name == "glyph", let string = a["unicode"], string.unicodeScalars.count == 1,
                  let code = string.unicodeScalars.first?.value, range.contains(code), code < 128, shapes[code] == nil,
                  entry.children.isEmpty else { continue }
            let width = Double(a["horiz-adv-x"] ?? "") ?? advance
            guard width.isFinite else { continue }
            var parser = SVGPathParser(bytes: Array((a["d"] ?? "").utf8))
            var path = [PathElement2D]()
            if !parser.bytes.isEmpty {
                do { try parser.appendPath(to: &path, limit: remaining) }
                catch SVGError.invalidGeometry { continue }
            }
            remaining -= path.count
            try budget.gradients.charge(path.count)
            shapes[code] = (width / em, path.map { $0.mapped(scale) })
            if let name = a["glyph-name"] { names[name] = code }
        }
        guard !shapes.isEmpty else { return nil }
        glyphs = shapes
        var kern = [SIMD2<UInt32>: Double]()
        for child in node.children {
            let entry = source.nodes[child], a = entry.attributes
            guard entry.name == "hkern", let left = names[a["g1"] ?? ""], let right = names[a["g2"] ?? ""],
                  let k = Double(a["k"] ?? ""), k.isFinite else { continue }
            kern[SIMD2(left, right)] = k / em
        }
        pairs = kern
    }

    func face(_ id: FontID) throws -> FontFace {
        guard id == faceInfo.id else { throw FontError.invalidResource }
        return faceInfo
    }

    func outline(_ glyph: GlyphID, in font: FontID) throws -> [PathElement2D]? {
        guard font == faceInfo.id else { throw FontError.invalidResource }
        return glyphs[glyph.value]?.path
    }

    func bitmap(_ glyph: GlyphID, in font: FontID, pixelsPerEm: Double) throws -> GlyphImage {
        throw FontError.invalidResource
    }

    func shape(_ input: GraphicsCore.TextRange, font: FontRequest) throws -> TextBlob? {
        guard font.orientation == .horizontal, input.unit == .unicodeScalar else { return nil }
        let codes = input.source.text.unicodeScalars.dropFirst(input.bounds.lowerBound).prefix(input.bounds.count).map(\.value)
        guard !codes.isEmpty else { return nil }
        var positioned = [PositionedGlyph](), clusters = [GlyphCluster](), carets = [TextCaret]()
        var pen = 0.0
        for (i, code) in codes.enumerated() {
            guard let glyph = glyphs[code] else { return nil }
            let start = input.bounds.lowerBound + i
            let span = try input.source.range(start..<(start + 1), in: .unicodeScalar)
            let kern = i + 1 < codes.count && font.features.values["kern"] != 0 ? pairs[SIMD2(code, codes[i + 1])] ?? 0 : 0
            let dx = (glyph.advance - kern) * font.size
            let origin = Point2D(x: pen, y: 0)
            positioned.append(PositionedGlyph(id: GlyphID(code), position: origin, advance: Point2D(x: dx, y: 0)))
            clusters.append(GlyphCluster(source: span, runIndex: 0, glyphRange: i..<(i + 1)))
            carets.append(TextCaret(point: try input.source.range(start..<start, in: .unicodeScalar),
                                    affinity: .downstream, position: origin))
            pen += dx
            carets.append(TextCaret(point: try input.source.range((start + 1)..<(start + 1), in: .unicodeScalar),
                                    affinity: .upstream, position: Point2D(x: pen, y: 0)))
        }
        let run = try GlyphRun(font: faceInfo.id, fontSize: font.size, glyphs: positioned,
                               orientation: .horizontal, runToUser: .identity)
        return try TextBlob(mapping: TextMapping(runs: [run], coverage: input, clusters: clusters, carets: carets), fonts: self)
    }
}

private struct DocumentText: SVGTextProvider, SVGTextShaper {
    let faces: [String: SVGOutlineFont]
    let fallback: any SVGTextShaper & Sendable

    func shape(_ input: GraphicsCore.TextRange, font: FontRequest) throws -> TextBlob {
        if let family = font.descriptor.families.first, let face = faces[family.lowercased()],
           let blob = try face.shape(input, font: font) { return blob }
        return try fallback.shape(input, font: font)
    }

    func layout(_ request: SVGTextRequest) throws -> SVGTextLayout {
        try request.positioned(shape(request.input, font: request.font))
    }
}

extension SceneBuilder {
    // Resolve only declared, requested families through the existing resource
    // table. Unsupported ranges and incomplete runs stay with the host shaper.
    func documentTextProvider(for parts: [TextPart]) throws -> (any SVGTextProvider)? {
        guard let fallback = text as? (any SVGTextShaper & SVGTextProvider & SVGImageDecoder) else { return text }
        if outlineDeclarations == nil {
            var declarations = [String: [Int]]()
            for (id, node) in document.nodes.enumerated() where node.name == "font-face-uri" {
                guard let parent = node.parent, document.nodes[parent].name == "font-face-src",
                      let declaration = document.nodes[parent].parent, document.nodes[declaration].name == "font-face",
                      let family = document.nodes[declaration].attributes["font-family"]?.lowercased() else { continue }
                declarations[family, default: []].append(id)
            }
            outlineDeclarations = declarations
        }
        for part in parts where outlineDeclarations?.isEmpty == false {
            guard let family = part.font.descriptor.families.first?.lowercased(),
                  let ids = outlineDeclarations?.removeValue(forKey: family) else { continue }
            for id in ids {
                let node = document.nodes[id]
                guard let parent = node.parent, let declaration = document.nodes[parent].parent,
                      let range = Self.scalarRange(document.nodes[declaration].attributes["unicode-range"]),
                      let href = node.href, let ref = SVGTextReference(href), let file = ref.file else { continue }
                let key = try SVGDocument.resourceKey(base: document.base(for: id), reference: file)
                do {
                    guard let source = try suppliedSVGDocument(key), let index = source.ids[ref.fragment],
                          let face = try SVGOutlineFont(source, index: index, range: range,
                                                        scope: fallback.imageScope, budget: self) else { continue }
                    documentFonts[family] = face
                    break
                } catch SVGError.invalidDocument { continue }
            }
        }
        guard !documentFonts.isEmpty else { return text }
        return DocumentText(faces: documentFonts, fallback: fallback)
    }

    private static func scalarRange(_ value: String?) -> ClosedRange<UInt32>? {
        guard let value else { return 0...127 }
        guard value.uppercased().hasPrefix("U+") else { return nil }
        let ends = value.dropFirst(2).split(separator: "-", omittingEmptySubsequences: false)
        guard (1...2).contains(ends.count), let first = UInt32(ends[0], radix: 16),
              let last = UInt32(ends[ends.count - 1], radix: 16), first <= last, last <= 0x10FFFF else { return nil }
        return first...last
    }
}
