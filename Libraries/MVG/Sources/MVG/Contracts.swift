import struct GraphicsCore.TextBlob
import struct GraphicsCore.ResourceTable
import struct GraphicsCore.Paint
import struct GraphicsCore.ImageID
import struct GraphicsCore.Affine2D
import struct GraphicsCore.Rect2D
import enum GraphicsCore.FillRule
import enum GraphicsCore.PathElement2D
import struct GraphicsCore.Point2D
import Foundation
import Metal

public enum MVGError: Error, Sendable {
    case invalidGeometry, invalidState, invalidResource, missingGlyph
    case unsupportedFeature, deviceMismatch, invalidTarget, invalidSubmission
    case busy, staleResource, capacityExceeded, abandoned, gpuFailure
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
    public let resources: ResourceTable
    public let commandCount: Int
    internal let storage: any Sendable
}

public struct CompiledScene: Sendable {
    public let listID: UUID
    public let bounds: Rect2D
    internal let storage: any Sendable
}

package enum MaskMode: Sendable { case alpha, luminosity, linearLuminosity, pdfLuminosity }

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
    func draw(text: TextBlob, paint: GraphicsCore.Paint) throws
    func draw(image: ImageID, in frame: Rect2D) throws
    func draw(list: DisplayList, transform: Affine2D, opacity: Double) throws
}

struct PixelRect: Hashable, Sendable {
    let x, y, width, height: Int

    init(
        x: Int, y: Int, width: Int, height: Int
    ) {
        self.x = x
        self.y = y
        self.width = width
        self.height = height
    }
}

enum TextRasterization: Hashable, Sendable {
    case automatic, outline, glyphAtlas, quarterPixelAtlas, pageLocalAtlas

    var usesOutlineAtlas: Bool { self == .glyphAtlas || self == .quarterPixelAtlas || self == .pageLocalAtlas }
}

enum TextAntialiasing: Hashable, Sendable {
    case automatic, grayscale, none
}

struct RenderOptions: Sendable {
    // Evaluate geometry in a bounded 4096px frame (Float resolves Q12).
    // Distant coordinates retain only the tile phase to avoid cancellation.
    static func gridCoordinate(_ value: Int) -> Int {
        (0..<4096).contains(value) ? value : value & 15
    }

    var gridOffset: SIMD2<Int> = .zero
    let canvas: PixelRect
    let pageToPixels: Affine2D
    let region: PixelRect
    let bleed: Int
    let background: RGBA
    let antialiasing: CoverageSampling
    let textRasterization: TextRasterization
    let textAntialiasing: TextAntialiasing
    let priority: RenderPriority

    init(
        canvas: PixelRect, pageToPixels: Affine2D, region: PixelRect, bleed: Int = 0,
        background: RGBA = .clear, antialiasing: CoverageSampling = .area,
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

struct RasterTile: Sendable {
    let region: PixelRect
    let sample: PixelRect
    internal let bind: @Sendable (any MTLRenderCommandEncoder, Int) throws -> Void

    func bindFragmentTexture(to encoder: any MTLRenderCommandEncoder, index: Int) throws {
        try bind(encoder, index)
    }
}

enum RenderPriority: Int, Sendable {
    case prefetch, adjacent, visible
}

enum MVGAdmission: Sendable, Equatable {
    case admit, wait, resourceBusy, capacityExceeded
}

extension MVGBudget {
    func admission(requiredBytes: Int, pinnedBytes: Int, transientBytes: Int,
                   inFlight: Int, submitted: Int, external: Bool) throws -> MVGAdmission {
        guard gpuBytes > 0, self.inFlight > 0, maxRetries >= 0,
              requiredBytes >= 0, pinnedBytes >= 0, pinnedBytes <= gpuBytes,
              transientBytes >= 0, transientBytes <= gpuBytes - pinnedBytes,
              inFlight >= 0, inFlight <= self.inFlight, submitted >= 0, submitted <= inFlight,
              transientBytes == 0 || submitted > 0
        else { throw MVGError.invalidState }
        guard requiredBytes <= gpuBytes else { return .capacityExceeded }
        let available = gpuBytes - pinnedBytes
        guard requiredBytes <= available else { return .resourceBusy }
        if inFlight == self.inFlight || requiredBytes > available - transientBytes {
            return external || submitted == 0 ? .resourceBusy : .wait
        }
        return .admit
    }
}

struct RasterPreparation: Sendable {
    let listID: UUID
    let options: RenderOptions
    let sample: PixelRect
    let deviceID: UInt64
    internal let storage: any Sendable
}

enum SubmissionState: Sendable {
    case encoded, submitted, completed, failed, abandoned
}

struct EncodedRender: Sendable {
    internal let readState: @Sendable () -> SubmissionState
    internal let discard: @Sendable () throws -> Void
    internal let wait: @Sendable () async throws -> Void
    var state: SubmissionState { readState() }
    func abandon() throws { try discard() }
    func completion() async throws { try await wait() }
}
