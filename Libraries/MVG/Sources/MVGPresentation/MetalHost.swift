import MetalKit

/// A persistent, transparent Metal canvas. The adapter owns viewport updates,
/// frame selection and gestures. Never consume the native reader's input.
@_spi(Reader) @MainActor open class MVGMetalHost: MTKView {
    private var refreshLink: CADisplayLink?
    public final var awaitingRefresh: Bool { refreshLink != nil }
    open var hasPendingFrame: Bool { false }

    private final class Refresh: NSObject {
        weak var owner: MVGMetalHost?
        @MainActor @objc func tick(_ link: CADisplayLink) {
            guard let owner, owner.hasPendingFrame, let window = owner.window else {
                link.invalidate()
                owner?.refreshLink = nil
                return
            }
            #if os(macOS)
            guard window.occlusionState.contains(.visible) else { return }
            #else
            guard window.windowScene?.activationState == .foregroundActive else { return }
            #endif
            link.invalidate()
            owner.refreshLink = nil
            owner.requestDisplay()
        }
    }

    #if os(macOS)
    public final override func hitTest(_ point: NSPoint) -> NSView? { nil }
    #endif

    public enum Delivery { case composite, blit }

    public init(device: (any MTLDevice)?, delivery: Delivery = .composite) {
        super.init(frame: .zero, device: device)
        isPaused = true
        enableSetNeedsDisplay = delivery == .composite
        autoResizeDrawable = false
        colorPixelFormat = .bgra8Unorm
        #if os(macOS)
        framebufferOnly = false
        (layer as? CAMetalLayer)?.colorspace = CGColorSpace(name: CGColorSpace.sRGB)
        layer?.isOpaque = false
        #else
        framebufferOnly = delivery == .composite
        isOpaque = false
        backgroundColor = .clear
        isUserInteractionEnabled = false
        #endif
        if delivery == .blit, let metal = layer as? CAMetalLayer {
            metal.maximumDrawableCount = 2
            metal.colorspace = CGColorSpace(name: CGColorSpace.sRGB)
            metal.isOpaque = false
        }
        isHidden = delivery == .composite
    }

    public required init(coder: NSCoder) { fatalError("Programmatic page surface") }

    public final func cancelRefresh() {
        refreshLink?.invalidate()
        refreshLink = nil
    }

    public final func acquire(_ frame: some MVGTextureFrame, using compositor: MVGMetalCompositor)
        throws -> (any CAMetalDrawable, any MTLCommandBuffer) {
        guard let drawable = currentDrawable else { throw MVGMetalCompositor.MVGSurfaceError.unavailable }
        return (drawable, try compositor.encode(frame, into: drawable.texture))
    }

    public final func retryWhenVisible() {
        guard refreshLink == nil, window != nil else { return }
        let target = Refresh()
        target.owner = self
        #if os(macOS)
        let link = displayLink(target: target, selector: #selector(Refresh.tick))
        #else
        let link = CADisplayLink(target: target, selector: #selector(Refresh.tick))
        #endif
        refreshLink = link
        link.add(to: .main, forMode: .common)
    }

    public final func requestDisplay() {
        isHidden = false
        #if os(macOS)
        needsDisplay = true
        #else
        setNeedsDisplay()
        #endif
    }
}
