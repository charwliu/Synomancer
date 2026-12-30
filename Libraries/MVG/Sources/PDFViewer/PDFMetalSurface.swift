import MetalKit
@_spi(PDFReplay) import PDFRenderer

/// Integral top-left device pixels relative to the current viewport.
struct ScreenPage: Equatable, Sendable {
    let number: Int
    let box: CGPDFBox
    let rotation: Int32
    let frame: CGRect
    let visible: CGRect
}

struct ScreenFrame: Sendable {
    typealias Window = PDFMetalDocument.Viewport
    let size: CGSize
    let pages: [ScreenPage]
    let windows: [Int: Window]
    var isPreview = false

    /// Keep only the intersection between the old raster and the new view.
    /// In particular, never reuse another page's texture as a zoom preview.
    func preview(_ pages: [ScreenPage], size: CGSize) -> Self {
        let matched = pages.filter { next in
            windows[next.number] != nil && self.pages.contains { $0.number == next.number && $0.box == next.box && $0.rotation == next.rotation }
        }
        return Self(size: size, pages: matched, windows: windows, isPreview: true)
    }

    static func render(_ pages: [ScreenPage], size: CGSize, document: PDFMetalDocument,
                       previous: ScreenFrame?) async throws -> Self {
        var windows = [Int: Window]()
        var bytes = 0
        for page in pages {
            try Task.checkCancellation()
            let area = PDFMetalDocument.viewportCoverage(pixels: page.frame.size, visible: page.visible)
            guard area.width * area.height * 4 <= CGFloat((96 << 20) - bytes) else { continue }
            do {
                let result = try await document.renderViewport(
                    page: page.number, box: page.box, rotation: page.rotation,
                    pixels: page.frame.size, visible: page.visible, previous: previous?.windows[page.number])
                let cost = result.tiles.reduce(0) { $0 + $1.texture.allocatedSize }
                guard bytes + cost <= 96 << 20 else { continue }
                bytes += cost
                windows[page.number] = result
            } catch {
                try Task.checkCancellation()
                // Only this page needs the CGContext path.
            }
        }
        return Self(size: size, pages: pages, windows: windows)
    }
}

final class ScreenCompositor: Sendable {
    let queue: any MTLCommandQueue
    let pipeline: any MTLRenderPipelineState

    init(device: any MTLDevice) throws {
        guard let queue = device.makeCommandQueue(maxCommandBufferCount: 3) else { throw MVGSurfaceError.unavailable }
        self.queue = queue
        let library = try device.makeDefaultLibrary(bundle: .module)
        let descriptor = MTLRenderPipelineDescriptor()
        descriptor.colorAttachments[0].pixelFormat = .bgra8Unorm
        descriptor.vertexFunction = library.makeFunction(name: "page_vertex")
        descriptor.fragmentFunction = library.makeFunction(name: "page_pixel")
        pipeline = try device.makeRenderPipelineState(descriptor: descriptor)
    }

    enum MVGSurfaceError: Error { case unavailable }

    func encode(_ frame: ScreenFrame, into target: any MTLTexture) throws -> any MTLCommandBuffer {
        guard frame.windows.values.allSatisfy({ $0.tiles.allSatisfy { $0.texture.device === queue.device } }),
              target.device === queue.device, target.pixelFormat == .bgra8Unorm,
              frame.size == CGSize(width: target.width, height: target.height),
              let buffer = queue.makeCommandBuffer() else { throw MVGSurfaceError.unavailable }
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = target
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 0)
        pass.colorAttachments[0].storeAction = .store
        guard let encoder = buffer.makeRenderCommandEncoder(descriptor: pass) else { throw MVGSurfaceError.unavailable }
        encoder.setRenderPipelineState(pipeline)
        let sx = 2 / frame.size.width, sy = -2 / frame.size.height
        for page in frame.pages {
            guard let window = frame.windows[page.number] else { continue }
            for tile in window.tiles {
                let r = tile.region
                let x = page.frame.width / window.pageSize.width
                let y = page.frame.height / window.pageSize.height
                let left = page.frame.minX + CGFloat(r.x) * x
                let top = page.frame.minY + CGFloat(r.y) * y
                var rect = SIMD4<Float>(Float(left * sx - 1), Float(top * sy + 1),
                                        Float(CGFloat(r.width) * x * sx), Float(CGFloat(r.height) * y * sy))
                encoder.setVertexBytes(&rect, length: MemoryLayout.size(ofValue: rect), index: 0)
                encoder.setFragmentTexture(tile.texture, index: 0)
                encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
            }
        }
        encoder.endEncoding()
        buffer.addCompletedHandler { _ in withExtendedLifetime(frame) {} }
        return buffer
    }
}

/// One persistent transparent, viewport-sized layer between paper and selection.
@MainActor
final class PDFMetalSurface: MTKView {
    private final class Refresh: NSObject {
        weak var owner: PDFMetalSurface?
        @MainActor @objc func tick(_ link: CADisplayLink) {
            guard let owner, owner.pending != nil, let window = owner.window else {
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

    private var refreshLink: CADisplayLink?
    private var setup: Task<(PDFMetalDocument, ScreenCompositor), Error>?
    private var compositor: ScreenCompositor?
    private var source: CGPDFDocument?
    private var work: Task<Void, Never>?
    private var cached: ScreenFrame?
    private var pending: ScreenFrame?
    private var generation = 0
    private var retries = 0
    private var submitting = false
    private var requested = [ScreenPage]()
    private(set) var active = Set<Int>()
    var changed: (() -> Void)?
    private(set) var presented = 0
    private(set) var submitted = 0

    #if os(macOS)
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    #endif

    init(device: any MTLDevice) {
        super.init(frame: .zero, device: device)
        isPaused = true
        enableSetNeedsDisplay = true
        autoResizeDrawable = false
        colorPixelFormat = .bgra8Unorm
        framebufferOnly = true
        #if os(macOS)
        (layer as? CAMetalLayer)?.colorspace = CGColorSpace(name: CGColorSpace.sRGB)
        layer?.isOpaque = false
        #else
        isOpaque = false
        backgroundColor = .clear
        isUserInteractionEnabled = false
        #endif
        isHidden = true
    }

    required init(coder: NSCoder) { fatalError("Programmatic page surface") }

    func reset() {
        generation &+= 1
        refreshLink?.invalidate()
        refreshLink = nil
        setup?.cancel()
        setup = nil
        work?.cancel()
        work = nil
        source = nil
        cached = nil
        pending = nil
        requested = []
        isHidden = true
        active = []
    }

    func update(document: CGPDFDocument, bytes: Data, pages: [ScreenPage], size: CGSize) {
        if source !== document { reset(); source = document }
        guard pages != requested || drawableSize != size else { return }
        generation &+= 1
        work?.cancel()
        requested = pages
        drawableSize = size
        retries = 0
        refreshLink?.invalidate()
        refreshLink = nil
        pending = cached?.preview(pages, size: size)
        active = Set(pages.map(\.number))
        if let pending, !pending.pages.isEmpty {
            requestDisplay()
        } else {
            pending = nil
            isHidden = true
        }
        let token = generation
        let old = cached
        if setup == nil {
            let pipeline = compositor
            setup = Task.detached(priority: .userInitiated) {
                try Task.checkCancellation()
                guard let device = MTLCreateSystemDefaultDevice() else { throw ScreenCompositor.MVGSurfaceError.unavailable }
                return try (PDFMetalDocument(data: bytes), pipeline ?? ScreenCompositor(device: device))
            }
        }
        guard let setup else { return }
        work = Task { [weak self] in
            do {
                let (doc, output) = try await setup.value
                guard !Task.isCancelled, self?.generation == token else { return }
                self?.compositor = output
                let result = try await ScreenFrame.render(pages, size: size, document: doc, previous: old)
                guard let self, self.generation == token, !Task.isCancelled else { return }
                self.cached = result
                self.pending = result
                self.active = Set(result.windows.keys)
                if result.windows.count != pages.count { self.changed?() }
                if self.active.isEmpty { self.pending = nil; self.isHidden = true }
                else { self.requestDisplay() }
            } catch {
                if self?.generation == token { self?.fallback() }
            }
        }
    }

    private func fallback() {
        pending = nil
        isHidden = true
        active = []
        changed?()
    }

    private func retryWhenVisible() {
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

    private func requestDisplay() {
        isHidden = false
        #if os(macOS)
        needsDisplay = true
        #else
        setNeedsDisplay()
        #endif
    }

    override func draw(_ rect: CGRect) {
        guard !submitting, refreshLink == nil, let frame = pending, let compositor, window != nil else { return }
        guard let drawable = currentDrawable else {
            guard retries < 8 else { fallback(); return }
            retries += 1
            retryWhenVisible()
            return
        }
        guard let buffer = try? compositor.encode(frame, into: drawable.texture) else {
            fallback()
            return
        }
        submitting = true
        submitted += 1
        let token = generation
        pending = nil
        drawable.addPresentedHandler { [weak self] item in
            let time = item.presentedTime
            Task { @MainActor in
                guard let self else { return }
                self.submitting = false
                if self.generation == token, time > 0, !frame.isPreview { self.presented += 1 }
                if self.pending == nil, self.generation == token, time == 0 {
                    guard self.retries < 8 else { self.fallback(); return }
                    self.retries += 1
                    self.pending = frame
                    self.retryWhenVisible()
                    return
                }
                if self.pending != nil { self.requestDisplay() }
            }
        }
        buffer.present(drawable)
        buffer.commit()
    }
}
