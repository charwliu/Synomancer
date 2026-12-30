import Foundation
import MVG

/// A logical leaf in a document snapshot. Reflow changes layout even when the text is unchanged.
@_spi(Reader) public struct MVGPageID: Hashable, Sendable {
    public let document: UUID
    public let layout: UInt64
    public let leaf: UInt64
    public let revision: UInt64

    public init(document: UUID, layout: UInt64, leaf: UInt64, revision: UInt64) {
        self.document = document
        self.layout = layout
        self.leaf = leaf
        self.revision = revision
    }
}

/// Both rectangles use top-left, half-open device pixels. Source is in the
/// page raster, destination in the drawable. Preview scaling is explicit.
@_spi(Reader) public struct MVGPlacement: Hashable, Sendable {
    public enum Operation: Sendable, Hashable { case replace, sourceOver }

    public let page: MVGPageID
    public let raster: PixelRegion
    public let operation: Operation
    public let source: PixelRegion
    public let destination: PixelRegion
    private let projection: SIMD4<Double>?

    /// Mapping of the full source into the drawable, including fractional
    /// edges and overscan. Destination bounds the pixels eligible for writes.
    public var projectedDestination: CGRect {
        if let projection {
            return CGRect(x: projection.x, y: projection.y, width: projection.z, height: projection.w)
        }
        return destination.rect
    }

    public init(page: MVGPageID, raster: PixelRegion, source: PixelRegion,
                destination: PixelRegion, operation: Operation, projection: CGRect? = nil) throws {
        guard raster.contains(source) else { throw MVGError.invalidGeometry }
        self.raster = raster
        self.operation = operation
        self.page = page
        self.source = source
        self.destination = destination
        if let projection {
            guard projection.minX.isFinite, projection.minY.isFinite, projection.maxX.isFinite,
                  projection.maxY.isFinite, projection.width > 0, projection.height > 0 else {
                throw MVGError.invalidGeometry
            }
            self.projection = SIMD4(projection.minX, projection.minY, projection.width, projection.height)
        } else {
            self.projection = nil
        }
    }
}

@_spi(Reader) public extension PixelRegion {
    var rect: CGRect { CGRect(x: x, y: y, width: width, height: height) }

    init(_ rect: CGRect) throws {
        guard let x = Int(exactly: rect.minX), let y = Int(exactly: rect.minY),
              let width = Int(exactly: rect.width), let height = Int(exactly: rect.height) else {
            throw MVGError.invalidGeometry
        }
        try self.init(x: x, y: y, width: width, height: height)
    }
}

private extension PixelRegion {
    // PixelRegion validates both upper endpoints at construction.
    func contains(_ other: PixelRegion) -> Bool {
        other.x >= x && other.y >= y &&
            other.x + other.width <= x + width && other.y + other.height <= y + height
    }
}

/// One immutable screen request. Placement order is painter's order.
@_spi(Reader) public struct MVGViewport: Hashable, Sendable {
    public let surface: UUID
    public let generation: UInt64
    public let bounds: PixelRegion
    public let placements: [MVGPlacement]

    public init(surface: UUID, generation: UInt64, width: Int, height: Int,
                placements: [MVGPlacement]) throws {
        let target = try PixelRegion(x: 0, y: 0, width: width, height: height)
        guard placements.allSatisfy({ target.contains($0.destination) }) else {
            throw MVGError.invalidGeometry
        }
        bounds = target
        self.surface = surface
        self.generation = generation
        self.placements = placements
    }
}

/// A rendered tile retains its backing allocation through GPU completion.
/// Scene requests preserve the producer's transform, text mode and color space.
@_spi(Reader) public enum MVGPageContent: Sendable {
    case recording(DisplayList, RenderRequest)
    case compiled(CompiledScene, RenderRequest)
    case tile(RenderedTile)

    var region: PixelRegion {
        switch self {
        case .recording(_, let request), .compiled(_, let request): request.region
        case .tile(let tile): tile.region
        }
    }
}

@_spi(Reader) public enum MVGFrameQuality: Equatable, Sendable {
    case preview
    case final
}

/// Prepared content corresponds one-to-one to placements, including patches.
/// A partial batch must never be reported as a complete viewport.
@_spi(Reader) public struct MVGPresentationFrame: MVGPreparedFrame {
    public let viewport: MVGViewport
    public let quality: MVGFrameQuality
    public let content: [MVGPageContent]
    public var presentation: Self { self }

    public init(viewport: MVGViewport, quality: MVGFrameQuality, content: [MVGPageContent]) throws {
        guard viewport.placements.count == content.count,
              zip(viewport.placements, content).allSatisfy({ placement, item in
                  item.region.contains(placement.source)
              }) else { throw MVGError.invalidGeometry }
        self.viewport = viewport
        self.quality = quality
        self.content = content
    }
}

/// Page adapters can retain format-specific replay state alongside the
/// drawable placements so a following request can reuse the same pixels.
@_spi(Reader) public protocol MVGPreparedFrame: Sendable {
    var presentation: MVGPresentationFrame { get }
}

/// The adapter owns layout or interpretation. It never acquires a drawable.
@_spi(Reader) public protocol MVGPageSource: Sendable {
    associatedtype Prepared: MVGPreparedFrame = MVGPresentationFrame
    func prepare(_ viewport: MVGViewport, quality: MVGFrameQuality) async throws -> Prepared
}

/// An already-rendered page source can be resolved on the submission path
/// without hopping executors or losing ownership of the tile allocations.
@_spi(Reader) public struct MVGTilePageSource: MVGPageSource {
    private let tiles: [RenderedTile]

    public init(tiles: [RenderedTile]) { self.tiles = tiles }

    public func prepare(_ viewport: MVGViewport, quality: MVGFrameQuality) throws -> MVGPresentationFrame {
        try MVGPresentationFrame(viewport: viewport, quality: quality, content: tiles.map(MVGPageContent.tile))
    }
}

@_spi(Reader) public extension MVGViewport {
    func replacingPlacements(_ placements: [MVGPlacement]) throws -> Self {
        try Self(surface: surface, generation: generation, width: bounds.width, height: bounds.height,
                 placements: placements)
    }

    func prepare<S: MVGPageSource>(from source: S, quality: MVGFrameQuality) async throws -> S.Prepared {
        try Task.checkCancellation()
        let result = try await source.prepare(self, quality: quality)
        try Task.checkCancellation()
        let prepared = result.presentation
        let requested = Set(placements.map(\.page))
        guard matches(prepared.viewport),
              quality != .preview || prepared.quality == .preview,
              prepared.viewport.placements.allSatisfy({ requested.contains($0.page) }) else {
            throw MVGError.invalidGeometry
        }
        return result
    }

    fileprivate func matches(_ other: Self) -> Bool {
        surface == other.surface && generation == other.generation && bounds == other.bounds
    }
}

/// Screen-local request identity. GPU completion still retires its original
/// submission independently of whether its viewport can be shown.
@_spi(Reader) public struct MVGViewportState {
    private var surface = UUID()
    private var generation: UInt64 = 0
    private var current: MVGViewport?
    private var finalSubmitted = false

    public init() {}

    public mutating func request(size: CGSize, placements: [MVGPlacement]) throws -> MVGViewport {
        let region = try PixelRegion(CGRect(origin: .zero, size: size))
        let viewport = try MVGViewport(surface: surface, generation: generation &+ 1,
                                       width: region.width, height: region.height, placements: placements)
        generation = viewport.generation
        current = viewport
        finalSubmitted = false
        return viewport
    }

    @discardableResult
    public mutating func invalidate(page: MVGPageID, region: PixelRegion) -> Bool {
        guard current?.placements.contains(where: {
            $0.page == page && $0.source.rect.intersects(region.rect)
        }) == true else { return false }
        current = nil
        return true
    }

    public mutating func detach() {
        surface = UUID()
        current = nil
    }

    public func accepts(_ frame: MVGPresentationFrame) -> Bool {
        current?.matches(frame.viewport) == true && (!finalSubmitted || frame.quality == .final)
    }

    public mutating func submitted(_ frame: MVGPresentationFrame) {
        if accepts(frame), frame.quality == .final { finalSubmitted = true }
    }
}
