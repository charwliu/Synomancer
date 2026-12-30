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

    public init(page: MVGPageID, raster: PixelRegion, source: PixelRegion,
                destination: PixelRegion, operation: Operation) throws {
        guard raster.contains(source) else { throw MVGError.invalidGeometry }
        self.raster = raster
        self.operation = operation
        self.page = page
        self.source = source
        self.destination = destination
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

    fileprivate var region: PixelRegion {
        switch self {
        case .recording(_, let request), .compiled(_, let request): request.region
        case .tile(let tile): tile.region
        }
    }
}

@_spi(Reader) public enum MVGFrameQuality: Sendable {
    case preview
    case final
}

/// Prepared content corresponds one-to-one to placements, including patches.
/// A partial batch must never be reported as a complete viewport.
@_spi(Reader) public struct MVGPresentationFrame: Sendable {
    public let viewport: MVGViewport
    public let quality: MVGFrameQuality
    public let content: [MVGPageContent]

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

/// The adapter owns layout or interpretation. It never acquires a drawable.
@_spi(Reader) public protocol MVGPageSource: Sendable {
    func prepare(_ viewport: MVGViewport, quality: MVGFrameQuality) async throws -> MVGPresentationFrame
}

/// The consumer owns presentation order and the last visible frame.
@_spi(Reader) @MainActor public protocol MVGPresentationSurface: AnyObject {
    func update(_ viewport: MVGViewport, from source: any MVGPageSource)
    func invalidate(page: MVGPageID, region: PixelRegion)
    func detach()
}
