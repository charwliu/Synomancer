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

    var isZoomPreview: Bool {
        isPreview && pages.contains { page in
            guard let window = windows[page.number] else { return false }
            return window.pageSize != page.frame.size
        }
    }

    /// Keep only the intersection between the old raster and the new view.
    /// In particular, never reuse another page's texture as a zoom preview.
    func preview(_ pages: [ScreenPage], size: CGSize) -> Self {
        let matched = pages.filter { next in
            windows[next.number] != nil && self.pages.contains { $0.number == next.number && $0.box == next.box && $0.rotation == next.rotation }
        }
        return Self(size: size, pages: matched, windows: windows, isPreview: true)
    }

    // A page turn can leave the last presented drawable attached until the
    // replacement arrives. Never project old pixels into a different layout.
    func canReplaceInPlace(with next: [ScreenPage], size: CGSize) -> Bool {
        guard self.size == size, !isPreview, pages.count == 1, next.count == 1,
              let old = pages.first, let page = next.first, windows[old.number] != nil else { return false }
        return old.number != page.number && old.frame == page.frame && old.visible == page.visible
            && old.box == page.box && old.rotation == page.rotation
    }

    static func render(_ pages: [ScreenPage], size: CGSize, document: PDFMetalDocument,
                       previous: ScreenFrame?) async throws -> Self {
        var windows = [Int: Window]()
        let limit = 96 << 20
        var bytes = 0
        #if os(macOS)
        // Cold spreads only. Leave tile reuse, zoom grids and near-budget
        // admission on the serial path. One preparation at a time preserves
        // the document cache generation, even when GPU work overlaps.
        // At most 48 MiB of nominal BGRA output. Charge actual allocations below.
        if pages.count > 1, pages.count <= 12, pages.allSatisfy({
            $0.frame.width * $0.frame.height <= 1_048_576 &&
                previous?.windows[$0.number]?.pageSize != $0.frame.size
        }) {
            try await withThrowingTaskGroup(of: (Int, Window?).self) { group in
                var pending = 0
                for page in pages {
                    try Task.checkCancellation()
                    if pending == 2, let (number, result) = try await group.next() {
                        windows[number] = result
                        pending -= 1
                    }
                    do {
                        let draw = try await document.prepareSmallViewport(
                            page: page.number, box: page.box, rotation: page.rotation,
                            pixels: page.frame.size, visible: page.visible)
                        group.addTask { (page.number, try? await draw()) }
                        pending += 1
                    } catch {
                        try Task.checkCancellation()
                    }
                }
                for try await (number, result) in group { windows[number] = result }
            }
            try Task.checkCancellation()
            // A failed submission may reflect transient budget pressure.
            // Retry missing pages alone after draining both tickets.
            for page in pages {
                guard let result = windows[page.number] else { continue }
                let cost = result.tiles.reduce(0) { $0 + $1.texture.allocatedSize }
                if cost <= limit - bytes { bytes += cost }
                else { windows.removeValue(forKey: page.number) }
            }
        }
        #endif
        for page in pages where windows[page.number] == nil {
            try Task.checkCancellation()
            let area = PDFMetalDocument.viewportCoverage(pixels: page.frame.size, visible: page.visible)
            guard area.width * area.height * 4 <= CGFloat(limit - bytes) else { continue }
            do {
                let result = try await document.renderViewport(
                    page: page.number, box: page.box, rotation: page.rotation,
                    pixels: page.frame.size, visible: page.visible, previous: previous?.windows[page.number])
                let cost = result.tiles.reduce(0) { $0 + $1.texture.allocatedSize }
                guard cost <= limit - bytes else { continue }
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
    private enum Pipeline {
        case render(any MTLRenderPipelineState)
        #if os(macOS)
        case compute(clear: any MTLComputePipelineState, composite: any MTLComputePipelineState)
        #endif
    }
    private let pipeline: Pipeline

    init(device: any MTLDevice, preferCompute: Bool = true) throws {
        guard let queue = device.makeCommandQueue(maxCommandBufferCount: 3) else { throw MVGSurfaceError.unavailable }
        self.queue = queue
        let library = try device.makeDefaultLibrary(bundle: .module)
        #if os(macOS)
        if preferCompute, device.supportsFamily(.apple4) || device.supportsFamily(.mac2),
           let clear = library.makeFunction(name: "page_clear"),
           let composite = library.makeFunction(name: "page_composite"),
           let clearState = try? device.makeComputePipelineState(function: clear),
           let compositeState = try? device.makeComputePipelineState(function: composite) {
            pipeline = .compute(clear: clearState, composite: compositeState)
            return
        }
        #endif
        let descriptor = MTLRenderPipelineDescriptor()
        descriptor.colorAttachments[0].pixelFormat = .bgra8Unorm
        descriptor.vertexFunction = library.makeFunction(name: "page_vertex")
        descriptor.fragmentFunction = library.makeFunction(name: "page_pixel")
        pipeline = .render(try device.makeRenderPipelineState(descriptor: descriptor))
    }

    enum MVGSurfaceError: Error { case unavailable }

    func encode(_ frame: ScreenFrame, into target: any MTLTexture) throws -> any MTLCommandBuffer {
        guard frame.windows.values.allSatisfy({ $0.tiles.allSatisfy { $0.texture.device === queue.device } }),
              target.device === queue.device, target.pixelFormat == .bgra8Unorm,
              frame.size == CGSize(width: target.width, height: target.height),
              let buffer = queue.makeCommandBuffer() else { throw MVGSurfaceError.unavailable }
        switch pipeline {
        #if os(macOS)
        case let .compute(clear, composite):
            try encodeCompute(frame, into: target, buffer: buffer, clear: clear, composite: composite)
        #endif
        case let .render(state):
            try encodeRender(frame, into: target, buffer: buffer, pipeline: state)
        }
        buffer.addCompletedHandler { _ in withExtendedLifetime(frame) {} }
        return buffer
    }

    #if os(macOS)
    var usesCompute: Bool {
        if case .compute = pipeline { return true }
        return false
    }

    private func encodeCompute(_ frame: ScreenFrame, into target: any MTLTexture,
                               buffer: any MTLCommandBuffer, clear: any MTLComputePipelineState,
                               composite: any MTLComputePipelineState) throws {
        guard !target.isFramebufferOnly, target.usage.isEmpty || target.usage.contains(.shaderWrite),
              let encoder = buffer.makeComputeCommandEncoder() else { throw MVGSurfaceError.unavailable }
        defer { encoder.endEncoding() }
        func dispatch(_ state: any MTLComputePipelineState, _ width: Int, _ height: Int) {
            let w = state.threadExecutionWidth
            let h = min(8, state.maxTotalThreadsPerThreadgroup / w)
            encoder.dispatchThreads(MTLSize(width: width, height: height, depth: 1),
                                    threadsPerThreadgroup: MTLSize(width: w, height: h, depth: 1))
        }
        encoder.setComputePipelineState(clear)
        encoder.setTexture(target, index: 0)
        dispatch(clear, target.width, target.height)
        encoder.setComputePipelineState(composite)
        encoder.setTexture(target, index: 1)
        for page in frame.pages {
            guard let window = frame.windows[page.number] else { continue }
            let sx = page.frame.width / window.pageSize.width
            let sy = page.frame.height / window.pageSize.height
            for tile in window.tiles {
                let r = tile.region
                let left = page.frame.minX + CGFloat(r.x) * sx
                let top = page.frame.minY + CGFloat(r.y) * sy
                // Both neighbours evaluate their shared boundary from the same source coordinate.
                let right = page.frame.minX + CGFloat(r.x + r.width) * sx
                let bottom = page.frame.minY + CGFloat(r.y + r.height) * sy
                let x = max(0, Int(ceil(left - 0.5))), y = max(0, Int(ceil(top - 0.5)))
                let endX = min(target.width, Int(ceil(right - 0.5)))
                let endY = min(target.height, Int(ceil(bottom - 0.5)))
                guard endX > x, endY > y else { continue }
                var origin = SIMD2<UInt32>(UInt32(x), UInt32(y))
                var rect = SIMD4<Float>(Float(left), Float(top), Float(right - left), Float(bottom - top))
                encoder.setTexture(tile.texture, index: 0)
                encoder.setBytes(&origin, length: MemoryLayout.size(ofValue: origin), index: 0)
                encoder.setBytes(&rect, length: MemoryLayout.size(ofValue: rect), index: 1)
                dispatch(composite, endX - x, endY - y)
            }
        }
    }
    #endif

    private func encodeRender(_ frame: ScreenFrame, into target: any MTLTexture,
                              buffer: any MTLCommandBuffer, pipeline: any MTLRenderPipelineState) throws {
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
    }
}

// The compositor uses one ordered Metal queue. Allow one final drawable
// behind its own zoom preview, never behind another request or final frame.
struct ScreenSubmissions {
    private var count = 0
    private var zoomGeneration: Int?
    private(set) var submitted = 0
    var busy: Bool { count != 0 }

    func allows(generation: Int, preview: Bool) -> Bool {
        !busy || (!preview && zoomGeneration == generation)
    }

    mutating func begin(zoomPreview: Int?) -> Int {
        count += 1
        submitted += 1
        zoomGeneration = zoomPreview
        return submitted
    }

    // A delayed zero-time preview callback must not requeue stale pixels.
    mutating func finish(_ id: Int) -> Bool {
        count -= 1
        guard id == submitted else { return false }
        zoomGeneration = nil
        return true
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

    // Optional Release probe. A skipped drawable can report presentation
    // before its GPU completion handler runs. Join both records by submission.
    enum Sample: Sendable {
        case gpu(id: Int, request: Double, ready: Double, draw: Double, commit: Double,
                 start: Double, end: Double, completed: Double)
        case display(id: Int, presented: Double, callback: Double, main: Double)
    }
    var observe: (@Sendable (Sample) -> Void)?
    private var requestedAt = 0.0
    private var readyAt = 0.0

    private var refreshLink: CADisplayLink?
    private var setup: Task<(PDFMetalDocument, ScreenCompositor), Error>?
    private var compositor: ScreenCompositor?
    private var source: CGPDFDocument?
    private var work: Task<Void, Never>?
    private var cached: ScreenFrame?
    private var pending: ScreenFrame?
    private var generation = 0
    private var retries = 0
    private var submissions = ScreenSubmissions()
    private var requested = [ScreenPage]()
    private(set) var active = Set<Int>()
    var changed: (() -> Void)?
    private(set) var presented = 0
    private(set) var lastPresentationTime = 0.0
    var submitted: Int { submissions.submitted }

    #if os(macOS)
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    #endif

    init(device: any MTLDevice) {
        super.init(frame: .zero, device: device)
        isPaused = true
        enableSetNeedsDisplay = true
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
        requestedAt = observe == nil ? 0 : CACurrentMediaTime()
        readyAt = 0
        #if os(macOS)
        let visible = window?.occlusionState.contains(.visible) == true
        #else
        let visible = window?.isHidden == false && window?.windowScene?.activationState == .foregroundActive
        #endif
        // Hiding a live Metal layer between pages can discard the next
        // drawable even after the GPU finishes the composition.
        let attached = visible && !isHidden && !submissions.busy && refreshLink == nil && presented > 0
        let spread = attached && pages.count > 1 && cached?.size == size
        let replace = attached && cached?.canReplaceInPlace(with: pages, size: size) == true
        generation &+= 1
        work?.cancel()
        requested = pages
        drawableSize = size
        retries = 0
        refreshLink?.invalidate()
        refreshLink = nil
        pending = cached?.preview(pages, size: size)
        let zoom = attached && pending?.isZoomPreview == true
        active = Set(pages.map(\.number))
        // Across disjoint spreads, submit a transparent preview instead of
        // detaching the layer. The paper below stays visible, and no old
        // page is sampled at a new position.
        if let pending, !pending.pages.isEmpty || spread {
            if observe != nil { readyAt = CACurrentMediaTime() }
            requestDisplay()
        } else {
            pending = nil
            if !replace { isHidden = true }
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
                if self.observe != nil { self.readyAt = CACurrentMediaTime() }
                self.cached = result
                self.pending = result
                self.active = Set(result.windows.keys)
                if result.windows.count != pages.count { self.changed?() }
                if self.active.isEmpty {
                    self.pending = nil
                    self.isHidden = true
                } else if replace || spread || zoom, self.submissions.allows(generation: token, preview: false),
                          self.refreshLink == nil, self.window != nil {
                    // Called after asynchronous preparation, outside layout and
                    // draw callbacks. MTKView.draw() manages drawable lifetime.
                    self.draw()
                } else {
                    self.requestDisplay()
                }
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
        guard refreshLink == nil, let frame = pending, let compositor, window != nil,
              submissions.allows(generation: generation, preview: frame.isPreview) else { return }
        let drawTime = observe == nil ? 0 : CACurrentMediaTime()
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
        let token = generation
        pending = nil
        // Leave room for the displayed drawable. A two-buffer layer may
        // otherwise block the main thread in currentDrawable.
        let zoom = frame.isZoomPreview && drawable.layer.maximumDrawableCount >= 3
        let id = submissions.begin(zoomPreview: zoom ? token : nil)
        let observer = observe
        if let observer {
            let request = requestedAt, ready = readyAt, commit = CACurrentMediaTime()
            buffer.addCompletedHandler { command in
                observer(.gpu(id: id, request: request, ready: ready, draw: drawTime, commit: commit,
                              start: command.gpuStartTime, end: command.gpuEndTime, completed: CACurrentMediaTime()))
            }
        }
        drawable.addPresentedHandler { [weak self] item in
            let time = item.presentedTime
            let callback = observer == nil ? 0 : CACurrentMediaTime()
            Task { @MainActor in
                guard let self else { return }
                observer?(.display(id: id, presented: time, callback: callback, main: CACurrentMediaTime()))
                guard self.submissions.finish(id) else {
                    if !self.submissions.busy, self.pending != nil { self.requestDisplay() }
                    return
                }
                if self.generation == token, time > 0, !frame.isPreview {
                    self.lastPresentationTime = time
                    self.presented += 1
                }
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
