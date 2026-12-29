import MetalKit
import PDFRenderer
import SwiftUI

/// Lazy page rows may detach between invalidation and presentation. A paused
/// MTKView needs a fresh draw request when the same frame rejoins a window.
@MainActor private final class PageMetalView: MTKView {
    #if os(macOS)
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil { needsDisplay = true }
    }
    #else
    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window != nil { setNeedsDisplay() }
    }
    #endif
}

/// Keep the page on the GPU. Changes to SwiftUI selection and speech overlays
/// must not make the page acquire another drawable.
@MainActor struct ViewerPageSurface {
    let frame: PDFMetalDocument.DisplayFrame
    var transparent = false
    let failed: @MainActor @Sendable () -> Void

    @MainActor final class Coordinator: NSObject, MTKViewDelegate {
        var surface: ViewerPageSurface?
        var presentation: Task<Void, Never>?

        func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {}

        func draw(in view: MTKView) {
            guard let surface, view.window != nil else { return }
            presentation?.cancel()
            // MTKView releases its reference to currentDrawable when draw returns.
            guard let drawable = view.currentDrawable else {
                Task { @MainActor in surface.failed() }
                return
            }
            presentation = Task { @MainActor [weak view] in
                guard !Task.isCancelled, let view, view.window != nil else { return }
                do {
                    try await surface.frame.draw(into: drawable.texture)
                    guard !Task.isCancelled, view.window != nil else { return }
                    drawable.present()
                } catch {
                    if !Task.isCancelled { surface.failed() }
                }
            }
        }

        func detach() {
            presentation?.cancel()
            presentation = nil
            surface = nil
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    private func make() -> MTKView {
        let view = PageMetalView(frame: .zero, device: frame.device)
        view.isPaused = true
        view.enableSetNeedsDisplay = true
        view.autoResizeDrawable = false
        view.framebufferOnly = false
        view.colorPixelFormat = .bgra8Unorm
        #if os(iOS)
        (view.layer as? CAMetalLayer)?.colorspace = CGColorSpace(name: CGColorSpace.sRGB)
        view.isOpaque = !transparent
        view.backgroundColor = .clear
        view.isUserInteractionEnabled = false
        #else
        view.layer?.isOpaque = !transparent
        view.colorspace = CGColorSpace(name: CGColorSpace.sRGB)
        #endif
        return view
    }

    private func update(_ view: MTKView, owner: Coordinator) {
        guard owner.surface?.frame.id != frame.id else { return }
        owner.presentation?.cancel()
        owner.surface = self
        view.delegate = owner
        view.drawableSize = frame.pixels
        #if os(macOS)
        view.needsDisplay = true
        #else
        view.setNeedsDisplay()
        #endif
    }
}

#if os(macOS)
extension ViewerPageSurface: NSViewRepresentable {
    static func dismantleNSView(_ view: MTKView, coordinator: Coordinator) { coordinator.detach() }
    func makeNSView(context: Context) -> MTKView { make() }
    func updateNSView(_ view: MTKView, context: Context) { update(view, owner: context.coordinator) }
}
#else
extension ViewerPageSurface: UIViewRepresentable {
    static func dismantleUIView(_ view: MTKView, coordinator: Coordinator) { coordinator.detach() }
    func makeUIView(context: Context) -> MTKView { make() }
    func updateUIView(_ view: MTKView, context: Context) { update(view, owner: context.coordinator) }
}
#endif
