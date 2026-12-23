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
