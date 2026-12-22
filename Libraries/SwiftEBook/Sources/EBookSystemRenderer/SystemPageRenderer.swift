import CoreGraphics
import SwiftEBook

public protocol EBookPageDrawing {
    func draw(_ snapshot: any EBookPageSnapshot, in context: CGContext) throws
}

/// Prepared commands include paper and overlays in page coordinates.
/// Capture only immutable resources, never a live layout or a view context.
@_spi(Reader) public struct EBookSystemSnapshot: EBookPageSnapshot {
    public let request: EBookRenderRequest
    public let interaction: any EBookInteractionMap
    public let pageToViewport: CGAffineTransform
    fileprivate let replay: @Sendable (CGContext) throws -> Void

    public init(request: EBookRenderRequest, replay: @escaping @Sendable (CGContext) throws -> Void) throws {
        self.pageToViewport = try request.viewportTransform()
        for rect in request.options.dirtyRects ?? [] {
            guard !rect.isInfinite, rect.size.width >= 0, rect.size.height >= 0,
                  [rect.minX, rect.maxX, rect.minY, rect.maxY].allSatisfy({ $0.isFinite })
            else { throw EBookError.invalidConfiguration }
        }
        self.request = request
        self.interaction = request.page.interaction
        self.replay = replay
    }
}

public struct SystemPageRenderer: EBookPageDrawing, Sendable {
    public init() {}

    public func draw(_ snapshot: any EBookPageSnapshot, in context: CGContext) throws {
        guard let prepared = snapshot as? EBookSystemSnapshot else { throw EBookError.unsupportedFeature }
        let request = prepared.request
        let dirty = request.options.dirtyRects?.filter { !$0.isEmpty }
        if dirty?.isEmpty == true { return }

        let matrix = context.textMatrix
        context.saveGState()
        defer {
            context.restoreGState()
            context.textMatrix = matrix
        }
        context.clip(to: CGRect(origin: .zero, size: request.viewportSize))
        context.concatenate(prepared.pageToViewport)
        context.clip(to: request.page.bounds.intersection(request.options.viewport.crop))
        if let dirty { context.clip(to: dirty) }
        try prepared.replay(context)
    }
}
