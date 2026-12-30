import MetalKit
@_spi(PDFRendering) import PDFCore
@_spi(PDFReplay) import PDFRenderer

/// Integral top-left device pixels relative to the current viewport.
struct ScreenPage: Equatable, Sendable {
    let number: Int
    let box: CGPDFBox
    let rotation: Int32
    let frame: CGRect
    let visible: CGRect
    var revision: PDFPage.ScreenRevision?
    var mode: AnnotationMode = .screen
}

extension ScreenPage {
    static func density(_ native: CGFloat, for size: CGSize) -> CGFloat {
        min(native, 8192 / max(size.width, size.height), sqrt(16_000_000 / (size.width * size.height)))
    }

    @MainActor init?(page: PDFPage, number: Int, box: PDFDisplayBox, frame: CGRect,
                     viewport: CGRect, density: CGFloat) {
        let rect = CGRect(x: ((frame.minX - viewport.minX) * density).rounded(),
                          y: ((frame.minY - viewport.minY) * density).rounded(),
                          width: (frame.width * density).rounded(), height: (frame.height * density).rounded())
        let clip = rect.intersection(CGRect(x: 0, y: 0, width: (viewport.width * density).rounded(),
                                             height: (viewport.height * density).rounded()))
        guard !clip.isEmpty, let snapshot = try? page.screenRevision() else { return nil }
        self.init(number: number, box: page.screenBox(box), rotation: Int32(page.rotation), frame: rect,
                  visible: clip.offsetBy(dx: -rect.minX, dy: -rect.minY),
                  revision: snapshot.document === page.screenBase?.document ? nil : snapshot, mode: snapshot.mode)
    }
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

    // Coverage is evaluated in the page's own integral pixel grid.
    func coversViewport(_ requested: [ScreenPage]) -> Bool {
        guard isPreview, !pages.isEmpty, pages == requested else { return false }
        return pages.allSatisfy { page in
            guard let window = windows[page.number] else { return false }
            return window.pageSize == page.frame.size && window.coverage.contains(page.visible)
        }
    }

    // preview() has already filtered revisions, boxes and rotations.
    func coversSpread(_ requested: [ScreenPage]) -> Bool {
        pages.count > 1 && windows.count == pages.count && coversViewport(requested)
    }

    func coversPreview(_ requested: [ScreenPage]) -> Bool {
        guard isPreview, !pages.isEmpty, pages == requested else { return false }
        return pages.allSatisfy { page in
            guard let window = windows[page.number] else { return false }
            let scale = CGAffineTransform(scaleX: window.pageSize.width / page.frame.width,
                                          y: window.pageSize.height / page.frame.height)
            return window.coverage.contains(page.visible.applying(scale).intersection(
                CGRect(origin: .zero, size: window.pageSize)))
        }
    }

    static func continuesPan(from old: [ScreenPage], to next: [ScreenPage]) -> Bool {
        var overlap = false
        for page in next {
            guard let prior = old.first(where: { $0.number == page.number }) else { continue }
            guard prior.frame.size == page.frame.size, prior.box == page.box,
                  prior.rotation == page.rotation, prior.revision == page.revision,
                  prior.mode == page.mode else { return false }
            if prior.visible.intersects(page.visible) { overlap = true }
        }
        return overlap
    }

    /// Keep only the intersection between the old raster and the new view.
    /// In particular, never reuse another page's texture as a zoom preview.
    func preview(_ pages: [ScreenPage], size: CGSize) -> Self {
        let matched = pages.filter { next in
            windows[next.number] != nil && self.pages.contains { $0.number == next.number && $0.box == next.box && $0.rotation == next.rotation && $0.revision == next.revision && $0.mode == next.mode }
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

    // A jump from a page break back into a full-height column need not
    // detach the layer. Keep its last drawable unchanged until replacement.
    func canReplaceColumn(with next: [ScreenPage], size: CGSize) -> Bool {
        guard self.size == size, !isPreview, !pages.isEmpty, next.count == 1,
              let target = next.first, target.visible.height == size.height,
              target.revision == nil else { return false }
        return pages.allSatisfy { old in
            old.number != target.number && windows[old.number] != nil &&
                old.frame.minX == target.frame.minX && old.frame.size == target.frame.size &&
                old.box == target.box && old.rotation == target.rotation &&
                old.mode == target.mode && old.revision == nil
        }
    }

    static func canOverlap(_ pages: [ScreenPage], previous: ScreenFrame?, limit: Int,
                           compact: Bool) -> Bool {
        guard limit >= 96 << 20, (2...12).contains(pages.count) else { return false }
        // On iPad limit overlap to the first transition from a single page.
        // Keep zoom, scrolling and larger spreads on the existing reuse path.
        if compact {
            guard previous?.pages.count == 1,
                  pages.reduce(CGFloat.zero, { $0 + $1.frame.width * $1.frame.height }) <= 2_097_152
            else { return false }
        }
        return pages.allSatisfy {
            $0.revision == nil && $0.mode == .screen && $0.frame.width * $0.frame.height <= 1_048_576 &&
                previous?.windows[$0.number]?.pageSize != $0.frame.size
        }
    }

    // A fitted page can cross the viewport in a few refreshes. On a vertical
    // miss, finish the small page once instead of rerasterizing overlapping
    // 256-pixel margins. Keep the original visible rect for composition.
    static func scrollRegion(_ page: ScreenPage, previous: ScreenFrame?, remaining: Int) -> CGRect {
        let bounds = CGRect(origin: .zero, size: page.frame.size)
        let area = bounds.width * bounds.height
        guard area <= 2_097_152, area * 4 <= CGFloat(remaining),
              page.visible.width == bounds.width, page.revision == nil,
              previous?.windows[page.number]?.coverage.contains(page.visible) != true else {
            return page.visible
        }
        return bounds
    }

    // Start while there is still overscan for live scrolling. Ignore tiny
    // movements near the initial position and motion away from the missing edge.
    func refill(from old: [ScreenPage], to next: [ScreenPage]) -> ScreenPage? {
        guard next.count == 1, let page = next.first, page.revision == nil,
              page.visible.width == page.frame.width,
              let prior = old.first(where: { $0.number == page.number }),
              prior.frame.minX == page.frame.minX, prior.frame.size == page.frame.size,
              let window = windows[page.number], window.pageSize == page.frame.size,
              window.tiles.count == 1, window.coverage.contains(page.visible) else { return nil }
        let bounds = CGRect(origin: .zero, size: page.frame.size)
        guard let strip = PDFMetalDocument.fittedStrip(window.coverage, in: bounds) else { return nil }
        let down = strip.minY > 0
        let remaining = down ? strip.minY - page.visible.maxY : page.visible.minY - strip.maxY
        guard remaining <= 208, down ? prior.frame.minY > page.frame.minY : prior.frame.minY < page.frame.minY
        else { return nil }
        return ScreenPage(number: page.number, box: page.box, rotation: page.rotation,
                          frame: page.frame, visible: bounds, mode: page.mode)
    }

    // Only speculate inside the last half viewport of a fitted column.
    static func neighbor(from old: [ScreenPage], to next: [ScreenPage]) -> Int? {
        guard next.count == 1, let page = next.first, page.revision == nil,
              page.visible.width == page.frame.width,
              let prior = old.first(where: { $0.number == page.number }),
              prior.frame.size == page.frame.size, prior.frame.minX == page.frame.minX else { return nil }
        let delta = prior.frame.minY - page.frame.minY
        let distance = delta > 0 ? page.frame.height - page.visible.maxY : page.visible.minY
        guard delta != 0, distance <= min(512, page.visible.height / 2) else { return nil }
        return page.number + (delta > 0 ? 1 : -1)
    }

    // Keep at most one extra fitted BGRA page. Account for row and heap
    // alignment separately from the logical pixel count.
    static let neighborLimit = 8 << 20
    static let neighborAllocationLimit = 9 << 20

    func addingNeighbor(_ other: Self, for next: [ScreenPage]) -> Self? {
        guard let candidate = other.pages.first, other.pages.count == 1,
              let window = other.windows[candidate.number],
              let page = next.first(where: { $0.number == candidate.number }),
              candidate.frame.size == page.frame.size, candidate.revision == nil,
              page.revision == nil, candidate.mode == page.mode, candidate.box == page.box,
              candidate.rotation == page.rotation, window.pageSize == page.frame.size,
              window.coverage.contains(page.visible) else { return nil }
        var combined = windows
        combined[page.number] = window
        let result = Self(size: size, pages: pages.filter { $0.number != page.number } + [page], windows: combined).preview(next, size: size)
        return result.coversViewport(next) ? result : nil
    }

    static func isLargeReduction(_ page: ScreenPage, previous: ScreenFrame?) -> Bool {
        guard let old = previous?.windows[page.number]?.pageSize else { return false }
        return old.width >= 2 * page.frame.width && old.height >= 2 * page.frame.height
    }

    enum PageStage: String, Sendable { case prepared, completed }
    typealias PageProbe = @Sendable (Int, PageStage, Double, Double) -> Void

    static func render(_ pages: [ScreenPage], size: CGSize, document: PDFMetalDocument,
                       previous: ScreenFrame?, limit: Int = 96 << 20, serial: Bool = false,
                       trimOverscan: Bool = true, extendTrimmed: Bool = true,
                       scrolling: Bool = false, probe: PageProbe? = nil) async throws -> Self {
        var windows = [Int: Window]()
        var bytes = 0
        #if os(macOS)
        let compact = false
        #else
        let compact = true
        #endif
        // One preparation at a time preserves document cache generation.
        // At most two outstanding submissions. Charge actual allocations below.
        if !serial && canOverlap(pages, previous: previous, limit: limit, compact: compact) {
            try await withThrowingTaskGroup(of: (Int, Window?).self) { group in
                var pending = 0
                for page in pages {
                    try Task.checkCancellation()
                    if pending == 2, let (number, result) = try await group.next() {
                        windows[number] = result
                        pending -= 1
                    }
                    do {
                        let start = probe == nil ? 0 : CACurrentMediaTime()
                        let draw = try await document.prepareSmallViewport(
                            page: page.number, box: page.box, rotation: page.rotation,
                            pixels: page.frame.size, visible: page.visible,
                            shrinking: trimOverscan && isLargeReduction(page, previous: previous))
                        probe?(page.number, .prepared, start, CACurrentMediaTime())
                        group.addTask {
                            let result = try? await draw()
                            if result != nil { probe?(page.number, .completed, start, CACurrentMediaTime()) }
                            return (page.number, result)
                        }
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
        for page in pages where windows[page.number] == nil {
            try Task.checkCancellation()
            let renderer: PDFMetalDocument
            if let revision = page.revision {
                renderer = PDFMetalDocument(screen: revision)
                await renderer.shareDisplayDriver(with: document)
            } else {
                renderer = document
            }
            // First drop overscan and serialize small tiles. Only sacrifice
            // resolution if the visible pixels themselves cannot be retained.
            let attempts: [(CGFloat, Int?)] = [(1, nil), (1, 512), (0.5, 256), (0.25, 128)]
            for (scale, edge) in attempts {
                try Task.checkCancellation()
                let pixels = CGSize(width: max(1, (page.frame.width * scale).rounded()),
                                    height: max(1, (page.frame.height * scale).rounded()))
                let region = scrolling && pages.count <= 2 && edge == nil
                    ? scrollRegion(page, previous: previous, remaining: limit - bytes) : page.visible
                let visible = region.applying(CGAffineTransform(
                    scaleX: pixels.width / page.frame.width, y: pixels.height / page.frame.height))
                    .integral.intersection(CGRect(origin: .zero, size: pixels))
                let area = edge == nil ? PDFMetalDocument.viewportCoverage(pixels: pixels, visible: visible) : visible
                guard area.width * area.height * 4 <= CGFloat(limit - bytes) else { continue }
                do {
                    let start = probe == nil ? 0 : CACurrentMediaTime()
                    let result = try await renderer.screenViewport(page: page.number, box: page.box,
                        rotation: page.rotation, pixels: pixels, visible: visible,
                        previous: previous?.windows[page.number], mode: page.mode, tileLimit: edge,
                        extendTrimmed: extendTrimmed) {
                        probe?(page.number, .prepared, start, CACurrentMediaTime())
                    }
                    probe?(page.number, .completed, start, CACurrentMediaTime())
                    let cost = result.tiles.reduce(0) { $0 + $1.texture.allocatedSize }
                    guard cost <= limit - bytes else { continue }
                    bytes += cost
                    windows[page.number] = result
                    break
                } catch {
                    try Task.checkCancellation()
                }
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

// Two tickets at most on the ordered queue. A three-drawable layer can
// accept the next motion sample while the last presentation is pending.
struct ScreenSubmissions {
    private var outstanding = Set<Int>()
    private var zoomGeneration: Int?
    private var lastCommit: Double?
    private var resuming: (id: Int, panRate: Int)?
    private(set) var submitted = 0
    var busy: Bool { !outstanding.isEmpty }

    func allows(generation: Int, preview: Bool, stream: Bool = false,
                panTime: @autoclosure () -> Double? = nil) -> Bool {
        guard outstanding.count < 2 else { return false }
        if let resuming {
            // Keep the first refresh protected after idle. A second complete
            // cached pan can use the spare drawable on the next input tick.
            // Split the first and second intervals midway to tolerate jitter.
            guard stream, !preview, resuming.id == submitted, resuming.panRate > 0,
                  let lastCommit, let now = panTime(),
                  now - lastCommit >= 1.5 / Double(resuming.panRate) else { return false }
        }
        return !busy || (!preview && zoomGeneration == generation) ||
            (stream && outstanding.count == 1 && outstanding.contains(submitted))
    }

    mutating func begin(zoomPreview: Int?, time: Double? = nil, continuous: Bool = false,
                        panRate: @autoclosure () -> Int = 0) -> Int {
        submitted += 1
        // A compositor waking from idle can skip the first drawable if the
        // next replaces it too soon. Only cached pans can overlap recovery.
        if let time {
            if continuous, outstanding.isEmpty, let lastCommit, time - lastCommit > 0.25 {
                resuming = (submitted, zoomPreview == nil ? panRate() : 0)
            }
            lastCommit = time
        }
        outstanding.insert(submitted)
        zoomGeneration = zoomPreview
        return submitted
    }

    // A delayed zero-time preview callback must not requeue stale pixels.
    mutating func finish(_ id: Int) -> Bool {
        if resuming?.id == id { resuming = nil }
        guard outstanding.remove(id) != nil, id == submitted else { return false }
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
    // Optional QA readback is encoded after composition and before presentation.
    var frameProbe: ((Int, ScreenFrame, [ScreenPage], any MTLTexture, any MTLCommandBuffer) -> Void)?
    // QA only. IDs associate coalesced requests with the pass producing the tiles.
    var motionProbe: ((String, Int, Double) -> Void)?
    var pageProbe: ScreenFrame.PageProbe?
    var serialSpreads = false
    var trimZoomOverscan = true
    var extendZoomWindow = true
    private var requestedAt = 0.0
    private var readyAt = 0.0

    private var refreshLink: CADisplayLink?
    private var setup: Task<(PDFMetalDocument, ScreenCompositor), Error>?
    private var compositor: ScreenCompositor?
    private var source: CGPDFDocument?
    private var neighborWork: Task<Void, Never>?
    private var neighborFrame: (frame: ScreenFrame, isRefill: Bool)?
    private var neighborNumber: Int?

    private func dropNeighbor() {
        neighborWork?.cancel()
        neighborWork = nil
        neighborFrame = nil
        neighborNumber = nil
    }

    private func prepareNeighbor(_ number: Int, size: CGSize, previous: ScreenFrame.Window? = nil,
                                 lookup: (Int) -> ScreenPage?) {
        guard number > 0, number != neighborNumber, let setup else { return }
        dropNeighbor()
        guard let page = lookup(number), page.revision == nil,
              page.frame.width <= size.width,
              page.frame.width * page.frame.height * 4 <= CGFloat(ScreenFrame.neighborLimit),
              page.visible == CGRect(origin: .zero, size: page.frame.size) else { return }
        // Deferred viewport replay has no page lookup. Leave the slot free
        // so the next live scroll sample can start the same request.
        neighborNumber = number
        motionProbe?(previous == nil ? "prefetch" : "refill", number, CACurrentMediaTime())
        neighborWork = Task { [weak self] in
            guard let (doc, _) = try? await setup.value, !Task.isCancelled,
                  let window = try? await doc.screenViewport(page: number, box: page.box,
                      rotation: page.rotation, pixels: page.frame.size, visible: page.visible,
                      previous: previous, mode: page.mode, finishFitted: previous != nil), !Task.isCancelled,
                  let self, self.neighborNumber == number else { return }
            let cost = window.tiles.reduce(0) { $0 + $1.texture.allocatedSize }
            self.motionProbe?(previous == nil ? "bytes" : "refillBytes", number, Double(cost))
            guard cost <= ScreenFrame.neighborAllocationLimit else { return }
            let frame = ScreenFrame(size: size, pages: [page], windows: [number: window])
            self.neighborFrame = (frame, previous != nil)
            self.motionProbe?(previous == nil ? "prefetched" : "refilled", number, CACurrentMediaTime())
        }
    }

    private var work: Task<Void, Never>?
    private var cached: ScreenFrame?
    private var pending: ScreenFrame?
    private var deferredViewport: [ScreenPage]?
    private var continuing = false
    private var cachedPan = false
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
        dropNeighbor()
        setup?.cancel()
        setup = nil
        work?.cancel()
        work = nil
        deferredViewport = nil
        cachedPan = false
        continuing = false
        source = nil
        cached = nil
        pending = nil
        requested = []
        isHidden = true
        active = []
    }

    func update(document: CGPDFDocument, base: PDFPage.ScreenRevision, pages: [ScreenPage], size: CGSize,
                continuousColumn: Bool = false, lookup: (Int) -> ScreenPage? = { _ in nil }) {
        if source !== document { reset(); source = document }
        deferredViewport = nil
        guard pages != requested || drawableSize != size else { return }
        let pan = drawableSize == size && ScreenFrame.continuesPan(from: requested, to: pages)
        let vertical = pan && pages.contains { next in
            requested.contains { $0.number == next.number && $0.frame.minY != next.frame.minY }
        }
        let neighbor = vertical ? ScreenFrame.neighbor(from: requested, to: pages) : nil
        var preview = cached?.preview(pages, size: size)
        let refill = continuousColumn && vertical ? preview?.refill(from: requested, to: pages) : nil
        if let number = neighborNumber, number != (refill?.number ?? neighbor) || (refill != nil && neighborFrame != nil) {
            if vertical, let neighborFrame, let hit = cached?.addingNeighbor(neighborFrame.frame, for: pages) {
                preview = hit
                // The old margin may already be exhausted by the time this result is used.
                motionProbe?(neighborFrame.isRefill ? "refillHit" : "hit", number, CACurrentMediaTime())
            }
            dropNeighbor()
        }
        let scaling = drawableSize == size && preview?.isZoomPreview == true
        let incomplete = scaling && preview?.coversPreview(pages) != true
        // Keep one interpreter pass alive when every display tick asks for
        // another nearby window. Only the newest viewport may consume it.
        if (pan || incomplete), work != nil, cached != nil {
            motionProbe?("defer", generation, CACurrentMediaTime())
            deferredViewport = pages
            return
        }
        cachedPan = false
        continuing = pan || scaling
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
        let column = attached && cached?.canReplaceColumn(with: pages, size: size) == true
        let replace = column || (attached && cached?.canReplaceInPlace(with: pages, size: size) == true)
        generation &+= 1
        work?.cancel()
        work = nil
        requested = pages
        drawableSize = size
        retries = 0
        refreshLink?.invalidate()
        refreshLink = nil
        pending = preview
        let zoom = attached && pending?.isZoomPreview == true
        active = Set(pages.map(\.number))
        // No second drawable is needed when every visible pixel is already
        // available at the requested resolution. Present this frame once.
        if extendZoomWindow, var frame = pending,
           (spread && frame.coversSpread(pages)) || (pan && frame.coversViewport(pages)) {
            if let current = pages.first, let window = frame.windows[current.number],
               (neighbor != nil || refill != nil) {
                // Drop the trailing page before allocating another page.
                if frame.windows.count > 1 {
                    frame = ScreenFrame(size: size, pages: pages, windows: [current.number: window])
                }
                if window.coverage.contains(CGRect(origin: .zero, size: current.frame.size)) {
                    if let neighbor { prepareNeighbor(neighbor, size: size, lookup: lookup) }
                } else if let refill {
                    prepareNeighbor(current.number, size: size, previous: window) { _ in refill }
                }
            }
            cachedPan = pan
            frame.isPreview = false
            cached = frame
            pending = frame
            if observe != nil { readyAt = CACurrentMediaTime() }
            requestDisplay()
            return
        }
        // Keep the last complete frame until a missing edge is ready.
        // Disjoint spreads still clear old content with a transparent preview.
        if (pan || incomplete), !isHidden {
            pending = nil
        } else if let pending, !pending.pages.isEmpty || spread {
            if observe != nil { readyAt = CACurrentMediaTime() }
            requestDisplay()
        } else {
            pending = nil
            if !replace { isHidden = true }
        }
        let token = generation
        motionProbe?("prepare", token, CACurrentMediaTime())
        let old = cached
        let trim = trimZoomOverscan
        let extend = extendZoomWindow
        let serial = serialSpreads
        let probe = pageProbe
        if setup == nil {
            let pipeline = compositor
            setup = Task.detached(priority: .userInitiated) {
                try Task.checkCancellation()
                guard let device = MTLCreateSystemDefaultDevice() else { throw ScreenCompositor.MVGSurfaceError.unavailable }
                #if os(macOS)
                PDFMetalDocument.prewarm()
                #endif
                return try (PDFMetalDocument(screen: base), pipeline ?? ScreenCompositor(device: device))
            }
        }
        guard let setup else { return }
        work = Task { [weak self] in
            defer { if self?.generation == token { self?.work = nil } }
            do {
                let (doc, output) = try await setup.value
                guard !Task.isCancelled, self?.generation == token else { return }
                self?.compositor = output
                let result = try await ScreenFrame.render(pages, size: size, document: doc, previous: old,
                                                         serial: serial, trimOverscan: trim,
                                                         extendTrimmed: extend, scrolling: vertical, probe: probe)
                guard let self, self.generation == token, !Task.isCancelled else { return }
                self.motionProbe?("ready", token, CACurrentMediaTime())
                if let latest = self.deferredViewport {
                    self.work = nil
                    if result.windows.count == pages.count { self.cached = result }
                    self.update(document: document, base: base, pages: latest, size: size)
                    return
                }
                if self.observe != nil { self.readyAt = CACurrentMediaTime() }
                if result.windows.count != pages.count { self.requested = [] }
                self.cached = result
                self.pending = result
                self.active = Set(result.windows.keys)
                if result.windows.count != pages.count { self.changed?() }
                if self.active.isEmpty {
                    self.pending = nil
                    // Retain only a preview of the same revision and pages.
                    self.isHidden = old?.preview(pages, size: size).pages.isEmpty ?? true
                } else if replace || spread || zoom, self.submissions.allows(generation: token, preview: false),
                          self.refreshLink == nil, self.window != nil {
                    // Called after asynchronous preparation, outside layout and
                    // draw callbacks. MTKView.draw() manages drawable lifetime.
                    self.draw()
                } else {
                    self.requestDisplay()
                }
            } catch {
                if self?.generation == token { self?.setup = nil; self?.fallback() }
            }
        }
    }

    private func fallback() {
        // A later invalidation of the same viewport must be able to retry.
        requested = []
        pending = nil
        active = []
        changed?()
    }

    private func retry(_ frame: ScreenFrame) {
        guard retries < 8 else { fallback(); return }
        retries += 1
        pending = frame
        retryWhenVisible()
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
              submissions.allows(generation: generation, preview: frame.isPreview,
                                 stream: continuing && (layer as? CAMetalLayer)?.maximumDrawableCount == 3,
                                 panTime: cachedPan ? CACurrentMediaTime() : nil) else { return }
        let drawTime = observe == nil ? 0 : CACurrentMediaTime()
        guard let drawable = currentDrawable,
              let buffer = try? compositor.encode(frame, into: drawable.texture) else {
            retry(frame)
            return
        }
        let token = generation
        pending = nil
        // Leave room for the displayed drawable. A two-buffer layer may
        // otherwise block the main thread in currentDrawable.
        // When panning the same spread, a reused window or a narrow strip
        // can be ready well before the preview reaches the display.
        let pan = extendZoomWindow && frame.isPreview && frame.pages.count > 1 &&
            frame.pages.count == requested.count && frame.pages.count == frame.windows.count &&
            frame.pages.allSatisfy { frame.windows[$0.number]?.pageSize == $0.frame.size }
        let overlap = (frame.isZoomPreview || pan) && drawable.layer.maximumDrawableCount >= 3
        #if os(macOS)
        let id = submissions.begin(zoomPreview: overlap ? token : nil,
                                   time: CACurrentMediaTime(), continuous: continuing,
                                   panRate: cachedPan ? (window?.screen?.maximumFramesPerSecond ?? 0) : 0)
        #else
        let id = submissions.begin(zoomPreview: overlap ? token : nil)
        #endif
        motionProbe?("encode", token, CACurrentMediaTime())
        frameProbe?(id, frame, requested, drawable.texture, buffer)
        let observer = observe
        if let observer {
            let request = requestedAt, ready = readyAt, commit = CACurrentMediaTime()
            buffer.addCompletedHandler { command in
                observer(.gpu(id: id, request: request, ready: ready, draw: drawTime, commit: commit,
                              start: command.gpuStartTime, end: command.gpuEndTime, completed: CACurrentMediaTime()))
            }
        }
        // A command error can prevent presentation altogether. Retire the
        // ticket exactly once even if a zero-time callback also arrives.
        buffer.addCompletedHandler { [weak self] command in
            guard command.status == .error else { return }
            Task { @MainActor in
                guard let self else { return }
                let latest = self.submissions.finish(id)
                if latest, self.generation == token, self.pending == nil {
                    self.retry(frame)
                } else if self.pending != nil, !self.submissions.busy || self.continuing {
                    self.requestDisplay()
                }
            }
        }
        drawable.addPresentedHandler { [weak self] item in
            let time = item.presentedTime
            let callback = observer == nil ? 0 : CACurrentMediaTime()
            Task { @MainActor in
                guard let self else { return }
                observer?(.display(id: id, presented: time, callback: callback, main: CACurrentMediaTime()))
                guard self.submissions.finish(id) else {
                    if self.pending != nil, !self.submissions.busy || self.continuing { self.requestDisplay() }
                    return
                }
                if self.generation == token, time > 0, !frame.isPreview {
                    self.lastPresentationTime = time
                    self.presented += 1
                }
                if self.pending == nil, self.generation == token, time == 0 {
                    self.retry(frame)
                    return
                }
                if self.pending != nil { self.requestDisplay() }
            }
        }
        buffer.present(drawable)
        buffer.commit()
    }
}
