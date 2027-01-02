import Foundation
import PDFObjectStore
@_spi(PDFRendering) @_spi(Rendering) import GraphicsCore

struct FontResource: Hashable {
    enum Kind: String { case font = "Font", graphicsState = "ExtGState" }
    let kind: Kind
    let name: String
}

struct StreamPattern {
    let fields: ResourceDict
    let source: ResourceStream?
    let resources: ResourceDict?
    let base: Affine2D
}

enum PatternFill {
    case unset, missing, selected(StreamPattern), weave(ready: Bool)
}

// Cache overrides that do not resolve a font or interpret a soft-mask Form.
private struct SimpleGraphicsState {
    private static let keys: Set<String> = ["Type", "BM", "AIS", "TK", "OP", "op", "OPM", "SA", "SMask", "CA", "ca"]
    private let blend: PDFPaintBlend?
    private let alphaIsShape, adjustStroke: Bool?
    private let strokeAlpha, fillAlpha: Double?
    private let clearsMask: Bool

    init?(_ fields: ResourceDict) throws {
        guard let entries = fields.storedValue.value.dictionary,
              entries.keys.allSatisfy(Self.keys.contains),
              entries["SMask"] == nil || name(fields, "SMask") == "None" else { return nil }
        var defaults = State()
        _ = try defaults.applyGraphicsState(fields, stencil: false)
        blend = entries["BM"] == nil ? nil : defaults.blend
        alphaIsShape = entries["AIS"] == nil ? nil : defaults.alphaIsShape
        adjustStroke = entries["SA"] == nil ? nil : defaults.adjustStroke
        if case .solid(let color) = defaults.stroke, entries["CA"] != nil { strokeAlpha = color.components.w }
        else { strokeAlpha = nil }
        if case .solid(let color) = defaults.fill, entries["ca"] != nil { fillAlpha = color.components.w }
        else { fillAlpha = nil }
        clearsMask = entries["SMask"] != nil
    }

    func apply(to state: inout State) throws {
        if let blend { state.blend = blend }
        if let alphaIsShape {
            if alphaIsShape && state.insideKnockout { throw PDFUnsupported("knockout alpha shape") }
            state.alphaIsShape = alphaIsShape
        }
        if let adjustStroke { state.adjustStroke = adjustStroke }
        if let strokeAlpha { try state.setGraphicsAlpha(strokeAlpha, stroking: true) }
        if let fillAlpha { try state.setGraphicsAlpha(fillAlpha, stroking: false) }
        if clearsMask { state.softMask = nil }
    }
}

struct State {
    var weaveAngle: Double?
    var fillPattern: PatternFill?
    var strokePattern: PatternFill?
    var ctm = Affine2D.identity
    var readingClip = Rect2D.infinite
    var intent = RasterProfile.Intent.relativeColorimetric
    var fillSpace = PaintSpace.gray, strokeSpace = PaintSpace.gray
    var fill = Brush.solid(try! SRGBA(0, 0, 0))
    var stroke = Brush.solid(try! SRGBA(0, 0, 0))
    var softMask: Int?
    var withinCMYKGroup = false
    var insideKnockout = false
    var alphaIsShape = false
    var clearKnockoutBackdrop = false
    var reserveKnockoutImageOpacity = false
    var knockoutMask: Interpreter.KnockoutMask?
    var adjustStroke = false
    var blend = PDFPaintBlend.normal
    mutating func lineParameter(_ key: String, _ value: Double) throws {
        switch key {
        case "LW":
            guard value >= 0 else { throw PDFUnsupported("negative stroke width") }
            width = value
        case "ML":
            guard value >= 1 else { throw PDFUnsupported("miter limit") }
            miter = value
        case "LC", "LJ":
            guard let n = Int(exactly: value), (0...2).contains(n) else { throw PDFUnsupported("cap/join") }
            if key == "LC" { cap = [.butt, .round, .square][n] }
            else { join = [.miter, .round, .bevel][n] }
        case "FL":
            guard (0...100).contains(value) else { throw PDFUnsupported("flatness") }
        case "SM":
            // As with flatness, keep the renderer's fixed precision.
            guard (0...1).contains(value) else { throw PDFUnsupported("smoothness") }
        default: throw PDFUnsupported("line parameter")
        }
    }

    mutating func setDash(_ values: [Double], phase: Double) throws {
        guard values.allSatisfy({ $0 >= 0 }), values.isEmpty || values.contains(where: { $0 > 0 }) else {
            throw PDFUnsupported("dash pattern")
        }
        dash = values
        self.phase = phase
    }

    // MVG uses the page's default output functions throughout. Accept only
    // resets and identity transfers. A version 2 key supersedes its legacy
    // counterpart even if the latter contains a custom function.
    private func deviceDefaults(_ d: ResourceDict, stencil: Bool) throws -> Int {
        var count = 0
        for (legacy, modern) in [("BG", "BG2"), ("UCR", "UCR2"), ("TR", "TR2")] {
            let old = has(d, legacy), new = has(d, modern)
            guard old || new else { continue }
            guard !stencil else { throw PDFUnsupported("color in Type 3 stencil") }
            count += old && new ? 2 : 1
            let key = new ? modern : legacy
            if new, name(d, key) == "Default" { continue }
            if legacy == "TR" {
                if name(d, key) == "Identity" { continue }
                if let functions = list(d, key), resourceCount(functions) == 4 {
                    for i in 0..<4 {
                        var value: String?
                        guard resourceName(functions, i, &value), let value,
                              value == "Identity" else { throw PDFUnsupported(key) }
                    }
                    continue
                }
            }
            throw PDFUnsupported(key)
        }
        if has(d, "HT") {
            guard !stencil, name(d, "HT") == "Default" else { throw PDFUnsupported("halftone") }
            count += 1
        }
        return count
    }

    mutating func applyGraphicsState(_ d: ResourceDict, stencil: Bool) throws -> (ResourceDict, Double)? {
        var keys = name(d, "Type") == "ExtGState" ? 1 : 0
        keys += try transparency(d)
        keys += try deviceDefaults(d, stencil: stencil)
        for key in ["LW", "LC", "LJ", "ML", "FL", "SM"] where has(d, key) {
            var n: Double = 0
            guard resourceNumber(d, key, &n), abs(n) < 1e8 else { throw PDFUnsupported(key) }
            try lineParameter(key, n)
            keys += 1
        }
        if has(d, "D") {
            let pair = try require(list(d, "D"), "dash array")
            var lengths: ResourceList?
            guard resourceCount(pair) == 2, resourceArray(pair, 0, &lengths),
                  let lengths, resourceCount(lengths) <= 65536 else { throw PDFUnsupported("dash array") }
            try setDash(numbers(lengths, resourceCount(lengths)), phase: number(pair, 1))
            keys += 1
        }
        if has(d, "RI") {
            intent = renderingIntent(try require(name(d, "RI"), "rendering intent"))
            keys += 1
        }
        if has(d, "SA") {
            var enabled = false
            guard resourceBoolean(d, "SA", &enabled) else {
                throw PDFUnsupported("automatic stroke adjustment")
            }
            adjustStroke = enabled
            keys += 1
        }
        var selected: (ResourceDict, Double)?
        if has(d, "Font") {
            let pair = try require(list(d, "Font"), "graphics state font")
            var font: ResourceDict?
            guard resourceCount(pair) == 2, resourceDictionary(pair, 0, &font), let font else {
                throw PDFUnsupported("graphics state font")
            }
            selected = (font, try number(pair, 1))
            keys += 1
        }
        for key in ["CA", "ca"] where has(d, key) {
            var alpha: Double = 0
            guard resourceNumber(d, key, &alpha) else { throw PDFUnsupported("alpha") }
            try setGraphicsAlpha(alpha, stroking: key == "CA")
            keys += 1
        }
        guard resourceCount(d) == keys else { throw PDFUnsupported("ExtGState") }
        return selected
    }

    mutating func setGraphicsAlpha(_ alpha: Double, stroking: Bool) throws {
        guard case .solid(let color) = stroking ? stroke : fill else { throw PDFUnsupported("alpha") }
        let v = color.components
        let brush = Brush.solid(try SRGBA(v.x, v.y, v.z, alpha))
        if stroking { stroke = brush } else { fill = brush }
    }

    var width = 1.0, miter = 10.0, dash = [Double](), phase = 0.0
    var cap = LineCap.butt, join = LineJoin.miter
    var font: PageFont?
    var fontResource = FontResource(kind: .font, name: "")
    var size = 0.0, spacing = 0.0, word = 0.0, horizontal = 1.0, rise = 0.0, leading = 0.0
    var textMode = 0
    var fillsText: Bool { fillSpace.marks && (textMode & 3 == 0 || textMode & 3 == 2) }
    var strokesText: Bool { strokeSpace.marks && (textMode & 3 == 1 || textMode & 3 == 2) }
    // A colored Type 3 procedure can select its own ink.
    var paintsText: Bool { font?.type3 != nil ? textMode != 3 : fillsText || strokesText }
    var affectsPage: Bool { paintsText || clipsText }
    var clipsText: Bool { textMode >= 4 }
}

func matrix(_ v: [Double]) throws -> Affine2D {
    let t = Affine2D(a: v[0], b: v[1], c: v[2], d: v[3], tx: v[4], ty: v[5])
    guard abs(t.a * t.d - t.b * t.c) > 1e-14 else { throw PDFUnsupported("singular matrix") }
    return t
}

final class Interpreter {
    var state = State()
    var pageRect = Rect2D.zero
    var shadingStops = 0
    var meshVertices = 0
    var meshPixelBudget = 64 << 20
    var calculatorBudget = 8 << 20
    var needsBackdrop = false
    var masks = [PDFSoftMask]()
    var transferBudget = PDFMaskTransfer.Budget()
    var maskDepth = 0
    var maskSamples = [ResourceStream: Data]()
    var stencilImages = [StencilImage: ImageID]()
    var procedureBounds = [ResourceStream: Rect2D]()
    var metricBytes = 0
    var procedures = [ResourceStream: Type3Font.Body]()
    var activeProcedures = Set<ResourceStream>()
    var type3Stencil: Bool?
    // Count every decoded glyph even when a CharProc hides its local text.
    private var expandedGlyphs = 0
    var textClips = [Int: [TextClipGlyph]]()
    var procedureRanges = [Int: Int]()
    var commands = [PageCommand]()
    var redactionCuts = [Rect2D]()
    private var knockoutCutBudget = 20_000_000
    var reading = false
    let layers: PageLayers
    var suppressedLayers = 0
    var corrections: CorrectionIndex?
    var movement: MovementIndex?
    var records = [ReadingGlyph]()
    var glyphCount: Int { reading ? records.count : glyphs.count }
    var glyphs = [PageGlyph]()
    var spans = [PageSpan]()
    var spanStreams = [Int: ResourceStream]()
    var spanImages = [Int: Rect2D]()
    var imageAreas = [ReadingImageArea]()
    private var enclosingImageSpan: Int?
    var images = [ImageResource]()
    var opaqueKnockoutImages = Set<ImageID>()
    var softKnockoutImages = Set<ImageID>()
    var hardKnockoutImages = Set<ImageID>()
    var strikes = [StrikeKey: Strike]()
    var strikeImages = [StrikePixels: ImageID]()
    let scope = SIMD2<UInt64>(.random(in: 0 ... .max), .random(in: 0 ... .max))
    var fonts = [ResourceDict: PageFont]()
    // One interpreter reads one immutable document revision.
    private var simpleGraphicsStates = [PDFObjectReference: SimpleGraphicsState]()
    private var compactFormColors = [CompactFormColorKey: Brush]()
    var profiles = [ResourceStream: PDFColorProfile]()
    var tintTransforms = [ResourceList: PDFTint]()
    var streamTints = [ResourceStream: [Int: PDFColorRamp]]()
    var indexedPaints = [ResourceList: PaintSpace]()
    var calibratedProfiles = [ResourceList: PDFColorProfile]()
    var profileBytes = 0
    var outlines = PageOutlines()
    var batches = [FontID: OutlineBatch]()
    var visiblePage: Rect2D?
    var omittedImageTiles: [Rect2D]? = []
    var omittedPathCount = 0
    var omittedImageCount = 0
    var omittedFormCount = 0
    var omittedGlyphCount = 0
    private var inkBounds = [FontID: [GlyphID: Rect2D]]()

    private func outsideImage(_ window: Rect2D) -> Bool {
        let t = state.ctm
        let box = Rect2D(x: 0, y: 0, width: 1, height: 1).applying(t)
        guard !box.intersects(window) else { return false }
        omittedImageCount += 1
        if t.a > 0, t.d < 0, t.b == 0, t.c == 0, case .solid(let color) = state.fill,
           color.components.w == 1, state.effectiveBlend == .normal {
            omittedImageTiles?.append(box)
        } else {
            omittedImageTiles = nil
        }
        return true
    }

    // Page paths already include the CTM. Use control bounds (no flattening)
    // and a conservative projection of the pen, including joins and caps.
    private func outsideWindow(_ path: PathBuffer2D, stroke: Bool) throws -> Bool {
        guard let visiblePage, !path.isEmpty else { return false }
        var box = try path.boundingBoxOfPath
        if stroke {
            guard state.width > 0, !state.adjustStroke else { return false }
            let t = state.ctm
            let radius = state.width * (state.join == .miter ? max(2, state.miter) : 2)
            box = box.insetBy(dx: -radius * hypot(t.a, t.c), dy: -radius * hypot(t.b, t.d))
        }
        return box.minX > visiblePage.maxX || box.maxX < visiblePage.minX ||
            box.minY > visiblePage.maxY || box.maxY < visiblePage.minY
    }

    var imageSource: PageImageSource?
    let cache: PageFontCache
    let page: ResourcePage
    let scale: Size2D?
    let isScreenRender: Bool
    let imageBudget: (pageBytes: Int, maskedPreviewPixels: Int)
    var remainingImageBytes: Int { imageBudget.pageBytes - imageBytes }
    private let greekingThreshold: Double
    enum Sampling { case none, low, standard }
    let imageQuality: Sampling
    init(cache: PageFontCache, page: ResourcePage, scale: Size2D?, printing: Bool = false,
         displayZoom: Double? = nil, screenPixels: Size2D? = nil) {
        let screen = !printing && scale != nil
        isScreenRender = screen
        #if os(macOS)
        imageBudget = screen ? (128 << 20, 16 << 20) : (64 << 20, 4 << 20)
        #elseif os(iOS)
        // Only grow the scene budget when the requested raster exceeds the
        // preview cap and the device can accommodate the larger image layers.
        let highResolution = screen && ProcessInfo.processInfo.physicalMemory >= 8 << 30 &&
            screenPixels.map { $0.width * $0.height > Double(4 << 20) } == true
        imageBudget = highResolution ? (128 << 20, 16 << 20) : (64 << 20, 4 << 20)
        #else
        imageBudget = (64 << 20, 4 << 20)
        #endif
        greekingThreshold = screen ? PDFPageDrawing.greekingThreshold : 0
        switch screen ? PDFPageDrawing.imageQuality : .default {
        case .none: imageQuality = .none
        case .low: imageQuality = .low
        default: imageQuality = .standard
        }
        layers = PageLayers(page, printing: printing, displayZoom: displayZoom)
        self.cache = cache
        self.page = page
        self.scale = scale
    }
    var inlineFilterBudget = 256 << 20
    var previewingAppearance = false
    // Share the old combined work ceiling across all nested streams. A rectangle
    // expands to five path elements, so the previous 400k rectangles remain valid.
    private var pathUnits = 2_000_000
    private var otherOperators = 400_000
    var tileCount = 0, ordinal = 0, segments = 0, imageBytes = 0, sourcePixels = 0, fontBytes = 0, contentBytes = 0

    func run(_ data: Data, _ resources: ResourceDict?, depth: Int, formStream: ResourceStream? = nil, generated: Bool = false,
             windowed: Bool = false) throws {
        contentBytes += data.count
        guard contentBytes <= 64 << 20 else { throw PDFUnsupported("expanded Form budget") }
        guard depth <= 16 else { throw PDFUnsupported("Form depth") }
        try data.withUnsafeBytes { bytes in
            if isScreenRender, formStream != nil, !generated, !reading, !previewingAppearance,
               type3Stencil == nil, redactionCuts.isEmpty, corrections == nil, movement == nil,
               (!windowed || visiblePage == nil), let resources,
               let form = CompactForm(bytes, transform: state.ctm), try record(form, resources: resources) {
                return
            }
            try interpret(bytes, resources, depth: depth, formStream: formStream, generated: generated, windowed: windowed)
        }
    }

    private func record(_ form: CompactForm, resources: ResourceDict) throws -> Bool {
        // The regular interpreter validates indirect graphics states on first use.
        guard let states = dict(resources, "ExtGState"),
              let reference = states.storedValue.value.dictionary?[form.graphicsState]?.reference,
              let graphicsState = simpleGraphicsStates[reference] else { return false }
        let saved = state
        defer { state = saved }
        let colorKey = CompactFormColorKey(form, resources: resources, state: state)
        if let colorKey, let fill = compactFormColors[colorKey] {
            state.fill = fill
            state.fillPattern = nil
        } else {
            guard !isPatternSpace(form.colorSpace, resources: resources) else { return false }
            let space = try paintSpace(form.colorSpace, resources: resources, forPainting: true)
            guard space.count == 1, space.marks else { return false }
            try state.setPaint(space, values: nil, stroking: false)
            try state.setPaint(space, values: [form.tint], stroking: false)
            if let colorKey, compactFormColors.count < 64 { compactFormColors[colorKey] = state.fill }
        }
        try graphicsState.apply(to: &state)
        if ordinal >> 8 != (ordinal + form.operators) >> 8 { try Task.checkCancellation() }
        ordinal += form.operators
        pathUnits -= form.geometryUnits
        otherOperators -= form.stateOperators
        guard ordinal <= 1_200_000, otherOperators >= 0 else { throw PDFUnsupported("operation budget") }
        guard pathUnits >= 0 else { throw PDFUnsupported("path operation budget") }
        commands.append(.save)
        commands.append(.clip(form.clip, .nonZero))
        for _ in 0..<form.transformSaves { commands.append(.save) }
        try appendPaint(.path(form.outline, Paint(fill: state.fill, rule: form.rule)))
        for _ in 0...form.transformSaves { commands.append(.restore) }
        return true
    }

    private func selectFont(_ d: ResourceDict, size: Double, resource: FontResource) throws {
        if fonts[d] == nil {
            guard fonts.count < 64 else { throw PDFUnsupported("font budget") }
            let loaded = try cache.load(d, page: page)
            if reading { try loaded.loadUnicode(d) }
            fontBytes += loaded.byteCount
            guard fontBytes <= 64 << 20 else { throw PDFUnsupported("font byte budget") }
            fonts[d] = loaded
        }
        state.font = fonts[d]
        state.fontResource = resource
        state.size = size
    }

    private func interpret(_ bytes: UnsafeRawBufferPointer, _ resources: ResourceDict?, depth: Int, formStream: ResourceStream?, generated: Bool,
                           windowed: Bool) throws {
        // Only the page and ordinary Form invocations share the page window.
        // Pattern cells, Type 3 procedures and mask lists can be replayed elsewhere.
        var window: Rect2D? {
            guard windowed, maskDepth == 0, !state.insideKnockout, state.softMask == nil else { return nil }
            return visiblePage
        }
        let patternBase = state.ctm
        var lexer = Lexer(data: bytes)
        var args = [Operand]()
        var stack = [State]()
        var path = PathBuffer2D()
        var pendingPathUnits = 0
        var clip: FillRule?
        var text = Affine2D.identity
        var line = text
        var inside = false
        // All clipping glyphs in one text object form a single nonzero
        // path. Intersect with the graphics clip only at ET.
        var textClip: PathBuffer2D?
        var clipGlyphs = [TextClipGlyph]()
        var marked = [(span: Int, suppressed: Int)]()
        if reading, let formStream, let info = resourceDictionary(formStream),
           let box = list(info, "BBox") {
            let b = try numbers(box, 4)
            let rect = Rect2D(x: b[0], y: b[1], width: b[2] - b[0], height: b[3] - b[1])
            state.readingClip = state.readingClip.intersection(rect.applying(state.ctm))
        }
        func imageSpan() -> Int? {
            guard !marked.contains(where: { spans[$0.span].tag == "Artifact" }) else { return nil }
            return marked.last(where: { spans[$0.span].mcid != nil })?.span ?? enclosingImageSpan
        }
        func recordImage() {
            guard reading else { return }
            if case .solid(let color) = state.fill, color.components.w == 0 { return }
            let bounds = Rect2D(x: 0, y: 0, width: 1, height: 1).applying(state.ctm).intersection(state.readingClip)
            guard !bounds.isEmpty, !bounds.isInfinite else { return }
            let m = state.ctm
            if m.a * m.d != m.b * m.c, let inverse = try? Geometry64.inverse(m),
               let rect = try? Geometry64.checked(bounds) {
                imageAreas.append(ReadingImageArea(bounds: rect, inverse: inverse))
            }
            if let index = imageSpan() { spanImages[index] = (spanImages[index] ?? .null).union(bounds) }
        }
        // Marked content does not save the graphics state. Suppress painting
        // and extraction while continuing to execute state and cursor changes.
        var hiddenAt: Int?
        var mirror: (span: Int, start: Int, ordinal: Int, operand: Operand?, quote: QuotedText?)?
        func move(_ x: Double, _ y: Double) {
            line = line.translatedBy(x: x, y: y)
            text = line
        }
        func show(_ items: [Operand]) throws {
            if (state.fillPattern != nil && state.fillsText) || (state.strokePattern != nil && state.strokesText) {
                throw PDFUnsupported("pattern text")
            }
            guard inside, let font = state.font else { throw PDFUnsupported("text state") }
            let basis = font.outlineTransform.concatenating(Affine2D(
                a: state.size * state.horizontal, b: 0, c: 0, d: -state.size, tx: 0, ty: state.rise
            )).concatenating(text).concatenating(state.ctm)
            let ppem = basis.d * (scale?.height ?? 0)
            // Hint upright glyphs in either writing mode. Preserve continuous placement
            // for rotations, extreme zoom, and the unscaled semantic program.
            let vertical = font.verticalMetrics != nil
            let clips = state.clipsText && font.type3 == nil
            let vector = clips || state.strokesText
            let upright = font.subfonts == nil && !vector && basis.b == 0 && basis.c == 0 && basis.a > 0 && ppem > 0 && ppem <= 64
            let darken = font.darkFace != nil && upright
            // System faces share a scope, embedded subsets each own a distinct scope.
            let instance = darken ? try require(font.darkFace).instance : font.instance
            let face = FontID(scope: scope, instance: instance)
            let visible = hiddenAt == nil && state.paintsText
                && state.size != 0 && state.horizontal != 0
            let inkWindow = visible && !vector && font.type3 == nil ? window : nil
            let cidWindow = inkWindow != nil && !font.simple && font.subfonts == nil
                ? WindowCID(font, darken: darken) : nil
            let toPage = text.concatenating(state.ctm)
            // Compare the transformed em, not the glyph height. Keep clipping,
            // stroked text and knockout geometry on the original outline path.
            let placeholder: Brush?
            if greekingThreshold > 0, let scale, visible, !reading, !vector, !state.insideKnockout,
               font.type3 == nil, case .solid(let color) = state.fill,
               abs(state.size) * hypot(toPage.c * scale.width, toPage.d * scale.height) <= greekingThreshold {
                let c = color.components
                placeholder = .solid(try SRGBA(c.x, c.y, c.z, c.w / 3))
            } else {
                placeholder = nil
            }
            let batch: OutlineBatch?
            // A knockout group can need outlines at group close, before the
            // page's deferred CID batch resolves. Keep screen hinting intact.
            if placeholder == nil, visible, !vector, !state.insideKnockout, scale != nil, !font.simple, inkWindow == nil {
                if batches[face] == nil { batches[face] = OutlineBatch(font, darken: darken) }
                batch = batches[face]
            } else {
                batch = nil
            }
            let linear = Affine2D(a: basis.a, b: basis.b, c: basis.c, d: basis.d, tx: 0, ty: 0)
            var blocks = [PathElement2D]()
            var ink = [PositionedGlyph]()
            func flushInk() throws {
                if let placeholder, !blocks.isEmpty {
                    try appendDrawing(.path(blocks, Paint(fill: placeholder)), space: nil)
                    blocks = []
                }
                guard !ink.isEmpty else { return }
                defer { ink = [] }
                outlines.faces[face] = FontFace(id: face, metrics: font.metrics)
                let run = try GlyphRun(
                    font: face, fontSize: 1, glyphs: ink, orientation: vertical ? .verticalRightToLeft : .horizontal,
                    runToUser: Affine2D(a: 1, b: 0, c: 0, d: 1, tx: 0, ty: 0))
                let stroke = state.strokesText
                let pen = stroke ? try strokeStyle() : nil
                var fill = state.fillsText ? state.fill : nil
                if state.insideKnockout, stroke, let brush = fill {
                    try appendDrawing(.text(run, Paint(fill: brush)), space: nil)
                    fill = nil
                }
                let paint = try Paint(fill: fill, stroke: stroke ? state.stroke : nil, style: pen?.style)
                try appendDrawing(.text(run, paint), space: pen?.space)
            }
            for item in items {
                switch item {
                case .value(let n):
                    let shift = -n / 1000 * state.size
                    text = text.translatedBy(x: vertical ? 0 : shift * state.horizontal, y: vertical ? shift : 0)
                case .bytes(let bytes):
                    var i = 0
                    while i < bytes.count {
                        let code = try font.nextCode(bytes, at: &i)
                        if let corrections, font.indexedSimpleCFF, font.widths[code] == nil {
                            corrections.allowsCFFRepair = false
                        }
                        if expandedGlyphs % 256 == 0 { try Task.checkCancellation() }
                        guard expandedGlyphs < 50_000 else { throw PDFUnsupported("glyph budget") }
                        expandedGlyphs += 1
                        let metric = font.verticalMetric(for: code)
                        let textPlacement = Affine2D(
                            a: state.size * state.horizontal, b: 0, c: 0, d: -state.size,
                            tx: -(metric?.x ?? 0) * state.size * state.horizontal / 1000,
                            ty: state.rise - (metric?.y ?? 0) * state.size / 1000
                        ).concatenating(text).concatenating(state.ctm)
                        let advance = (metric?.advance ?? font.width(for: code)) * state.size / 1000
                            + state.spacing + (font.isWordSpace(code) ? state.word : 0)
                        let dx = vertical ? 0 : advance * state.horizontal
                        let dy = vertical ? advance : 0
                        text = text.translatedBy(x: dx, y: dy)
                        // Optional content suppresses paint and extraction, but
                        // clipping is graphics state. Accumulate hidden outlines
                        // with the visible ones until ET installs their union.
                        if hiddenAt != nil, reading || !clips { continue }
                        if reading {
                            let width = font.width(for: code) / 1000
                            let quad = try type3Selection(font, code: code, text: textPlacement, visible: visible)
                            records.append(try ReadingGlyph(text: font.text(code), face: font.readingFace, transform: textPlacement, width: width,
                                ascent: font.metrics.ascent, descent: font.metrics.descent, visible: visible, vertical: metric, glyphQuad: quad))
                            continue
                        }
                        // PDF widths, descriptor metrics and text advances are already in text space.
                        var t = font.outlineTransform.concatenating(textPlacement)
                        if let type3 = font.type3 {
                            if visible {
                                try drawProcedure(font, type3, code: code, transform: t, resources: resources, depth: depth)
                            }
                            glyphs.append(PageGlyph(code: code, id: GlyphID(UInt32(code)), transform: t, visible: visible))
                            continue
                        }
                        if font.source == nil || (!state.affectsPage && font.hasNamedOutlines) {
                            guard !state.affectsPage else { throw PDFUnsupported("visible text requires glyph outlines") }
                            glyphs.append(PageGlyph(code: CIDEncoding.raw(code), id: GlyphID(UInt32(font.cidEncoding?.cid(code) ?? code)), transform: t, visible: false))
                            continue
                        }
                        let id: GlyphID
                        let outline: [PathElement2D]?
                        if let cidWindow, let inkWindow {
                            guard let hit = try cidWindow.lookup(code, bytes: bytes, after: i,
                                                                 transform: t, window: inkWindow) else {
                                omittedGlyphCount += 1
                                omittedImageTiles = nil
                                continue
                            }
                            (id, outline) = hit
                        } else {
                            (id, outline) = try font.glyph(code, darken: darken, batch: batch)
                        }
                        var glyphLinear = linear
                        if let subfonts = font.subfonts {
                            let gid = Int(id.value)
                            guard gid < subfonts.selection.count else { throw PDFUnsupported("CFF FDSelect glyph") }
                            let selected = subfonts.matrices[Int(subfonts.selection[gid])]
                            t = selected.concatenating(textPlacement)
                            glyphLinear = Affine2D(a: t.a, b: t.b, c: t.c, d: t.d, tx: 0, ty: 0)
                        }
                        // Advance and TJ adjustments precede culling. Widths alone
                        // cannot bound overhangs or glyphs with negative bearings.
                        if cidWindow == nil, let inkWindow, let outline, !outline.isEmpty {
                            let bounds: Rect2D
                            if let cached = inkBounds[face]?[id] {
                                bounds = cached
                            } else {
                                bounds = try PDFContour(outline).boundingBox
                                inkBounds[face, default: [:]][id] = bounds
                            }
                            if !bounds.applying(t).intersects(inkWindow) {
                                omittedGlyphCount += 1
                                omittedImageTiles = nil
                                continue
                            }
                        }
                        segments += outline?.count ?? 0
                        guard segments <= 1_500_000 else { throw PDFUnsupported("outline budget") }
                        if hiddenAt == nil {
                            glyphs.append(PageGlyph(code: CIDEncoding.raw(code), id: id, transform: t, visible: visible))
                        }
                        if placeholder != nil, let outline, !outline.isEmpty {
                            let box: Rect2D
                            if let cached = inkBounds[face]?[id] {
                                box = cached
                            } else {
                                box = try PDFContour(outline).boundingBox
                                inkBounds[face, default: [:]][id] = box
                            }
                            func corner(_ x: Double, _ y: Double) -> Point2D {
                                Point2D(x: x * t.a + y * t.c + t.tx, y: x * t.b + y * t.d + t.ty)
                            }
                            blocks.append(.move(corner(box.minX, box.minY)))
                            blocks.append(.line(corner(box.maxX, box.minY)))
                            blocks.append(.line(corner(box.maxX, box.maxY)))
                            blocks.append(.line(corner(box.minX, box.maxY)))
                            blocks.append(.close)
                            continue
                        }
                        var clipOutline = outline
                        var bitmapBounds: Rect2D?
                        // Screen fills can choose their strike at replay time. For clipping,
                        // stroking and native export freeze its pixels and geometry together.
                        let freezeBitmap = outline == nil && (vector || scale == nil) && (visible || clips)
                        if freezeBitmap {
                            try flushInk()
                            let source = try require(font.source)
                            outlines.faces[face] = FontFace(id: face, metrics: font.metrics)
                            outlines.strikes[face, default: .init(source: source, glyphs: [])].glyphs.insert(id)
                            let bitmap = try strike(id, face: face, transform: t, needsContour: vector)
                            clipOutline = bitmap.contour
                            segments += clipOutline?.count ?? 0
                            guard segments <= 1_500_000 else { throw PDFUnsupported("bitmap contour budget") }
                            let first = commands.count
                            if let image = bitmap.image {
                                let placement = bitmap.placement.concatenating(t)
                                bitmapBounds = Rect2D(x: 0, y: 0, width: 1, height: 1).applying(placement)
                                if visible, state.fillsText {
                                    guard case .solid(let color) = state.fill else { throw PDFUnsupported("bitmap fill") }
                                    try appendPaint(.image(image, Geometry64.checked(placement), false),
                                                    opacity: color.components.w)
                                }
                            }
                            if visible, state.strokesText, let contour = bitmap.contour, !contour.isEmpty {
                                let path = try Geometry64.apply(Geometry64.checked(t), to: contour)
                                let pen = try strokeStyle()
                                let paint = try Paint(fill: nil, stroke: state.stroke, style: pen.style)
                                try appendDrawing(.path(path, paint), space: pen.space)
                            }
                            // Redact fill and stroke together, including their transparency groups.
                            if commands.count > first, scale == nil, type3Stencil == nil {
                                procedureRanges[first] = commands.count
                            }
                        }
                        if clips, let outline = clipOutline {
                            if textClip == nil { textClip = PathBuffer2D() }
                            if !outline.isEmpty {
                                let glyph = try Geometry64.apply(Geometry64.checked(t), to: outline)
                                textClip?.append(contentsOf: glyph)
                                // A clip is a union of glyphs, not a single character.
                                // Only semantic replay needs the individual outlines.
                                if scale == nil {
                                    let pen = visible && state.strokesText ? try strokeStyle() : nil
                                    clipGlyphs.append(TextClipGlyph(bitmapBounds: bitmapBounds,
                                                                    path: glyph,
                                                                    pen: pen?.style, space: pen?.space))
                                }
                            }
                        }
                        if visible && !freezeBitmap && outline?.isEmpty != true {
                            // A later knockout can carve a readable silhouette into
                            // earlier paint. Remove hit glyphs before that operation,
                            // using the same bounds as the native redaction writer.
                            if state.insideKnockout, !redactionCuts.isEmpty, let outline {
                                knockoutCutBudget -= redactionCuts.count
                                guard knockoutCutBudget >= 0 else { throw PDFUnsupported("knockout cut budget") }
                                let path = try PDFContour(outline).transformed(t)
                                var bounds = path.boundingBoxOfPath
                                if state.strokesText {
                                    let pen = try strokeStyle()
                                    bounds = try bounds.union(strokePath(path, pen.style, pen.space).boundingBoxOfPath)
                                }
                                if redactionCuts.contains(where: { $0.intersects(bounds) }) { continue }
                            }
                            if let outline {
                                outlines.paths[face, default: [:]][id] = outline
                            } else if batch == nil, let source = font.source {
                                outlines.strikes[face, default: .init(source: source, glyphs: [])].glyphs.insert(id)
                            }
                            // Quantize only the raster origin in absolute page pixels.
                            // Never feed it into TJ advancement, selection or tile origins.
                            var position = Point2D(x: t.tx, y: t.ty)
                            if upright, let scale {
                                // Smaller text needs finer sampling. Cap the phase
                                // table for thumbnail-scale type.
                                let phases = min(8, ceil(32 / ppem))
                                let rows = min(4, ceil(8 / ppem)) * scale.height
                                let grid = scale.width * phases
                                position = Point2D(
                                    x: floor(t.tx * grid + 1e-9) / grid,
                                    y: ceil(t.ty * rows - 1e-9) / rows)
                            }
                            ink.append(
                                PositionedGlyph(
                                    id: id, position: position,
                                    advance: Point2D(
                                        x: dx * toPage.a + dy * toPage.c,
                                        y: dx * toPage.b + dy * toPage.d), transform: glyphLinear))
                        }
                    }
                default: throw PDFUnsupported("TJ item")
                }
            }
            try flushInk()
        }
        func arity(_ n: Int) throws {
            guard args.count == n else { throw PDFUnsupported("operand count") }
        }
        func nums(_ n: Int) throws -> [Double] {
            try arity(n)
            return try args.map { try $0.scalar() }
        }
        func one() throws -> Double { try nums(1)[0] }
        func point(_ v: [Double], _ i: Int) -> Point2D { Point2D(x: v[i], y: v[i + 1]).applying(state.ctm) }
        var compatibilityDepth = 0
        var operandStart = 0, firstEnd = 0, secondEnd = 0
        while let token = try lexer.next() {
            guard case .op(let op) = token else {
                guard args.count < 64 else { throw PDFUnsupported("operand budget") }
                args.append(token)
                if args.count == 1 { firstEnd = lexer.i }
                if args.count == 2 { secondEnd = lexer.i }
                continue
            }
            var quote: QuotedText?
            let firstGlyph = glyphCount
            let beforeText = text
            let start = operandStart
            operandStart = lexer.i
            ordinal += 1
            if ordinal % 256 == 0 { try Task.checkCancellation() }
            guard ordinal <= 1_200_000 else { throw PDFUnsupported("operation budget") }
            switch op {
            case "m", "l", "c", "v", "y", "h", "re":
                let units = op == "re" ? 5 : 1
                pathUnits -= units
                pendingPathUnits += units
                guard pathUnits >= 0 else { throw PDFUnsupported("path operation budget") }
            case "cm", "w", "M", "J", "j", "g", "G", "rg", "RG",
                 "Tc", "Tw", "Tz", "Ts", "TL", "Tr", "Tm", "Td", "TD", "T*":
                // Fixed-size state updates do not grow the recorded command list.
                break
            case "n" where clip == nil:
                break
            default:
                otherOperators -= 1
                guard otherOperators >= 0 else { throw PDFUnsupported("operation budget") }
            }
            // Keep the large operator switch off the recursive Form and soft-mask
            // call stack, including in unoptimized builds on cooperative threads.
            @inline(never) func applyLocalOperator() throws {
                switch op {
                case "BX":
                    try arity(0)
                    guard compatibilityDepth < 128 else { throw PDFUnsupported("compatibility depth") }
                    compatibilityDepth += 1
                case "EX":
                    try arity(0)
                    guard compatibilityDepth > 0 else { throw PDFUnsupported("unbalanced EX") }
                    compatibilityDepth -= 1
                case "MP", "DP":
                    try arity(op == "MP" ? 1 : 2)
                    _ = try args[0].key()
                    if op == "DP" {
                        switch args[1] {
                        case .name, .properties: break
                        default: throw PDFUnsupported("marked point properties")
                        }
                    }
                case "i":
                    // Flatness is a device hint. MVG chooses its own curve subdivision.
                    try state.lineParameter("FL", one())
                case "q":
                    try arity(0)
                    guard stack.count < 128 else { throw PDFUnsupported("stack depth") }
                    stack.append(state)
                    commands.append(.save)
                case "Q":
                    try arity(0)
                    state = try require(stack.popLast(), "unbalanced Q")
                    commands.append(.restore)
                case "cm": state.ctm = try matrix(nums(6)).concatenating(state.ctm)
                case "w": try state.lineParameter("LW", one())
                case "M": try state.lineParameter("ML", one())
                case "J": try state.lineParameter("LC", one())
                case "j": try state.lineParameter("LJ", one())
                case "d":
                    try arity(2)
                    guard case .array(let a) = args[0] else { throw PDFUnsupported("dash") }
                    try state.setDash(a.map { try $0.scalar() }, phase: args[1].scalar())
                case "ri":
                    try arity(1)
                    state.intent = renderingIntent(try args[0].key())
                case "cs", "CS":
                    try arity(1)
                    let key = try args[0].key()
                    if op == "cs", depth == 1, state.weaveAngle != nil, key == "CS2",
                       resources.flatMap({ dict($0, "ColorSpace") }).map({ has($0, key) }) != true,
                       resources.flatMap({ dict($0, "Pattern") }).map({ has($0, "P1") }) != true {
                        state.fillPattern = .weave(ready: false)
                        break
                    }
                    let stroking = op == "CS"
                    if isPatternSpace(key, resources: resources) {
                        try state.setPaint(.gray, values: nil, stroking: stroking)
                        if stroking { state.strokePattern = .unset }
                        else { state.fillPattern = .unset }
                        break
                    }
                    let space = try paintSpace(key, resources: resources, forPainting: true)
                    try state.setPaint(space, values: nil, stroking: stroking)
                case "sc", "SC", "scn", "SCN":
                    let stroking = op == "SC" || op == "SCN"
                    if !stroking, case .weave = state.fillPattern {
                        try arity(4)
                        guard op == "scn", try args[3].key() == "P1" else { throw PDFUnsupported("weave paint") }
                        try state.setPaint(.rgb, values: args.prefix(3).map { try $0.scalar() }, stroking: false)
                        state.fillPattern = .weave(ready: true)
                        break
                    }
                    if (stroking ? state.strokePattern : state.fillPattern) != nil {
                        try arity(1)
                        guard op == (stroking ? "SCN" : "scn") else { throw PDFUnsupported("pattern operator") }
                        let key = try args[0].key()
                        guard let table = resources.flatMap({ dict($0, "Pattern") }), has(table, key) else {
                            // Some stamp appearances omit the background resource.
                            // Preserve their border and lettering in screen previews.
                            guard previewingAppearance else { throw PDFUnsupported("pattern resource") }
                            if stroking { state.strokePattern = .missing }
                            else { state.fillPattern = .missing }
                            break
                        }
                        let source = stream(table, key)
                        let fields = try require(dict(table, key) ?? source.flatMap { resourceDictionary($0) }, "pattern")
                        let selected = PatternFill.selected(StreamPattern(fields: fields, source: source,
                            resources: resources, base: patternBase))
                        if stroking { state.strokePattern = selected }
                        else { state.fillPattern = selected }
                        break
                    }
                    let space = stroking ? state.strokeSpace : state.fillSpace
                    try state.setPaint(space, values: nums(space.count), stroking: stroking)
                case "g", "G", "rg", "RG", "k", "K":
                    let space: PaintSpace
                    switch op {
                    case "g", "G": space = .gray
                    case "rg", "RG": space = .rgb
                    default: space = .profile(.deviceCMYK)
                    }
                    try state.setPaint(space, values: nums(space.count), stroking: op == op.uppercased())
                case "m": path.move(to: point(try nums(2), 0))
                case "l": path.addLine(to: point(try nums(2), 0))
                case "c", "v", "y":
                    let v = try nums(op == "c" ? 6 : 4)
                    let end = point(v, v.count - 2)
                    path.addCurve(
                        to: end, control1: op == "v" ? path.currentPoint : point(v, 0),
                        control2: op == "y" ? end : point(v, v.count - 4))
                case "h":
                    try arity(0)
                    path.closeSubpath()
                case "re":
                    let v = try nums(4)
                    for (i, p) in [(0.0, 0.0), (v[2], 0), (v[2], v[3]), (0, v[3])].enumerated() {
                        let q = Point2D(x: v[0] + p.0, y: v[1] + p.1).applying(state.ctm)
                        if i == 0 { path.move(to: q) } else { path.addLine(to: q) }
                    }
                    path.closeSubpath()
                case "W", "W*":
                    try arity(0)
                    clip = op == "W" ? .nonZero : .evenOdd
                case "n", "f", "F", "f*", "B", "B*", "b", "b*", "S", "s":
                    try arity(0)
                    if op == "n", clip == nil {
                        // Discard only this stream's pending geometry. W n and
                        // W* n must still record a clip, even for an empty path.
                        pathUnits += pendingPathUnits
                        pendingPathUnits = 0
                        if !path.isEmpty { path = PathBuffer2D() }
                        break
                    }
                    pendingPathUnits = 0
                    if op.hasPrefix("b") || op == "s" { path.closeSubpath() }
                    let stroke = state.strokeSpace.marks && !op.lowercased().hasPrefix("f")
                    let fill = state.fillSpace.marks && op.lowercased() != "s"
                    // W/W* must survive even when the corresponding paint is outside.
                    if window != nil, clip == nil, try outsideWindow(path, stroke: stroke) {
                        omittedPathCount += 1
                        omittedImageTiles = nil
                        path = PathBuffer2D()
                        break
                    }
                    let elements = path.elements
                    if hiddenAt == nil, op != "n", !elements.isEmpty, fill || stroke {
                        let pen = stroke ? try strokeStyle() : nil
                        let rule: FillRule = op.hasSuffix("*") ? .evenOdd : .nonZero
                        // Reserve separate command slots before recording clip
                        // and glyph indices. The stroke can knock out its fill.
                        var solid = fill
                        if fill, let pattern = state.fillPattern {
                            switch pattern {
                            case .unset: throw PDFUnsupported("unset pattern")
                            case .missing: break
                            case .selected, .weave:
                                commands.append(.save)
                                commands.append(.clip(elements, rule))
                                if case .selected(let selected) = pattern {
                                    try fillPattern(selected, bounds: path.boundingBoxOfPath, depth: depth)
                                } else {
                                    guard case .weave(true) = pattern, let angle = state.weaveAngle else {
                                        throw PDFUnsupported("unset weave")
                                    }
                                    try fillWeave(bounds: path.boundingBoxOfPath, base: patternBase.rotated(by: angle))
                                }
                                commands.append(.restore)
                            }
                            solid = false
                        }
                        let strokePattern = stroke ? state.strokePattern : nil
                        let solidStroke = stroke && strokePattern == nil
                        let separate = state.insideKnockout && solid && solidStroke
                        if separate {
                            try appendDrawing(.path(elements, Paint(fill: state.fill, rule: rule)), space: nil)
                        }
                        if solid || solidStroke {
                            let paint = try Paint(fill: solid && !separate ? state.fill : nil, rule: rule,
                                                  stroke: solidStroke ? state.stroke : nil, style: solidStroke ? pen?.style : nil)
                            try appendDrawing(.path(elements, paint), space: solidStroke ? pen?.space : nil)
                        }
                        if let strokePattern, let pen {
                            switch strokePattern {
                            case .selected(let pattern):
                                let outline = try strokeOutline(elements, pen.style, pen.space, budget: &pathUnits)
                                try strokeWithPattern(pattern, outline: outline, depth: depth)
                            case .missing: break
                            default: throw PDFUnsupported("unset stroke pattern")
                            }
                        }
                    }
                    if let clip {
                        if reading { state.readingClip = try state.readingClip.intersection(path.boundingBoxOfPath) }
                        commands.append(.clip(elements, clip))
                    }
                    path = PathBuffer2D()
                    clip = nil
                case "BT":
                    try arity(0)
                    guard !inside else { throw PDFUnsupported("nested BT") }
                    inside = true
                    text = .identity
                    line = .identity
                case "ET":
                    try arity(0)
                    guard inside else { throw PDFUnsupported("ET") }
                    inside = false
                    if let accumulated = textClip {
                        if !clipGlyphs.isEmpty {
                            textClips[commands.count] = clipGlyphs
                            clipGlyphs = []
                        }
                        commands.append(.clip(accumulated.elements, .nonZero))
                        textClip = nil
                    }
                case "Tf":
                    try arity(2)
                    let resource = try args[0].key()
                    let d = try require(dict(require(dict(require(resources), "Font")), resource), "font resource")
                    try selectFont(d, size: args[1].scalar(), resource: FontResource(kind: .font, name: resource))
                case "Tc": state.spacing = try one()
                case "Tw": state.word = try one()
                case "Tz": state.horizontal = try one() / 100
                case "Ts": state.rise = try one()
                case "TL": state.leading = try one()
                case "Tr":
                    guard let mode = Int(exactly: try one()), (0...7).contains(mode) else {
                        throw PDFUnsupported("text render mode")
                    }
                    state.textMode = mode
                case "Tm":
                    text = try matrix(nums(6))
                    line = text
                case "Td", "TD":
                    let v = try nums(2)
                    if op == "TD" { state.leading = -v[1] }
                    move(v[0], v[1])
                case "T*":
                    try arity(0)
                    move(0, -state.leading)
                case "BMC", "BDC":
                    try arity(op == "BMC" ? 1 : 2)
                    let tag = try args[0].key()
                    guard marked.count < 128 else { throw PDFUnsupported("marked content depth") }
                    if tag == "OC" {
                        guard op == "BDC", case .name(let key) = args[1],
                              let resources, let properties = dict(resources, "Properties"),
                              let item = dict(properties, key) else { throw PDFUnsupported("layer properties") }
                        if hiddenAt == nil, try !layerVisible(item) {
                            hiddenAt = marked.count
                        }
                    }
                    var mcid: Int?
                    var actual: Data?
                    if op == "BDC", tag != "OC", hiddenAt == nil {
                        switch args[1] {
                        case .properties(let pairs):
                            if let value = pairs["MCID"] { mcid = try require(Int(exactly: value.scalar())) }
                            if let value = pairs["ActualText"] {
                                guard case .bytes(let bytes) = value else { throw PDFUnsupported("ActualText") }
                                actual = Data(bytes)
                                if reading, tag == "Span", pairs.count == 2, case .value(1)? = pairs["SynomancerText"],
                                   marked.allSatisfy({ spans[$0.span].actualText == nil }) {
                                    mirror = (spans.count, start, ordinal, nil, nil)
                                }
                            }
                        case .name(let key):
                            let props = try require(dict(require(dict(require(resources), "Properties")), key))
                            if has(props, "MCID") { mcid = try integer(props, "MCID") }
                            if has(props, "ActualText") {
                                actual = try require(resourceBytes(props, "ActualText", limit: 1 << 20), "ActualText")
                            }
                        default: throw PDFUnsupported("BDC properties")
                        }
                    }
                    if reading, mcid != nil, let formStream { spanStreams[spans.count] = formStream }
                    marked.append((spans.count, suppressedLayers))
                    spans.append(
                        PageSpan(tag: tag, mcid: mcid, actualText: actual, glyphRange: glyphCount..<glyphCount))
                case "EMC":
                    try arity(0)
                    let (index, suppressed) = try require(marked.popLast(), "EMC")
                    if hiddenAt == marked.count { hiddenAt = nil }
                    let range = spans[index].glyphRange.lowerBound..<glyphCount
                    // A replacement spanning hidden and visible content cannot
                    // be partitioned. Extract the surviving glyphs instead.
                    if suppressed != suppressedLayers, spans[index].actualText != nil {
                        spans[index] = PageSpan(tag: spans[index].tag, mcid: spans[index].mcid,
                                                actualText: nil, glyphRange: range)
                    } else {
                        spans[index].glyphRange = range
                    }
                    // Only unwrap our own single-command mirrors when the original
                    // glyphs prove every UTF-16 unit. Preserve authored replacements.
                    if let pending = mirror, pending.span == index {
                        mirror = nil
                        if ordinal == pending.ordinal + 2, let operand = pending.operand,
                           let font = state.font, font.cidEncoding != nil, (1...1024).contains(range.count),
                           let actual = spans[index].actualText, actual.starts(with: [0xfe, 0xff]),
                           records[range].allSatisfy({ $0.text?.unicodeScalars.count == 1 }),
                           let decoded = records[range].compactMap(\.text).joined().data(using: .utf16BigEndian),
                           actual.dropFirst(2).elementsEqual(decoded) {
                            spans[index] = PageSpan(tag: "Span", mcid: nil, actualText: nil, glyphRange: range)
                            if depth == 0, state.affectsPage, state.size > 0, state.horizontal != 0 {
                                try movement?.includeMirror(pending.start..<lexer.i, glyphs: range)
                                corrections?.record(operand, resource: state.fontResource, font: font,
                                    bytes: pending.start..<lexer.i, start: range.lowerBound,
                                    quote: pending.quote, mirrored: true, size: state.size,
                                    spacing: state.spacing, word: state.word, horizontal: state.horizontal)
                            }
                        }
                    }
                case "BI":
                    try arity(0)
                    guard !inside else { throw PDFUnsupported("inline image in text") }
                    let marks = try inlineImage(&lexer, resources: resources, paint: hiddenAt == nil,
                                               skipImage: { window.map(self.outsideImage) ?? false })
                    if marks, hiddenAt == nil { recordImage() }
                    if marks, hiddenAt == nil, depth == 0 {
                        corrections?.images.append(.init(bytes: start..<lexer.i, matrix: state.ctm))
                        movement?.add(bytes: start..<lexer.i, glyphs: firstGlyph..<glyphCount,
                                      matrix: state.ctm, bounds: Rect2D(x: 0, y: 0, width: 1, height: 1).applying(state.ctm),
                                      kind: .image)
                    }
                    operandStart = lexer.i
                case "sh":
                    try arity(1)
                    guard !inside else { throw PDFUnsupported("shading in text") }
                    guard hiddenAt == nil else { break }
                    let table = try require(dict(require(resources), "Shading"))
                    let key = try args[0].key()
                    let source = stream(table, key)
                    let fields = try require(dict(table, key) ?? source.flatMap { resourceDictionary($0) },
                                             "shading resource")
                    if !reading { try shade(fields, source: source, resources: resources) }
                case "ID", "EI", "d0", "d1":
                    // Known operators cannot be discarded inside a compatibility section.
                    throw PDFUnsupported("unsupported operator")
                default:
                    if compatibilityDepth > 0 { break }
                    guard op.count <= 4, op.utf8.allSatisfy({ $0 < 128 && $0 > 32 }) else {
                        throw PDFUnsupported("unknown content")
                    }
                    throw PDFUnsupported("unsupported operator")
                }
            }
            do {
                if let stencil = type3Stencil {
                    switch op {
                    case "sh", "cs", "CS", "sc", "SC", "scn", "SCN", "g", "G", "rg", "RG", "k", "K":
                        if stencil { throw PDFUnsupported("color in Type 3 stencil") }
                    default: break
                    }
                }
                switch op {
                case "Tj", "'", "\"":
                    try arity(op == "\"" ? 3 : 1)
                    if op == "\"" {
                        state.word = try args[0].scalar()
                        state.spacing = try args[1].scalar()
                        quote = QuotedText(stringStart: secondEnd, spacing: (start..<firstEnd, firstEnd..<secondEnd))
                    } else if op == "'" {
                        quote = QuotedText(stringStart: start, spacing: nil)
                    }
                    if quote != nil { move(0, -state.leading) }
                    guard case .bytes = args.last else { throw PDFUnsupported("text string") }
                    try show([args.last!])
                case "TJ":
                    try arity(1)
                    guard case .array(let a) = args[0] else { throw PDFUnsupported("TJ") }
                    try show(a)
                case "gs":
                    try arity(1)
                    let resource = try args[0].key()
                    // Synthesized appearances have no resource dictionary until serialized.
                    if generated && resource == "Hatch" {
                        guard case .solid(let ink) = state.stroke else { throw PDFUnsupported("hatch color") }
                        let rgb = ink.components
                        state.stroke = .solid(try SRGBA(rgb.x, rgb.y, rgb.z, rgb.w * PDFAnnotationHatch.opacity))
                        state.fill = state.stroke
                        break
                    }
                    let states = try require(dict(require(resources), "ExtGState"))
                    let reference = isScreenRender && type3Stencil != true
                        ? states.storedValue.value.dictionary?[resource]?.reference : nil
                    if let reference, let cached = simpleGraphicsStates[reference] {
                        try cached.apply(to: &state)
                        break
                    }
                    let fields = try require(dict(states, resource))
                    if let reference, simpleGraphicsStates.count < 128, let cached = try SimpleGraphicsState(fields) {
                        simpleGraphicsStates[reference] = cached
                        try cached.apply(to: &state)
                        break
                    }
                    if let (font, size) = try state.applyGraphicsState(fields, stencil: type3Stencil == true) {
                        try selectFont(font, size: size, resource: FontResource(kind: .graphicsState, name: resource))
                    }
                    if has(fields, "SMask") {
                        let mask = try softMask(fields, resources, depth)
                        state.softMask = mask
                    }
                case "Do":
                    try arity(1)
                    guard hiddenAt == nil else { break }
                    let table = try require(dict(require(resources), "XObject"))
                    let key = try args[0].key()
                    let resource = try require(stream(table, key))
                    let info = try require(resourceDictionary(resource))
                    if has(info, "OC"), try !layerVisible(require(dict(info, "OC"))) { break }
                    if name(info, "Subtype") == "Image" {
                        var mask = false
                        if resourceBoolean(info, "ImageMask", &mask), mask {
                            if state.fillPattern != nil { throw PDFUnsupported("pattern stencil") }
                            if !state.fillSpace.marks { break }
                        } else if isNonmarkingColorant(list(info, "ColorSpace")) { break }
                        if let window, !mask, case .solid = state.fill, outsideImage(window) { break }
                        recordImage()
                        if depth == 0 { corrections?.images.append(.init(bytes: start..<lexer.i, matrix: state.ctm)) }
                    }
                    let enclosing = enclosingImageSpan
                    if reading { enclosingImageSpan = imageSpan() }
                    defer { enclosingImageSpan = enclosing }
                    let form = try object(resource, resources, depth, key: key, window: window)
                    if depth == 0, let movement {
                        let bounds = form ?? Rect2D(x: 0, y: 0, width: 1, height: 1).applying(state.ctm)
                        movement.add(bytes: start..<lexer.i, glyphs: firstGlyph..<glyphCount,
                                     matrix: state.ctm, bounds: bounds, kind: form == nil ? .image : .form)
                    }
                default: try applyLocalOperator()
                }
            } catch is CancellationError { throw CancellationError() } catch {
                let label = op.count <= 4 ? op : "?"
                throw PDFUnsupported("#\(ordinal) \(label): \(error)")
            }
            let showsText = op == "Tj" || op == "TJ" || quote != nil
            if showsText, let operand = args.last {
                if let pending = mirror, ordinal == pending.ordinal + 1 {
                    mirror?.operand = operand
                    mirror?.quote = quote
                }
                if hiddenAt == nil, depth == 0, let corrections, let font = state.font,
                   state.affectsPage, state.size > 0, state.horizontal != 0,
                   marked.allSatisfy({ spans[$0.span].actualText == nil }) {
                    corrections.record(operand, resource: state.fontResource, font: font, bytes: start..<lexer.i,
                                       start: firstGlyph, quote: quote, size: state.size, spacing: state.spacing,
                                       word: state.word, horizontal: state.horizontal)
                }
            }
            if depth == 0, let movement, showsText, state.affectsPage, firstGlyph < glyphCount,
               state.size > 0, state.horizontal != 0 {
                // Showing text changes only the translation of the text matrix.
                let range = firstGlyph..<glyphCount
                var bounds = Rect2D.null
                var label = ""
                for glyph in records[range] {
                    label += glyph.text ?? "�"
                    for point in glyph.quad.vertices { bounds = bounds.union(Rect2D(origin: point, size: .zero)) }
                }
                let vertical = state.font?.verticalMetrics == nil ? nil
                    : MovementIndex.VerticalPosition(before: quote == nil ? beforeText : line, after: text, line: line)
                movement.add(bytes: start..<lexer.i, glyphs: range, matrix: text.concatenating(state.ctm),
                             bounds: bounds, kind: .text(label),
                             advance: vertical == nil ? state.size * state.horizontal : state.size,
                             rise: state.rise, vertical: vertical, quote: quote)
            }
            args.removeAll(keepingCapacity: true)
        }
        guard compatibilityDepth == 0, args.isEmpty, stack.isEmpty, !inside, marked.isEmpty, clip == nil else {
            throw PDFUnsupported("unbalanced content")
        }
    }

    private func appendDrawing(_ command: PageCommand, space: PDFStrokeSpace?) throws {
        try appendPaint(space.map { .transformedStroke(command, $0) } ?? command)
    }

    private func strokeStyle() throws -> (style: StrokeStyle, space: PDFStrokeSpace?) {
        let t = state.ctm
        let scale = hypot(t.a, t.b)
        let uniform = abs(hypot(t.c, t.d) - scale) < 1e-7 * scale
            && abs(t.a * t.c + t.b * t.d) < 1e-7 * scale * scale
        let hairline = state.width == 0
        // Semantic replay, including native redaction, has no pixel grid.
        let adjust = state.adjustStroke && self.scale != nil
        let resolved = uniform && !hairline && !adjust
        let factor = resolved ? scale : 1
        let style = try StrokeStyle(
            width: hairline ? 1 : state.width * factor, join: state.join, startCap: state.cap, endCap: state.cap,
            miterLimit: state.miter, dash: state.dash.map { $0 * factor }, phase: state.phase * factor)
        if resolved { return (style, nil) }
        // Translation has already been applied to the centerline. Keeping
        // only the linear part also avoids cancellation at large origins.
        let linear = Affine2D(a: t.a, b: t.b, c: t.c, d: t.d, tx: 0, ty: 0)
        _ = try Geometry64.inverse(linear)
        return (style, PDFStrokeSpace(userToPage: linear, hairline: hairline, adjust: adjust))
    }
}
