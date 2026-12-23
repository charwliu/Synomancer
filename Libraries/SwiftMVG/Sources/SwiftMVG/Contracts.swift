import Foundation
import CoreGraphics
import Metal

public enum MVGError: Error, Sendable {
    case invalidGeometry, invalidState, invalidResource, missingGlyph
    case unsupportedFeature, deviceMismatch, invalidTarget, invalidSubmission
    case resourceBusy, staleResource, capacityExceeded, abandoned, gpuFailure
}

public typealias Point64 = SIMD2<Double>
public typealias Matrix64 = CGAffineTransform

public enum PathElement: Sendable {
    case move(Point64), line(Point64), quad(Point64, Point64)
    case cubic(Point64, Point64, Point64), close
}
public typealias Path64 = [PathElement]

public enum Brush: Sendable {
    case solid(RGBA)
    case linear(Gradient, from: Point64, to: Point64)
    case radial(Gradient, center: Point64, radius: Double)
    case sweep(Gradient, center: Point64, startRadians: Double, endRadians: Double)
    case image(ImageID, imageToUser: Matrix64, extend: Gradient.Extend)
}

public struct Stroke64: Sendable {
    public let width: Double
    public let join: Stroke.Join
    public let startCap: Stroke.Cap
    public let endCap: Stroke.Cap
    public let miterLimit: Double
    public let dash: [Double]
    public let phase: Double

    public init(
        width: Double, join: Stroke.Join, startCap: Stroke.Cap, endCap: Stroke.Cap,
        miterLimit: Double, dash: [Double], phase: Double
    ) {
        self.width = width
        self.join = join
        self.startCap = startCap
        self.endCap = endCap
        self.miterLimit = miterLimit
        self.dash = dash
        self.phase = phase
    }
}

public protocol MVGDocument: Sendable {
    var pageCount: Int { get }
    func page(at index: Int) async throws -> any MVGPage
}

public protocol MVGPage: Sendable {
    var bounds: CGRect { get }
    func displayList() async throws -> DisplayList
}

public struct DisplayList: Sendable {
    public let id: UUID
    public let bounds: CGRect
    public let commandCount: Int
    internal let storage: any Sendable
}

public struct CompiledScene: Sendable {
    public let listID: UUID
    public let bounds: CGRect
    internal let storage: any Sendable
}

public struct ImageID: Hashable, Sendable {
    public let value: UUID

    public init(
        value: UUID
    ) {
        self.value = value
    }
}
public struct FontID: Hashable, Sendable {
    public let value: UUID

    public init(
        value: UUID
    ) {
        self.value = value
    }
}
public struct MaskID: Hashable, Sendable {
    public let value: UUID

    public init(
        value: UUID
    ) {
        self.value = value
    }
}

public enum TextOrientation: Sendable {
    case horizontal, verticalRightToLeft, verticalLeftToRight
}

public enum TextDrawingMode: Sendable {
    case fill
    case stroke(Stroke64)
    case fillAndStroke(strokePaint: Brush, style: Stroke64)
}

public struct GlyphRun: Sendable {
    public let id: UUID
    public let font: FontID
    public let fontSize: Double
    public let glyphs: [UInt32]
    public let positions: [Point64]
    public let advances: [Point64]
    public let orientation: TextOrientation
    public let glyphTransforms: [Matrix64]?
    public let runToUser: Matrix64
    public let drawingMode: TextDrawingMode

    public init(
        id: UUID, font: FontID, fontSize: Double, glyphs: [UInt32], positions: [Point64],
        advances: [Point64], orientation: TextOrientation, glyphTransforms: [Matrix64]?,
        runToUser: Matrix64, drawingMode: TextDrawingMode
    ) {
        self.id = id
        self.font = font
        self.fontSize = fontSize
        self.glyphs = glyphs
        self.positions = positions
        self.advances = advances
        self.orientation = orientation
        self.glyphTransforms = glyphTransforms
        self.runToUser = runToUser
        self.drawingMode = drawingMode
    }
}

public struct GlyphBitmap: Sendable {
    public let image: ImageID
    public let boundsInEm: CGRect
    public let isColor: Bool

    public init(
        image: ImageID, boundsInEm: CGRect, isColor: Bool
    ) {
        self.image = image
        self.boundsInEm = boundsInEm
        self.isColor = isColor
    }
}

public protocol MVGResources: Sendable {
    func mask(_ id: MaskID) throws -> DisplayList
    func image(_ id: ImageID) throws -> CGImage
    func outline(font: FontID, glyph: UInt32) throws -> Path64?
    func bitmap(font: FontID, glyph: UInt32, pixelsPerEm: Int) throws -> GlyphBitmap?
}

public struct MVGResourceUse: Sendable, Equatable {
    public let images: Set<ImageID>
    public let fonts: Set<FontID>
    public let masks: Set<MaskID>

    public init(images: Set<ImageID> = [], fonts: Set<FontID> = [], masks: Set<MaskID> = []) {
        self.images = images
        self.fonts = fonts
        self.masks = masks
    }
}

public protocol MVGResourceSnapshot: MVGResources {
    var scopeID: UUID { get }
    var references: MVGResourceUse { get }
}

public protocol MVGResourceFreezing: MVGResources {
    var scopeID: UUID { get }
    func freeze(_ use: MVGResourceUse) throws -> any MVGResourceSnapshot
}

public extension MVGResourceFreezing {
    func checkedSnapshot(for use: MVGResourceUse) throws -> any MVGResourceSnapshot {
        let snapshot = try freeze(use)
        guard snapshot.scopeID == scopeID, snapshot.references == use else {
            throw MVGError.invalidResource
        }
        return snapshot
    }
}

public enum MaskMode: Sendable { case alpha, luminosity }
public enum BlendSpace: Sendable { case sRGB, linearSRGB }

public struct LayerOptions: Sendable {
    public let bounds: CGRect?
    public let opacity: Float
    public let blend: Blend
    public let isolated: Bool
    public let knockout: Bool
    public let mask: MaskID?
    public let maskMode: MaskMode
    public let space: BlendSpace

    public init(
        bounds: CGRect? = nil, opacity: Float = 1, blend: Blend = .normal, isolated: Bool = true,
        knockout: Bool = false, mask: MaskID? = nil, maskMode: MaskMode = .alpha,
        space: BlendSpace = .sRGB
    ) {
        self.bounds = bounds
        self.opacity = opacity
        self.blend = blend
        self.isolated = isolated
        self.knockout = knockout
        self.mask = mask
        self.maskMode = maskMode
        self.space = space
    }
}

public protocol MVGContext: AnyObject {
    var transform: Matrix64 { get }
    func save() throws
    func restore() throws
    func concat(_ matrix: Matrix64) throws
    func setFillOpacity(_ value: Float) throws
    func setStrokeOpacity(_ value: Float) throws
    func setBlend(_ mode: Blend) throws
    func clip(_ path: Path64, rule: FillRule) throws
    func fill(_ path: Path64, paint: Brush, rule: FillRule) throws
    func stroke(_ path: Path64, paint: Brush, style: Stroke64) throws
    func drawImage(_ image: ImageID, in rect: CGRect) throws
    func drawGlyphs(_ run: GlyphRun, paint: Brush) throws
    func draw(_ child: DisplayList, transform: Matrix64, opacity: Float) throws
    func beginLayer(_ options: LayerOptions) throws
    func endLayer() throws
}

public protocol MVGRecording: MVGContext {
    init(bounds: CGRect, resources: any MVGResources) throws
    func finish() throws -> DisplayList
}

public struct PixelRect: Hashable, Sendable {
    public let x, y, width, height: Int

    public init(
        x: Int, y: Int, width: Int, height: Int
    ) {
        self.x = x
        self.y = y
        self.width = width
        self.height = height
    }
}

public enum TextRasterization: Hashable, Sendable {
    case automatic, outline, glyphAtlas, nativeBitmap
}

public enum TextAntialiasing: Hashable, Sendable {
    case automatic, grayscale, none
}

public struct RenderOptions: Sendable {
    public let canvas: PixelRect
    public let pageToPixels: Matrix64
    public let region: PixelRect
    public let bleed: Int
    public let background: RGBA
    public let antialiasing: Antialiasing
    public let textRasterization: TextRasterization
    public let textAntialiasing: TextAntialiasing
    public let priority: RenderPriority

    public init(
        canvas: PixelRect, pageToPixels: Matrix64, region: PixelRect, bleed: Int = 0,
        background: RGBA = .clear, antialiasing: Antialiasing = .area,
        textRasterization: TextRasterization = .automatic,
        textAntialiasing: TextAntialiasing = .automatic, priority: RenderPriority = .visible
    ) {
        self.canvas = canvas
        self.pageToPixels = pageToPixels
        self.region = region
        self.bleed = bleed
        self.background = background
        self.antialiasing = antialiasing
        self.textRasterization = textRasterization
        self.textAntialiasing = textAntialiasing
        self.priority = priority
    }
}

public struct RenderedTile: Sendable {
    public let region: PixelRect
    public let sample: PixelRect
    internal let bind: @Sendable (any MTLRenderCommandEncoder, Int) throws -> Void

    public func bindFragmentTexture(to encoder: any MTLRenderCommandEncoder, index: Int) throws {
        try bind(encoder, index)
    }
}

public protocol MVGRendering: Sendable {
    func compile(_ list: DisplayList) async throws -> CompiledScene
    func render(_ list: DisplayList, options: RenderOptions) async throws -> RenderedTile
}

public enum RenderPriority: Int, Sendable {
    case prefetch, adjacent, visible
}

public struct ResourceBudget: Sendable {
    public let residentBytes: Int
    public let maxInFlight: Int
    public let maxRetries: Int

    public init(
        residentBytes: Int, maxInFlight: Int, maxRetries: Int
    ) {
        self.residentBytes = residentBytes
        self.maxInFlight = maxInFlight
        self.maxRetries = maxRetries
    }
}

public enum MVGAdmission: Sendable, Equatable {
    case admit, wait, resourceBusy, capacityExceeded
}

public extension ResourceBudget {
    func admission(requiredBytes: Int, pinnedBytes: Int, transientBytes: Int,
                   inFlight: Int, submitted: Int, external: Bool) throws -> MVGAdmission {
        guard residentBytes > 0, maxInFlight > 0, maxRetries >= 0,
              requiredBytes >= 0, pinnedBytes >= 0, pinnedBytes <= residentBytes,
              transientBytes >= 0, transientBytes <= residentBytes - pinnedBytes,
              inFlight >= 0, inFlight <= maxInFlight, submitted >= 0, submitted <= inFlight,
              transientBytes == 0 || submitted > 0
        else { throw MVGError.invalidState }
        guard requiredBytes <= residentBytes else { return .capacityExceeded }
        let available = residentBytes - pinnedBytes
        guard requiredBytes <= available else { return .resourceBusy }
        if inFlight == maxInFlight || requiredBytes > available - transientBytes {
            return external || submitted == 0 ? .resourceBusy : .wait
        }
        return .admit
    }
}

public struct PreparedScene: Sendable {
    public let listID: UUID
    public let options: RenderOptions
    public let sample: PixelRect
    public let deviceID: UInt64
    internal let storage: any Sendable
}

public enum SubmissionState: Sendable {
    case encoded, submitted, completed, failed, abandoned
}

public struct EncodedRender: Sendable {
    internal let readState: @Sendable () -> SubmissionState
    internal let discard: @Sendable () throws -> Void
    internal let wait: @Sendable () async throws -> Void
    public var state: SubmissionState { readState() }
    public func abandon() throws { try discard() }
    public func completion() async throws { try await wait() }
}

public protocol MVGMetalRendering: MVGRendering {
    init(device: any MTLDevice, budget: ResourceBudget) throws
    func prepare(_ scene: CompiledScene, options: RenderOptions) async throws -> PreparedScene
    func encode(
        _ scene: PreparedScene,
        into texture: any MTLTexture,
        commandBuffer: any MTLCommandBuffer
    ) throws -> EncodedRender
}

public struct FontDescriptor: Sendable {
    public let family: String
    public let face: String?
    public let variations: [String: Double]

    public init(
        family: String, face: String?, variations: [String: Double]
    ) {
        self.family = family
        self.face = face
        self.variations = variations
    }
}

public struct FontMetrics: Sendable {
    public let unitsPerEm: Int
    public let ascent: Double
    public let descent: Double
    public let leading: Double
    public let capHeight: Double?
    public let xHeight: Double?

    public init(
        unitsPerEm: Int, ascent: Double, descent: Double, leading: Double, capHeight: Double?,
        xHeight: Double?
    ) {
        self.unitsPerEm = unitsPerEm
        self.ascent = ascent
        self.descent = descent
        self.leading = leading
        self.capHeight = capHeight
        self.xHeight = xHeight
    }
}

public protocol FontProvider: Sendable {
    var scopeID: UUID { get }
    func register(data: Data, faceIndex: Int) throws -> FontID
    func resolve(_ descriptor: FontDescriptor) throws -> FontID
    func metrics(for font: FontID) throws -> FontMetrics
}

public protocol StyledText: Sendable {
    var string: String { get }
    var spans: [TextSpan] { get }
    var attachments: [InlineObject] { get }
}

public struct TextSpan: Sendable {
    public let sourceUTF16: Range<Int>
    public let preferredFonts: [FontID]
    public let fontSize: Double
    public let language: String?
    public let script: String?
    public let rightToLeft: Bool?
    public let features: [String: Int]

    public init(
        sourceUTF16: Range<Int>, preferredFonts: [FontID], fontSize: Double, language: String?,
        script: String?, rightToLeft: Bool?, features: [String: Int]
    ) {
        self.sourceUTF16 = sourceUTF16
        self.preferredFonts = preferredFonts
        self.fontSize = fontSize
        self.language = language
        self.script = script
        self.rightToLeft = rightToLeft
        self.features = features
    }
}

public struct GlyphCluster: Sendable {
    public let sourceUTF16: Range<Int>
    public let runID: UUID
    public let glyphRange: Range<Int>

    public init(
        sourceUTF16: Range<Int>, runID: UUID, glyphRange: Range<Int>
    ) {
        self.sourceUTF16 = sourceUTF16
        self.runID = runID
        self.glyphRange = glyphRange
    }
}

public enum CaretAffinity: Sendable { case upstream, downstream }

public struct CaretStop: Sendable {
    public let sourceUTF16: Int
    public let position: Point64
    public let affinity: CaretAffinity

    public init(
        sourceUTF16: Int, position: Point64, affinity: CaretAffinity
    ) {
        self.sourceUTF16 = sourceUTF16
        self.position = position
        self.affinity = affinity
    }
}

public struct ShapedText: Sendable {
    public let runs: [GlyphRun]
    public let clusters: [GlyphCluster]
    public let caretStops: [CaretStop]

    public init(
        runs: [GlyphRun], clusters: [GlyphCluster], caretStops: [CaretStop]
    ) {
        self.runs = runs
        self.clusters = clusters
        self.caretStops = caretStops
    }
}

public enum LineBreakMode: Sendable { case word, character, clip }
public enum TextAlignment: Sendable { case leading, trailing, center, justified }

public struct LayoutConstraints: Sendable {
    public let bounds: CGRect
    public let orientation: TextOrientation
    public let alignment: TextAlignment
    public let lineBreak: LineBreakMode
    public let firstLineIndent: Double
    public let lineSpacing: Double
    public let paragraphBefore: Double
    public let paragraphAfter: Double

    public init(
        bounds: CGRect, orientation: TextOrientation, alignment: TextAlignment,
        lineBreak: LineBreakMode, firstLineIndent: Double, lineSpacing: Double,
        paragraphBefore: Double, paragraphAfter: Double
    ) {
        self.bounds = bounds
        self.orientation = orientation
        self.alignment = alignment
        self.lineBreak = lineBreak
        self.firstLineIndent = firstLineIndent
        self.lineSpacing = lineSpacing
        self.paragraphBefore = paragraphBefore
        self.paragraphAfter = paragraphAfter
    }
}

public struct InlineObject: Sendable {
    public let id: UUID
    public let sourceUTF16: Range<Int>
    public let advance: Double
    public let ascent: Double
    public let descent: Double
    public let baselineOffset: Double

    public init(
        id: UUID, sourceUTF16: Range<Int>, advance: Double, ascent: Double, descent: Double,
        baselineOffset: Double
    ) {
        self.id = id
        self.sourceUTF16 = sourceUTF16
        self.advance = advance
        self.ascent = ascent
        self.descent = descent
        self.baselineOffset = baselineOffset
    }
}

public struct PlacedInlineObject: Sendable {
    public let object: InlineObject
    public let bounds: CGRect

    public init(
        object: InlineObject, bounds: CGRect
    ) {
        self.object = object
        self.bounds = bounds
    }
}

public struct TextLine: Sendable {
    public let sourceUTF16: Range<Int>
    public let baseline: Point64
    public let ascent: Double
    public let descent: Double
    public let leading: Double
    public let typographicBounds: CGRect
    public let inkBounds: CGRect
    public let shaped: ShapedText
    public let attachments: [PlacedInlineObject]

    public init(
        sourceUTF16: Range<Int>, baseline: Point64, ascent: Double, descent: Double,
        leading: Double, typographicBounds: CGRect, inkBounds: CGRect, shaped: ShapedText,
        attachments: [PlacedInlineObject]
    ) {
        self.sourceUTF16 = sourceUTF16
        self.baseline = baseline
        self.ascent = ascent
        self.descent = descent
        self.leading = leading
        self.typographicBounds = typographicBounds
        self.inkBounds = inkBounds
        self.shaped = shaped
        self.attachments = attachments
    }
}

public struct TextFrame: Sendable {
    public let lines: [TextLine]
    public let consumedUTF16: Range<Int>

    public init(
        lines: [TextLine], consumedUTF16: Range<Int>
    ) {
        self.lines = lines
        self.consumedUTF16 = consumedUTF16
    }
}

public protocol TextShaper: Sendable {
    func shape(_ text: any StyledText, orientation: TextOrientation) throws -> ShapedText
}

public protocol TextLayoutEngine: Sendable {
    func layout(_ text: any StyledText, constraints: LayoutConstraints) throws -> TextFrame
}

import CoreText

public protocol CoreTextLayoutAdapter {
    func extract(_ line: CTLine, lineToUser: Matrix64) throws -> TextLine
    func extract(_ frame: CTFrame, frameToUser: Matrix64) throws -> TextFrame
}

public protocol CoreTextFontBridge: FontProvider, MVGResources {
    func fontID(for actualFont: CTFont) throws -> FontID
    func makeLayoutAdapter() throws -> any CoreTextLayoutAdapter
}
