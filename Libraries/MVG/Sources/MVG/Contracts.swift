import struct GraphicsCore.GlyphRun
import struct GraphicsCore.TextSnapshot
import enum GraphicsCore.WritingOrientation
import protocol GraphicsCore.FontSnapshot
import struct GraphicsCore.FontID
import struct GraphicsCore.ResourceSnapshot
import struct GraphicsCore.Paint
import enum GraphicsCore.Brush
import struct GraphicsCore.ImageID
import struct GraphicsCore.StrokeStyle
import struct GraphicsCore.Affine2D
import struct GraphicsCore.Rect2D
import enum GraphicsCore.FillRule
import enum GraphicsCore.PathElement2D
import struct GraphicsCore.Point2D
import Foundation
import CoreGraphics
import Metal

public enum MVGError: Error, Sendable {
    case invalidGeometry, invalidState, invalidResource, missingGlyph
    case unsupportedFeature, deviceMismatch, invalidTarget, invalidSubmission
    case resourceBusy, staleResource, capacityExceeded, abandoned, gpuFailure
}

package enum RasterBrush: Sendable {
    case solid(RGBA)
    case linear(Gradient, from: Point2D, to: Point2D)
    case radial(Gradient, center: Point2D, radius: Double)
    case sweep(Gradient, center: Point2D, startRadians: Double, endRadians: Double)
    case image(ImageID, imageToUser: Affine2D, extend: Gradient.Extend)
}

public protocol MVGDocument: Sendable {
    var pageCount: Int { get }
    func page(at index: Int) async throws -> any MVGPage
}

public protocol MVGPage: Sendable {
    var bounds: Rect2D { get }
    func displayList() async throws -> DisplayList
}

public struct DisplayList: Sendable {
    public let id: UUID
    public let bounds: Rect2D
    public let resources: ResourceSnapshot
    public let commandCount: Int
    internal let storage: any Sendable
}

public struct CompiledScene: Sendable {
    public let listID: UUID
    public let bounds: Rect2D
    internal let storage: any Sendable
}

package enum MaskMode: Sendable { case alpha, luminosity }

public enum MVGBlend: Sendable {
    case normal, multiply, screen, overlay, darken, lighten

    var raster: Blend {
        switch self {
        case .normal: .normal
        case .multiply: .multiply
        case .screen: .screen
        case .overlay: .overlay
        case .darken: .darken
        case .lighten: .lighten
        }
    }
}

public enum MVGMask: Sendable {
    case alpha(ImageID), luminance(ImageID)

    var image: ImageID {
        switch self { case .alpha(let id), .luminance(let id): id }
    }
}

public struct MVGLayer: Sendable {
    let bounds: Rect2D
    let opacity: Double
    let blend: MVGBlend
    let mask: MVGMask?

    public init(bounds: Rect2D, opacity: Double, blend: MVGBlend = .normal,
                mask: MVGMask? = nil, isolated: Bool = true) throws {
        guard bounds.validMVGRect else { throw MVGError.invalidGeometry }
        guard (0...1).contains(opacity) else { throw MVGError.invalidState }
        guard isolated else { throw MVGError.unsupportedFeature }
        self.bounds = bounds
        self.opacity = opacity
        self.blend = blend
        self.mask = mask
    }
}

public protocol MVGContext: AnyObject {
    var transform: Affine2D { get }
    func save() throws
    func restore() throws
    func concat(_ matrix: Affine2D) throws
    func clip(_ path: [PathElement2D], rule: FillRule) throws
    func beginLayer(_ layer: MVGLayer) throws
    func endLayer() throws
    func draw(path: [PathElement2D], paint: GraphicsCore.Paint) throws
    func draw(text: TextSnapshot, paint: GraphicsCore.Paint) throws
    func draw(image: ImageID, in frame: Rect2D) throws
    func draw(list: DisplayList, transform: Affine2D, opacity: Double) throws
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
    public let pageToPixels: Affine2D
    public let region: PixelRect
    public let bleed: Int
    public let background: RGBA
    public let antialiasing: Antialiasing
    public let textRasterization: TextRasterization
    public let textAntialiasing: TextAntialiasing
    public let priority: RenderPriority

    public init(
        canvas: PixelRect, pageToPixels: Affine2D, region: PixelRect, bleed: Int = 0,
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
    var scope: SIMD2<UInt64> { get }
    func snapshot(for ids: Set<FontID>) throws -> any FontSnapshot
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

public struct CoreTextGlyphCluster: Sendable {
    public let sourceUTF16: Range<Int>
    public let runIndex: Int
    public let glyphRange: Range<Int>

    public init(
        sourceUTF16: Range<Int>, runIndex: Int, glyphRange: Range<Int>
    ) {
        self.sourceUTF16 = sourceUTF16
        self.runIndex = runIndex
        self.glyphRange = glyphRange
    }
}

public enum CaretAffinity: Sendable { case upstream, downstream }

public struct CaretStop: Sendable {
    public let sourceUTF16: Int
    public let position: Point2D
    public let affinity: CaretAffinity

    public init(
        sourceUTF16: Int, position: Point2D, affinity: CaretAffinity
    ) {
        self.sourceUTF16 = sourceUTF16
        self.position = position
        self.affinity = affinity
    }
}

public struct ShapedText: Sendable {
    public let runs: [GlyphRun]
    public let clusters: [CoreTextGlyphCluster]
    public let caretStops: [CaretStop]

    public init(
        runs: [GlyphRun], clusters: [CoreTextGlyphCluster], caretStops: [CaretStop]
    ) {
        self.runs = runs
        self.clusters = clusters
        self.caretStops = caretStops
    }
}

public enum LineBreakMode: Sendable { case word, character, clip }
public enum TextAlignment: Sendable { case leading, trailing, center, justified }

public struct LayoutConstraints: Sendable {
    public let bounds: Rect2D
    public let orientation: WritingOrientation
    public let alignment: TextAlignment
    public let lineBreak: LineBreakMode
    public let firstLineIndent: Double
    public let lineSpacing: Double
    public let paragraphBefore: Double
    public let paragraphAfter: Double

    public init(
        bounds: Rect2D, orientation: WritingOrientation, alignment: TextAlignment,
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
    public let bounds: Rect2D

    public init(
        object: InlineObject, bounds: Rect2D
    ) {
        self.object = object
        self.bounds = bounds
    }
}

public struct TextLine: Sendable {
    public let sourceUTF16: Range<Int>
    public let baseline: Point2D
    public let ascent: Double
    public let descent: Double
    public let leading: Double
    public let typographicBounds: Rect2D
    public let inkBounds: Rect2D
    public let shaped: ShapedText
    public let attachments: [PlacedInlineObject]

    public init(
        sourceUTF16: Range<Int>, baseline: Point2D, ascent: Double, descent: Double,
        leading: Double, typographicBounds: Rect2D, inkBounds: Rect2D, shaped: ShapedText,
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
    func shape(_ text: any StyledText, orientation: WritingOrientation) throws -> ShapedText
}

public protocol TextLayoutEngine: Sendable {
    func layout(_ text: any StyledText, constraints: LayoutConstraints) throws -> TextFrame
}

import CoreText

public protocol CoreTextLayoutAdapter {
    func extract(_ line: CTLine, lineToUser: Affine2D) throws -> TextLine
    func extract(_ frame: CTFrame, frameToUser: Affine2D) throws -> TextFrame
}

public protocol CoreTextFontBridge: FontProvider {
    func fontID(for actualFont: CTFont) throws -> FontID
    func makeLayoutAdapter() throws -> any CoreTextLayoutAdapter
}
