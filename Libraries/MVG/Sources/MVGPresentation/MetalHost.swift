import MetalKit

/// A persistent, transparent Metal canvas. The adapter owns viewport updates,
/// frame selection and gestures. Never consume the native reader's input.
@_spi(Reader) @MainActor open class MVGMetalHost: MTKView {
    private var refreshLink: CADisplayLink?
    private var refreshWatchdog: Task<Void, Never>?
    public final var awaitingRefresh: Bool { refreshLink != nil }
    open var hasPendingFrame: Bool { false }

    private final class Refresh: NSObject {
        weak var owner: MVGMetalHost?
        @MainActor @objc func tick(_ link: CADisplayLink) {
            guard let owner else { link.invalidate(); return }
            owner.resumeRefreshIfVisible()
        }
    }

    #if os(macOS)
    public final override func hitTest(_ point: NSPoint) -> NSView? { nil }
    #endif

    // Both hosts invalidate tickets on every native window transition.
    // A detached host must never keep a display link alive.
    #if os(macOS)
    public final override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        transition()
    }
    #else
    public final override func didMoveToWindow() {
        super.didMoveToWindow()
        transition()
    }
    #endif

    private func transition() {
        cancelRefresh()
        windowChanged(attached: window != nil)
    }

    open func windowChanged(attached: Bool) {}

    public final var canPresent: Bool {
        #if os(macOS)
        window?.occlusionState.contains(.visible) == true
        #else
        window?.isHidden == false && window?.windowScene?.activationState == .foregroundActive
        #endif
    }

    public enum Delivery { case composite, manual }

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
        framebufferOnly = true
        isOpaque = false
        backgroundColor = .clear
        isUserInteractionEnabled = false
        #endif
        if let metal = layer as? CAMetalLayer {
            metal.maximumDrawableCount = 3
            metal.colorspace = CGColorSpace(name: CGColorSpace.sRGB)
            metal.isOpaque = false
        }
        isHidden = delivery == .composite
    }

    public required init(coder: NSCoder) { fatalError("Programmatic page surface") }

    public final func cancelRefresh() {
        refreshLink?.invalidate()
        refreshLink = nil
        refreshWatchdog?.cancel()
        refreshWatchdog = nil
    }

    private func resumeRefreshIfVisible(allowOrderedWindow: Bool = false) {
        guard hasPendingFrame, window != nil else { cancelRefresh(); return }
        #if os(macOS)
        let orderedIn = allowOrderedWindow && window?.isVisible == true && window?.isMiniaturized == false
        guard canPresent || orderedIn else { return }
        #else
        guard canPresent else { return }
        #endif
        cancelRefresh()
        displayPendingFrame()
    }

    open func displayPendingFrame() { requestDisplay() }

    public final func acquire(_ frame: some MVGTextureFrame, using compositor: MVGMetalCompositor,
                              tints: [MVGFrameTint] = [], labels: [MVGFrameLabel] = [])
        throws -> (any CAMetalDrawable, any MTLCommandBuffer) {
        guard let drawable = currentDrawable else { throw MVGMetalCompositor.MVGSurfaceError.unavailable }
        return (drawable, try compositor.encode(frame, into: drawable.texture, tints: tints, labels: labels))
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
        // A view display link can stop ticking after a skipped drawable
        // or while the window is occluded. Re-arm display once it is visible.
        refreshWatchdog = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .milliseconds(100)) }
                catch { return }
                guard let self else { return }
                self.resumeRefreshIfVisible(allowOrderedWindow: true)
            }
        }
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
