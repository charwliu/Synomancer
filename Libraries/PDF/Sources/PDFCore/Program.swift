import CoreGraphics
import Foundation
import GraphicsCore

public struct PageGeometry: Sendable {
    public let bounds2D: Rect2D
    public let rotation: Int
    public let pageSize: Size2D
    public let pageTransform: Affine2D

    public init(_ page: PDFPageRef, box: PDFDisplayBox = .cropBox, rotation: Int32? = nil) throws {
        let bounds = page.bounds2D(box).intersection(page.bounds2D(.mediaBox))
        let angle = Int(((rotation ?? page.rotationAngle) % 360 + 360) % 360)
        try self.init(bounds: bounds, rotation: angle)
    }

    init(bounds: Rect2D, rotation angle: Int) throws {
        guard !bounds.isEmpty, angle.isMultiple(of: 90), max(bounds.width, bounds.height) < 1e6 else {
            throw PDFUnsupported("page bounds")
        }
        bounds2D = bounds
        self.rotation = angle
        pageSize = angle % 180 == 0 ? bounds.size : Size2D(width: bounds.height, height: bounds.width)
        switch angle {
        case 90: pageTransform = .init(a: 0, b: 1, c: 1, d: 0, tx: -bounds.minY, ty: -bounds.minX)
        case 180: pageTransform = .init(a: -1, b: 0, c: 0, d: 1, tx: bounds.maxX, ty: -bounds.minY)
        case 270: pageTransform = .init(a: 0, b: -1, c: -1, d: 0, tx: bounds.maxY, ty: bounds.maxX)
        default: pageTransform = .init(a: 1, b: 0, c: 0, d: -1, tx: -bounds.minX, ty: bounds.maxY)
        }
    }

}

@_spi(PDFRendering) public enum AnnotationMode: Sendable, Hashable {
    case screen, omitted, print
    /// Explicitly draw one slot, even if NoView excludes it from the page pass.
    case single(Int)
    /// Temporary screen feedback. Never used by print, export or persistence.
    case pressed(Set<Int>, only: Int?)
    /// Imported subclasses and all later marks are drawn separately in array order.
    case prefix(Int, pressed: Set<Int>)
}

/// The centerline is already in page space. Dash lengths and nonzero
/// widths belong to the user space at the instant the stroke is painted.
public struct PDFStrokeSpace: Sendable {
    public let userToPage: Affine2D
    public let hairline: Bool
    @_spi(PDFRendering) public let adjust: Bool
}

public enum PageCommand: Sendable {
    indirect case transformedStroke(PageCommand, PDFStrokeSpace)

    public var drawing: (command: PageCommand, space: PDFStrokeSpace?) {
        if case .transformedStroke(let command, let space) = self { return (command, space) }
        return (self, nil)
    }

    case save, restore
    case beginSoftMask(Int), endSoftMask
    case beginTransparency(Double, PDFPaintBlend), endTransparency
    case clip([PathElement2D], FillRule)
    case path([PathElement2D], Paint)
    case text(GlyphRun, Paint)
    case image(ImageID, Affine2D, Bool)
}
public struct PageGlyph: Sendable {
    public let code: Int
    public let id: GlyphID
    public let transform: Affine2D
    public let visible: Bool
}
/// Keep the original PDF string bytes, including any encoding signature.
public struct PageSpan: Sendable {
    public let tag: String
    public let mcid: Int?
    public let actualText: Data?
    public internal(set) var glyphRange: Range<Int>
}

struct TextClipGlyph: Sendable {
    let bitmapBounds: Rect2D?
    let path: [PathElement2D]
    let pen: StrokeStyle?
    let space: PDFStrokeSpace?

    // ET installs a single clip for the whole text object. Remove hit
    // glyphs before using that union to cut holes in any earlier paint.
    static func retainedPath(_ glyphs: [TextClipGlyph], cuts: [Rect2D], budget: inout Int,
                             excluded: PDFContour? = nil,
                             stroke: (PDFContour, StrokeStyle, PDFStrokeSpace?) throws -> PDFContour) throws -> PDFContour {
        let retained = PDFContour()
        for glyph in glyphs {
            try Task.checkCancellation()
            budget -= cuts.count + glyph.path.count + 1
            guard budget >= 0 else { throw PDFUnsupported("text clip budget") }
            let (outline, bounds) = try glyph.geometry(stroke: stroke)
            if cuts.contains(where: { $0.intersects(bounds) }) {
                excluded?.addRect(bounds)
            } else {
                retained.addPath(outline)
            }
        }
        return retained
    }

    private func geometry(stroke: (PDFContour, StrokeStyle, PDFStrokeSpace?) throws -> PDFContour) throws -> (PDFContour, Rect2D) {
        let outline = try PDFContour(path)
        var bounds = outline.boundingBoxOfPath.union(bitmapBounds ?? .null)
        if let pen { bounds = try bounds.union(stroke(outline, pen, space).boundingBoxOfPath) }
        return (outline, bounds)
    }
}

public struct PageProgram: Sendable {
    /// Visible appearance footprints in page coordinates, keyed by the original Annots slot.
    public private(set) var appearanceFrames: [Int: Rect2D] = [:]
    @_spi(PDFRendering) public var appearanceBounds: [Int: CGRect] { appearanceFrames.mapValues(\.platform) }
    // Preserve page-wide mosaic recognition even when image pixels are omitted.
    public private(set) var omittedTiles: [Rect2D]? = []
    @_spi(PDFRendering) public var omittedImageTiles: [CGRect]? { omittedTiles?.map(\.platform) }
    @_spi(PDFRendering) public private(set) var omittedPathCount = 0
    @_spi(PDFRendering) public private(set) var omittedImageCount = 0
    @_spi(PDFRendering) public private(set) var omittedFormCount = 0
    @_spi(PDFRendering) public private(set) var omittedGlyphCount = 0
    @_spi(PDFRendering) public var isWindowed: Bool {
        omittedPathCount + omittedImageCount + omittedFormCount + omittedGlyphCount > 0
    }
    public let spans: [PageSpan]
    public let geometry: PageGeometry
    public let masks: [PDFSoftMask]
    public let commands: [PageCommand]
    let procedureRanges: [Int: Int]
    let textClips: [Int: [TextClipGlyph]]
    public let glyphs: [PageGlyph]
    public let resources: ResourceTable

    public init(page: PDFPageRef, geometry: PageGeometry) throws {
        let snapshot = PDFReadingSnapshot(reference: page.document)
        guard snapshot.allowsCopying else { throw PDFUnsupported("copy denied") }
        try self.init(source: .stored(page), geometry: geometry, cache: PageFontCache(), annotations: .screen,
                      redactionCuts: [])
    }

    @_spi(PDFRendering) public init(page: PDFPageRef, geometry: PageGeometry, cache: PageFontCache, pixels: CGSize? = nil,
                 annotations: AnnotationMode = .screen, displayZoom: Double? = nil, appearancesOnly: Bool = false,
                 excludingAnnotation: Int? = nil, onlyAnnotation: Int? = nil, imageSource: PageImageSource? = nil,
                 visiblePixels: CGRect? = nil) throws {
        let reduction = try imageSource?.nativePage(page) == nil ? nil : imageSource
        try self.init(source: .stored(page), geometry: geometry, cache: cache, pixels: pixels.map(Size2D.init), annotations: annotations,
                      displayZoom: displayZoom, redactionCuts: [], appearancesOnly: appearancesOnly,
                      excludingAnnotation: excludingAnnotation, onlyAnnotation: onlyAnnotation,
                      imageSource: reduction, visiblePixels: visiblePixels.map(Rect2D.init))
    }

    init(source page: ResourcePage, geometry: PageGeometry, cache: PageFontCache, pixels: Size2D? = nil,
         annotations: AnnotationMode, displayZoom: Double? = nil, redactionCuts: [Rect2D], appearancesOnly: Bool = false,
         excludingAnnotation: Int? = nil, onlyAnnotation: Int? = nil, imageSource: PageImageSource? = nil,
         visiblePixels: Rect2D? = nil) throws {
        self.geometry = geometry
        let d = try require(page.dictionary)
        let hasAnnotations = annotations != .omitted && has(d, "Annots")
        let single: Int?
        var prefix: Int?
        let pressed: Set<Int>
        switch annotations {
        case .prefix(let count, let slots): prefix = count; single = nil; pressed = slots
        case .single(let slot): single = slot; pressed = []
        case .pressed(let slots, let only): single = only; pressed = slots
        default: single = nil; pressed = []
        }
        if let slot = single {
            guard let entries = list(d, "Annots"), slot >= 0, slot < resourceCount(entries) else {
                throw PDFUnsupported("annotation slot")
            }
        }
        let zoom = single == nil ? displayZoom : (displayZoom ?? 1)
        let engine = try Self.interpret(page, geometry, cache, pixels, redactionCuts: redactionCuts,
                                        printing: annotations == .print, isolateBody: hasAnnotations, displayZoom: zoom,
                                        skipBody: appearancesOnly || single != nil, imageSource: imageSource,
                                        visiblePixels: visiblePixels)
        omittedTiles = engine.omittedImageTiles
        omittedPathCount = engine.omittedPathCount
        omittedImageCount = engine.omittedImageCount
        omittedFormCount = engine.omittedFormCount
        omittedGlyphCount = engine.omittedGlyphCount
        engine.visiblePage = nil
        if hasAnnotations {
            let bounds = try engine.appearances(require(list(d, "Annots")), geometry, printing: annotations == .print,
                                   defaults: page.catalog.flatMap { dict($0, "AcroForm") },
                                   displayZoom: prefix != nil || !pressed.isEmpty ? (zoom ?? 1) : (annotations == .screen || single != nil ? zoom : nil),
                                   collectBounds: appearancesOnly, pressed: pressed, prefix: prefix,
                                   excluding: excludingAnnotation, only: single ?? onlyAnnotation,
                                   explicitDraw: single != nil)
            appearanceFrames = bounds
        }
        for (face, batch) in engine.batches {
            var bitmaps = Set<GlyphID>()
            try batch.resolve(into: &engine.outlines.paths[face, default: [:]], bitmaps: &bitmaps,
                              segments: &engine.segments)
            if !bitmaps.isEmpty, let source = batch.font.source {
                engine.outlines.strikes[face] = .init(source: source, glyphs: bitmaps)
            }
        }
        // Semantic programs do not batch outlines or remove deferred spaces.
        // Their command indices remain stable for whole-glyph redaction.
        procedureRanges = engine.procedureRanges
        textClips = engine.textClips
        spans = engine.spans
        // A deferred empty outline (usually a space) advances the text
        // matrix but must not introduce a draw or break an atlas group.
        let emptyFaces = Set(engine.batches.keys.filter { face in
            engine.outlines.paths[face]?.values.contains(where: { $0.isEmpty }) == true
        })
        func filtered(_ command: PageCommand) throws -> PageCommand? {
            guard case .text(let run, let paint) = command, emptyFaces.contains(run.font),
                  let paths = engine.outlines.paths[run.font] else { return command }
            let glyphs = run.glyphs.filter { paths[$0.id]?.isEmpty != true }
            if glyphs.isEmpty { return nil }
            if glyphs.count == run.glyphs.count { return command }
            return .text(try GlyphRun(font: run.font, fontSize: run.fontSize, glyphs: glyphs,
                                      orientation: run.orientation, runToUser: run.runToUser), paint)
        }
        commands = try emptyFaces.isEmpty ? engine.commands : engine.commands.compactMap(filtered)
        masks = try engine.masks.map { mask in
            try emptyFaces.isEmpty ? mask : PDFSoftMask(commands: mask.commands.compactMap(filtered),
                                                       luminosity: mask.luminosity, transfer: mask.transfer,
                                                       textClips: [:], procedureRanges: [:])
        }
        glyphs = engine.glyphs
        resources = try ResourceTable(
            scope: engine.scope, images: engine.images, fonts: engine.outlines, maxImageBytes: engine.imageBudget.pageBytes)
    }

    static func interpret(_ page: ResourcePage, _ geometry: PageGeometry, _ cache: PageFontCache,
                          _ pixels: Size2D?, reading: Bool = false, corrections: CorrectionIndex? = nil,
                          movement: MovementIndex? = nil, redactionCuts: [Rect2D] = [],
                          printing: Bool = false, isolateBody: Bool = false, displayZoom: Double? = nil, skipBody: Bool = false,
                          imageSource: PageImageSource? = nil, visiblePixels: Rect2D? = nil) throws -> Interpreter {
        let d = try require(page.dictionary)
        var parent: ResourceDict? = d
        for _ in 0..<64 {
            guard let current = parent, !has(current, "Resources") else { break }
            parent = dict(current, "Parent")
        }
        let engine = Interpreter(
            cache: cache, page: page,
            scale: pixels.map {
                Size2D(width: $0.width / geometry.pageSize.width, height: $0.height / geometry.pageSize.height)
            }, printing: printing, displayZoom: displayZoom, screenPixels: pixels)
        engine.imageSource = imageSource
        if let visiblePixels, let scale = engine.scale, !printing, scale.width > 0, scale.height > 0 {
            // Keep an antialiasing and snapping guard in device pixels.
            engine.visiblePage = visiblePixels.insetBy(dx: -2, dy: -2)
                .applying(Affine2D(scaleX: 1 / scale.width, y: 1 / scale.height))
        }
        engine.redactionCuts = redactionCuts
        engine.reading = reading
        engine.corrections = corrections
        engine.movement = movement
        engine.pageRect = Rect2D(origin: .zero, size: geometry.pageSize)
        engine.state.ctm = geometry.pageTransform
        if skipBody { return engine }
        let content = try d.storedValue.pageContent()
        corrections?.source = content
        movement?.source = content
        let resources = parent.flatMap { dict($0, "Resources") }
        // Reserve the save before recording command-indexed glyph clips and
        // procedure ranges. Inserting it afterwards would shift their indices.
        if isolateBody { engine.commands.append(.save) }
        let grouped = try engine.beginTransparency(d, resources: resources, pageGroup: true)
        try engine.run(content, resources, depth: 0, windowed: engine.visiblePage != nil)
        try engine.endTransparency(grouped)
        if isolateBody { engine.commands.append(.restore) }
        return engine
    }
}

extension PDFPageRef {
    /// Image placements in unrotated page coordinates, including nested forms.
    public func imageBounds() throws -> [CGRect] {
        guard document.allowsCopying else { throw PDFUnsupported("copy denied") }
        let geometry = try PageGeometry(self)
        let engine = try PageProgram.interpret(.stored(self), geometry, PageFontCache(), nil)
        let inverse = try Geometry64.inverse(geometry.pageTransform)
        return try engine.commands.compactMap {
            guard case .image(_, let placement, _) = $0 else { return nil }
            return try Rect2D(x: 0, y: 0, width: 1, height: 1)
                .applying(Geometry64.compose(inverse, placement)).platform
        }
    }
}
