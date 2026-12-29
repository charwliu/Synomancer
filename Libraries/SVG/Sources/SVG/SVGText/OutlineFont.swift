import Foundation
import GraphicsCore
@_spi(Parsing) import CSS

// SVG 1.1 path glyphs use a y-up coordinate system. Keep their resources local
// to this scene, including when two documents declare the same family.
struct SVGOutlineFont: FontResources {
    let declaredFamily: String?
    // Only scripts with simple, independent glyphs. Pointed Hebrew and
    // contextual scripts still go through the host shaper.
    private static let repertoire: [ClosedRange<UInt32>] = [0...127, 0x05D0...0x05EA]
    private let faceInfo: FontFace
    let underlineOffset: Double?
    let underlineThickness: Double
    let overlineOffset: Double?
    let overlineThickness: Double?
    let strikeOffset: Double?
    let strikeThickness: Double
    private let glyphs: [UInt32: (advance: Double, path: [PathElement2D])]
    private let ligatures: [SIMD2<UInt32>: UInt32]
    private let alternates: [Int: UInt32]
    private let pairs: [SIMD2<UInt32>: Double]
    fileprivate var hasKerning: Bool { !pairs.isEmpty }
    var fonts: Set<FontID> { [faceInfo.id] }

    init?(_ source: SVGDocument, index: Int, range: ClosedRange<UInt32>, scope: SIMD2<UInt64>, budget: SceneBuilder) throws {
        let node = source.nodes[index]
        guard node.name == "font",
              let info = node.children.first(where: { source.nodes[$0].name == "font-face" }),
              let advance = Double(node.attributes["horiz-adv-x"] ?? ""), advance.isFinite else { return nil }
        let attrs = source.nodes[info].attributes
        guard let units = Int(attrs["units-per-em"] ?? "1000"), units > 0 else { return nil }
        let em = Double(units)
        func metric(_ key: String) -> Double? {
            guard let value = Double(attrs[key] ?? ""), value.isFinite else { return nil }
            return value / em
        }
        // SVG font coordinates are y-up. In the absence of metrics use
        // a 1/20 em band with its upper edge just below the baseline.
        underlineOffset = metric("underline-position").map { -$0 }
        underlineThickness = metric("underline-thickness").flatMap { $0 > 0 ? $0 : nil } ?? 0.05
        overlineOffset = metric("overline-position").map { -$0 }
        overlineThickness = metric("overline-thickness").flatMap { $0 > 0 ? $0 : nil }
        strikeOffset = metric("strikethrough-position").map { -$0 }
        strikeThickness = metric("strikethrough-thickness").flatMap { $0 > 0 ? $0 : nil } ?? 0.05
        let ascent = Double(attrs["ascent"] ?? "") ?? em
        let descent = abs(Double(attrs["descent"] ?? "") ?? 0)
        guard let metrics = try? FontMetrics(unitsPerEm: units, ascent: ascent / em, descent: descent / em,
                                            leading: 0, capHeight: nil, xHeight: nil) else { return nil }
        let id = FontID(scope: scope, instance: SIMD2(.random(in: 0...UInt64.max), .random(in: 0...UInt64.max)))
        declaredFamily = attrs["font-family"]
        faceInfo = FontFace(id: id, metrics: metrics)
        let scale = Affine2D(scaleX: 1 / em, y: -1 / em)
        var names = [String: UInt32]()
        var shapes = [UInt32: (Double, [PathElement2D])]()
        var combinations = [SIMD2<UInt32>: UInt32]()
        var ids = [Int: UInt32]()
        var remaining = source.limits.pathElements
        try budget.gradients.charge(node.children.count)
        for child in node.children {
            let entry = source.nodes[child], a = entry.attributes
            guard entry.name == "glyph", entry.children.isEmpty else { continue }
            let scalars = (a["unicode"] ?? "").unicodeScalars
            // Synthetic glyph IDs cannot collide with Unicode scalar values.
            let synthetic = UInt32(0x110000) + UInt32(child)
            let code: UInt32
            var pair: SIMD2<UInt32>?
            if scalars.count == 1, let first = scalars.first?.value, Self.repertoire.contains(where: { $0.contains(first) }),
               range.contains(first), shapes[first] == nil {
                code = first
            } else if scalars.count == 2, scalars.allSatisfy({ $0.value < 128 && range.contains($0.value) }),
                      let first = scalars.first, let last = scalars.last {
                pair = SIMD2(first.value, last.value)
                code = synthetic
            } else if a["id"] != nil {
                code = synthetic
            } else { continue }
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
            if let pair, combinations[pair] == nil { combinations[pair] = code }
            if a["id"] != nil { ids[child] = code }
            for name in (a["glyph-name"] ?? "").split(separator: ",") {
                let key = name.trimmingCharacters(in: .whitespacesAndNewlines)
                if !key.isEmpty { names[key] = code }
            }
        }
        guard !shapes.isEmpty else { return nil }
        glyphs = shapes
        alternates = ids
        ligatures = combinations
        // Resolve both selectors against admitted glyphs. Bound ranges by the
        // supported repertoire before expansion, even for a full Unicode interval.
        func selected(_ glyphNames: String?, _ unicode: String?) throws -> Set<UInt32> {
            var result = Set<UInt32>()
            for item in (glyphNames ?? "").split(separator: ",") {
                if let code = names[item.trimmingCharacters(in: .whitespacesAndNewlines)] {
                    result.insert(code)
                }
            }
            for item in (unicode ?? "").split(separator: ",") {
                let token = item == " " ? " " : item.trimmingCharacters(in: .whitespacesAndNewlines)
                if token.unicodeScalars.count == 1, let code = token.unicodeScalars.first?.value,
                   shapes[code] != nil {
                    result.insert(code)
                } else if let interval = SceneBuilder.scalarRange(token) {
                    for block in Self.repertoire where interval.overlaps(block) {
                        let codes = interval.clamped(to: block)
                        try budget.gradients.charge(codes.count)
                        for code in codes where shapes[code] != nil { result.insert(code) }
                    }
                }
            }
            return result
        }
        var kern = [SIMD2<UInt32>: Double]()
        for child in node.children {
            let entry = source.nodes[child], a = entry.attributes
            guard entry.name == "hkern", let k = Double(a["k"] ?? ""), k.isFinite else { continue }
            let left = try selected(a["g1"], a["u1"])
            guard !left.isEmpty else { continue }
            let right = try selected(a["g2"], a["u2"])
            guard !right.isEmpty else { continue }
            try budget.gradients.charge(left.count * right.count)
            for first in left {
                for second in right {
                    let pair = SIMD2(first, second)
                    if kern[pair] == nil { kern[pair] = k / em }
                }
            }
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

    func shape(_ input: GraphicsCore.TextRange, font: FontRequest, alternate: Int? = nil,
               following: UInt32? = nil, policy: SVGTextBidi? = nil,
               shaper: (any SVGTextShaper)? = nil) throws -> TextBlob? {
        guard font.orientation == .horizontal, input.unit == .unicodeScalar else { return nil }
        let codes = input.source.text.unicodeScalars.dropFirst(input.bounds.lowerBound).prefix(input.bounds.count).map(\.value)
        guard !codes.isEmpty else { return nil }
        var positioned = [PositionedGlyph](), clusters = [GlyphCluster](), carets = [TextCaret]()
        var items = [(id: UInt32, range: Range<Int>)]()
        var i = 0
        while i < codes.count {
            let start = input.bounds.lowerBound + i
            if let alternate {
                guard codes.count == 1, let id = alternates[alternate] else { return nil }
                items.append((id, start..<(start + 1)))
                i += 1
            } else if i + 1 < codes.count, font.features.values["liga"] != 0,
                      let id = ligatures[SIMD2(codes[i], codes[i + 1])] {
                items.append((id, start..<(start + 2)))
                i += 2
            } else {
                items.append((codes[i], start..<(start + 1)))
                i += 1
            }
        }
        var rtl = Set<Int>()
        if alternate == nil, codes.contains(where: { $0 >= 128 }) || policy?.rightToLeft == true {
            guard items.allSatisfy({ glyphs[$0.id] != nil }) else { return nil }
            if policy?.overrideDirection == true {
                if policy?.rightToLeft == true {
                    items.reverse()
                    rtl.formUnion(items.map { $0.range.lowerBound })
                }
            } else {
                let text = String(String.UnicodeScalarView(codes.compactMap { Unicode.Scalar($0) }))
                guard let order = try shaper?.bidiOrder(text, rtl: policy?.rightToLeft ?? false),
                      order.count == codes.count else { return nil }
                let base = input.bounds.lowerBound
                items.sort { order[$0.range.lowerBound - base].slot < order[$1.range.lowerBound - base].slot }
                for item in items where order[item.range.lowerBound - base].level % 2 == 1 {
                    rtl.insert(item.range.lowerBound)
                }
            }
        }
        var pen = 0.0
        for (i, item) in items.enumerated() {
            let code = item.id
            guard let glyph = glyphs[code] else { return nil }
            let start = item.range.lowerBound, end = item.range.upperBound
            let span = try input.source.range(item.range, in: .unicodeScalar)
            let next = i + 1 < items.count ? items[i + 1].id : following
            let kern = font.features.values["kern"] == 0 ? 0 : next.flatMap { pairs[SIMD2(code, $0)] } ?? 0
            let dx = (glyph.advance - kern) * font.size
            let origin = Point2D(x: pen, y: 0)
            positioned.append(PositionedGlyph(id: GlyphID(code), position: origin, advance: Point2D(x: dx, y: 0)))
            clusters.append(GlyphCluster(source: span, runIndex: 0, glyphRange: i..<(i + 1)))
            carets.append(TextCaret(point: try input.source.range(start..<start, in: .unicodeScalar),
                                    affinity: .downstream, position: rtl.contains(start) ? Point2D(x: pen + dx, y: 0) : origin))
            pen += dx
            carets.append(TextCaret(point: try input.source.range(end..<end, in: .unicodeScalar),
                                    affinity: .upstream, position: rtl.contains(start) ? origin : Point2D(x: pen, y: 0)))
        }
        let run = try GlyphRun(font: faceInfo.id, fontSize: font.size, glyphs: positioned,
                               orientation: .horizontal, runToUser: .identity)
        return try TextBlob(mapping: TextMapping(runs: [run], coverage: input, clusters: clusters, carets: carets), fonts: self)
    }
}

struct OutlineRequest: Hashable {
    enum Slant { case normal, italic, oblique }
    let family: String
    let width: Double
    let weight: Double
    let slant: Slant

    init(_ font: FontRequest) {
        family = font.descriptor.families.first?.lowercased() ?? ""
        width = font.descriptor.width
        weight = font.descriptor.weight
        switch font.style {
        case .normal: slant = .normal
        case .italic: slant = .italic
        case .oblique: slant = .oblique
        }
    }
}

struct OutlineDeclaration {
    let node: Int
    let range: ClosedRange<UInt32>
    let width: Double
    let weight: Double
    let slant: OutlineRequest.Slant

    // Match width before style and weight. Between 400 and 500 search up to 500
    // first, then lighter faces, then weights above 500.
    func rank(for request: OutlineRequest) -> (Int, Double, Int, Int, Double) {
        // At or below normal, prefer narrower faces. Above normal, prefer wider.
        let preferred = request.width <= 1 ? width <= request.width : width >= request.width
        let alternative: OutlineRequest.Slant = request.slant == .oblique ? .italic : .oblique
        let style = slant == request.slant ? 0 : (slant == alternative ? 1 : 2)
        let target = request.weight
        let group: Int
        if target < 400 {
            group = weight <= target ? 0 : 1
        } else if target > 500 {
            group = weight >= target ? 0 : 1
        } else {
            group = weight > 500 ? 2 : (weight < target ? 1 : 0)
        }
        return (preferred ? 0 : 1, abs(width - request.width), style, group, abs(weight - target))
    }
}

private struct DocumentText: SVGTextProvider, SVGTextShaper {
    let faces: [OutlineRequest: SVGOutlineFont]
    let substitutions: [Range<Int>: (SVGOutlineFont, Int)]
    let fallback: any SVGTextShaper & Sendable

    func bidiOrder(_ text: String, rtl: Bool) throws -> [(level: UInt8, slot: Int)]? {
        try fallback.bidiOrder(text, rtl: rtl)
    }

    func shape(_ input: GraphicsCore.TextRange, font: FontRequest) throws -> TextBlob {
        try shape(input, font: font, policy: nil)
    }

    func shape(_ input: GraphicsCore.TextRange, font: FontRequest, bidi: SVGTextBidi) throws -> TextBlob {
        try shape(input, font: font, policy: bidi)
    }

    private func shape(_ input: GraphicsCore.TextRange, font: FontRequest, policy: SVGTextBidi?) throws -> TextBlob {
        if let (face, glyph) = substitutions[input.bounds],
           let blob = try face.shape(input, font: font, alternate: glyph) { return blob }
        if let face = faces[OutlineRequest(font)],
           let blob = try face.shape(input, font: font, policy: policy, shaper: fallback) { return blob }
        if let policy { return try fallback.shape(input, font: font, bidi: policy) }
        return try fallback.shape(input, font: font)
    }

    func layout(_ request: SVGTextRequest) throws -> SVGTextLayout {
        try request.positioned(shape(request.input, font: request.font))
    }
}

extension TextContent {
    // Shape from the end so a paint-only boundary can use the actual next
    // glyph (including a ligature), without merging paint or source ranges.
    func kernOutlineSpans(using provider: any SVGTextProvider, map: TextIndexMap, traversal: [Int]) throws {
        guard parts.count > 1, let document = provider as? DocumentText else { return }
        var following: (index: Int, glyph: UInt32)?
        for index in traversal.reversed() {
            let part = parts[index]
            let next = following
            following = nil
            guard part.font.orientation == .horizontal, !part.bidi.rightToLeft,
                  part.joined == nil, part.kerning == nil, part.font.features.values["kern"] != 0,
                  // A baseline reset still delimits a positioned span, even
                  // when its computed shift happens to equal its parent’s.
                  part.style["baseline-shift"] == nil,
                  !positions[part.range].contains(where: { $0.dx != nil || $0.dy != nil || $0.radians != nil }),
                  document.substitutions[part.range] == nil,
                  let face = document.faces[OutlineRequest(part.font)], face.hasKerning else { continue }
            try Task.checkCancellation()
            var glyph: UInt32?
            if let next, next.index == index + 1 {
                let other = parts[next.index]
                let position = positions[other.range.lowerBound]
                if part.range.upperBound == other.range.lowerBound, part.pathID == other.pathID,
                   position.x == nil, position.y == nil, part.canLigate(with: other) {
                    glyph = next.glyph
                }
            }
            let input = try map.range(part.range, in: .unicodeScalar)
            guard let blob = try face.shape(input, font: part.font, following: glyph, policy: part.bidi, shaper: document.fallback),
                  let first = blob.runs.first?.glyphs.first else { continue }
            parts[index].joined = blob
            following = (index, first.id.value)
        }
    }
}

extension SceneBuilder {
    // Resolve only declared, requested families through the existing resource
    // table. Unsupported ranges and incomplete runs stay with the host shaper.
    func documentTextProvider(for parts: [TextPart]) throws -> (any SVGTextProvider)? {
        guard let fallback = text as? (any SVGTextShaper & SVGTextProvider & SVGImageDecoder) else { return text }
        if outlineDeclarations == nil {
            var declarations = [String: [OutlineDeclaration]]()
            for node in document.nodes where node.name == "font-face" {
                let attrs = node.attributes
                guard let family = attrs["font-family"]?.lowercased(),
                      let range = Self.scalarRange(attrs["unicode-range"]) else { continue }
                let stretch = attrs["font-stretch"]?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? "normal"
                guard let width = CSSSyntax.fontWidth(stretch == "all" ? "normal" : stretch) else { continue }
                let weight: Double
                switch attrs["font-weight"]?.lowercased() {
                case "bold": weight = 700
                case nil, "normal", "all": weight = 400
                case let value?:
                    guard let number = Double(value), (1...1000).contains(number) else { continue }
                    weight = number
                }
                let slant: OutlineRequest.Slant
                switch attrs["font-style"]?.lowercased() {
                case "italic": slant = .italic
                case "oblique": slant = .oblique
                case nil, "normal", "all": slant = .normal
                default: continue
                }
                func add(_ id: Int) {
                    declarations[family, default: []].append(OutlineDeclaration(
                        node: id, range: range, width: width, weight: weight, slant: slant))
                }
                if let parent = node.parent, document.nodes[parent].name == "font" {
                    add(parent)
                } else {
                    for src in node.children where document.nodes[src].name == "font-face-src" {
                        for uri in document.nodes[src].children where document.nodes[uri].name == "font-face-uri" {
                            add(uri)
                        }
                    }
                }
            }
            outlineDeclarations = declarations
        }
        let declarations = outlineDeclarations ?? [:]
        var faces = [OutlineRequest: SVGOutlineFont]()
        for part in parts {
            let request = OutlineRequest(part.font)
            guard faces[request] == nil, let candidates = declarations[request.family] else { continue }
            try gradients.charge(candidates.count)
            for candidate in candidates.sorted(by: { $0.rank(for: request) < $1.rank(for: request) }) {
                let id = candidate.node
                if unavailableFonts.contains(id) { continue }
                if let cached = documentFonts[id] {
                    faces[request] = cached
                    break
                }
                guard let face = try outlineFont(candidate, scope: fallback.imageScope) else {
                    unavailableFonts.insert(id)
                    continue
                }
                documentFonts[id] = face
                faces[request] = face
                break
            }
        }
        // Resolve one local glyph only. Unsupported alternatives keep their
        // original text and go through the normal family fallback.
        func target(_ id: Int) -> Int? {
            guard let href = document.nodes[id].href, let ref = SVGTextReference(href),
                  ref.file == nil else { return nil }
            return document.ids[ref.fragment]
        }
        var substitutions = [Range<Int>: (SVGOutlineFont, Int)]()
        for part in parts where part.range.count == 1 && document.nodes[part.node].name == "altGlyph" {
            guard var id = target(part.node) else { continue }
            let node = document.nodes[id]
            if node.name == "altGlyphDef" {
                guard node.children.count == 1, let ref = node.children.first,
                      document.nodes[ref].name == "glyphRef", let glyph = target(ref) else { continue }
                id = glyph
            }
            guard document.nodes[id].name == "glyph", let parent = document.nodes[id].parent,
                  document.nodes[parent].name == "font", !unavailableFonts.contains(parent) else { continue }
            if documentFonts[parent] == nil {
                let attrs = document.nodes[parent].children.first { document.nodes[$0].name == "font-face" }
                guard let attrs, let range = Self.scalarRange(document.nodes[attrs].attributes["unicode-range"]),
                      let font = try SVGOutlineFont(document, index: parent, range: range,
                                                    scope: fallback.imageScope, budget: self) else {
                    unavailableFonts.insert(parent)
                    continue
                }
                documentFonts[parent] = font
            }
            if let face = documentFonts[parent] { substitutions[part.range] = (face, id) }
        }
        guard !faces.isEmpty || !substitutions.isEmpty else { return text }
        return DocumentText(faces: faces, substitutions: substitutions, fallback: fallback)
    }

    private func outlineFont(_ declaration: OutlineDeclaration, scope: SIMD2<UInt64>) throws -> SVGOutlineFont? {
        let id = declaration.node, node = document.nodes[id]
        if node.name == "font" {
            return try SVGOutlineFont(document, index: id, range: declaration.range, scope: scope, budget: self)
        }
        guard let href = node.href, let ref = SVGTextReference(href) else { return nil }
        let source: SVGDocument
        if let file = ref.file {
            let key = try SVGDocument.resourceKey(base: document.base(for: id), reference: file)
            do {
                guard let supplied = try suppliedSVGDocument(key) else { return nil }
                source = supplied
            } catch SVGError.invalidDocument { return nil }
        } else {
            source = document
        }
        guard let index = source.ids[ref.fragment] else { return nil }
        return try SVGOutlineFont(source, index: index, range: declaration.range, scope: scope, budget: self)
    }

    fileprivate static func scalarRange(_ value: String?) -> ClosedRange<UInt32>? {
        guard let value else { return 0...0x10FFFF }
        guard value.uppercased().hasPrefix("U+") else { return nil }
        let ends = value.dropFirst(2).split(separator: "-", omittingEmptySubsequences: false)
        guard (1...2).contains(ends.count), let first = UInt32(ends[0], radix: 16),
              let last = UInt32(ends[ends.count - 1], radix: 16), first <= last, last <= 0x10FFFF else { return nil }
        return first...last
    }
}
