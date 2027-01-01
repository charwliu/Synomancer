import PDFCore
import CoreGraphics
import Metal
import QuartzCore
import os

/// A single full-page handoff. The view owns layer access and invalidates this
/// request before replacing its document, drawable size or page generation.
@_spi(PDFReplay)
public final class FirstPagePresentation: Sendable {
    private struct Target: @unchecked Sendable {
        // Exclusive ownership passes from MainActor to the submitting task.
        let queue: any MTLCommandQueue
        let texture: any MTLTexture
        let drawable: (any CAMetalDrawable)?
    }

    private let pending: OSAllocatedUnfairLock<Target?>

    @MainActor public init(queue: any MTLCommandQueue, drawable: any CAMetalDrawable) {
        pending = .init(initialState: Target(queue: queue, texture: drawable.texture, drawable: drawable))
    }

    // Offscreen equivalent for pixel readback without a window server.
    @MainActor package init(queue: any MTLCommandQueue, target: any MTLTexture) {
        pending = .init(initialState: Target(queue: queue, texture: target, drawable: nil))
    }

    public func cancel() {
        pending.withLock { $0 = nil }
    }

    /// Call after renderViewport completes, on the document actor. Use an idle
    /// presentation queue. A zero presentedTime requires a fresh drawable.
    @discardableResult
    package func submit(_ tile: PDFReplayTile,
                       presented: @escaping @Sendable (Double, Double) -> Void) -> Bool {
        guard let target = pending.withLock({ $0 }) else { return false }
        #if targetEnvironment(simulator)
        // A direct handoff needs a real presentation callback. Use the normal
        // compositor on Simulator while keeping offscreen blits available.
        guard target.drawable == nil else { return false }
        #endif
        let source = tile.texture, destination = target.texture
        guard tile.region.x == 0, tile.region.y == 0,
              source.device === target.queue.device, destination.device === source.device,
              source !== destination, !destination.isFramebufferOnly,
              source.textureType == .type2D, destination.textureType == .type2D,
              source.width == destination.width, source.height == destination.height,
              source.pixelFormat == destination.pixelFormat,
              let buffer = target.queue.makeCommandBuffer(),
              let encoder = buffer.makeBlitCommandEncoder() else { return false }
        encoder.copy(from: source, to: destination)
        encoder.endEncoding()
        buffer.addCompletedHandler { _ in withExtendedLifetime(tile) {} }
        // Encoding can race cancellation. Only the winning submission may
        // register a handler and commit. Never wait for the GPU under the lock.
        return pending.withLockUnchecked { current in
            guard current != nil else { return false }
            current = nil
            #if !targetEnvironment(simulator)
            if let drawable = target.drawable {
                let commit = CACurrentMediaTime()
                drawable.addPresentedHandler { presented(commit, $0.presentedTime) }
                buffer.present(drawable)
            }
            #endif
            buffer.commit()
            return true
        }
    }
}

extension PDFMetalDocument {
    /// Submit before returning to the UI. A tiled page or unavailable target
    /// still returns the complete viewport for the host's normal compositor.
    @_spi(PDFReplay)
    public func renderFirstPage(page: Int, box: PDFDisplayBox, rotation: Int32, pixels: CGSize,
                                presentation: FirstPagePresentation,
                                presented: @escaping @Sendable (Double, Double) -> Void) async throws
        -> (viewport: Viewport, submitted: Bool) {
        defer { presentation.cancel() }
        let view = try await renderViewport(page: page, box: box, rotation: rotation,
                                            pixels: pixels, visible: CGRect(origin: .zero, size: pixels))
        try Task.checkCancellation()
        guard view.tiles.count == 1, let tile = view.tiles.first else { return (view, false) }
        return (view, presentation.submit(tile, presented: presented))
    }
}

/// Recovery for a skipped first presentation. Feed visible display-link ticks
/// from the same window only. Cancel on page, layer or size changes.
@MainActor
@_spi(PDFReplay)
public final class FirstPageRecovery {
    public enum Status: Equatable, Sendable {
        case needsRefresh, inFlight, presented(Double), fallback, cancelled
    }

    private var tile: PDFReplayTile?
    private let queue: any MTLCommandQueue
    private weak var layer: CAMetalLayer?
    private var lastRefresh = -Double.infinity
    private var remaining = 8
    public private(set) var status: Status = .needsRefresh

    public init(tile: PDFReplayTile, queue: any MTLCommandQueue, layer: CAMetalLayer) {
        self.tile = tile
        self.queue = queue
        self.layer = layer
    }

    public func cancel() {
        guard tile != nil else { return }
        tile = nil
        status = .cancelled
    }

    /// Returns the synchronous state. Only an accepted submission invokes
    /// completion. A skipped frame re-arms the next refresh, never a tight loop.
    public func refresh(timestamp: Double, visible: Bool,
                        completion: @escaping @MainActor @Sendable (Status, Double) -> Void) -> Status {
        guard status == .needsRefresh, visible, timestamp.isFinite, timestamp > lastRefresh,
              let tile else { return status }
        lastRefresh = timestamp
        guard let layer, layer.device === queue.device, !layer.framebufferOnly,
              layer.drawableSize == CGSize(width: tile.texture.width, height: tile.texture.height),
              layer.pixelFormat == tile.texture.pixelFormat else { return finish(.fallback) }

        remaining -= 1
        guard let drawable = layer.nextDrawable() else {
            return remaining == 0 ? finish(.fallback) : status
        }
        let request = FirstPagePresentation(queue: queue, drawable: drawable)
        status = .inFlight
        let accepted = request.submit(tile) { [weak self] commit, time in
            Task { @MainActor in
                guard let self, self.status == .inFlight else { return }
                if time > 0 {
                    _ = self.finish(.presented(time))
                } else if self.remaining == 0 {
                    _ = self.finish(.fallback)
                } else {
                    self.status = .needsRefresh
                }
                completion(self.status, commit)
            }
        }
        return accepted ? status : finish(.fallback)
    }

    private func finish(_ result: Status) -> Status {
        tile = nil
        status = result
        return result
    }
}
