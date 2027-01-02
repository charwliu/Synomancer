@_spi(Reader) import MVGPresentation
import MetalKit
import CoreText
@_spi(PDFRendering) import PDFCore
@_spi(PDFReplay) import PDFRenderer

// The adapter decides which motion is covered and how long to protect
// the first frame after idle. Admission and retirement are surface-local.
struct ScreenSubmissions {
    private var scheduler = MVGFrameScheduler()
    mutating func detach() { scheduler.detach() }
    var submitted: Int { scheduler.submitted }
    var busy: Bool { scheduler.busy }

    func allows(generation: Int, preview: Bool, stream: Bool = false, drawableCount: Int = 3,
                motionTime: @autoclosure () -> Double? = nil) -> Bool {
        scheduler.allows(generation: generation, preview: preview, drawableCount: drawableCount,
                         stream: stream, coveredTime: motionTime())
    }

    mutating func begin(zoomPreview: Int?, time: Double? = nil, continuous: Bool = false,
                        motionRate: @autoclosure () -> Int = 0) -> Int {
        func delay() -> Double? {
            let rate = motionRate()
            return rate > 0 ? (zoomPreview == nil ? 1.5 : 2.5) / Double(rate) : nil
        }
        return scheduler.begin(previewGeneration: zoomPreview, time: time, continuous: continuous,
                               recoveryDelay: delay())
    }

    mutating func retire(_ id: Int, time: Double?) -> MVGFrameScheduler.Outcome {
        scheduler.retire(id, presentedTime: time)
    }

    mutating func finish(_ id: Int) -> Bool {
        retire(id, time: nil) == .retry
    }
}

/// One persistent transparent, viewport-sized layer between paper and selection.
@MainActor
final class PDFMetalSurface: MVGMetalHost {
    override var hasPendingFrame: Bool { pending != nil }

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

    private let pageWindow = PDFMetalWindow()
    private var compositor: ScreenCompositor?

    private var work: Task<Void, Never>?
    private var pending: ScreenFrame?
    private var compositedFrame: ScreenFrame?
    private var linkOverlays = ScreenLinkOverlays()
    private var deferredViewport: [ScreenPage]?
    private var continuing = false
    private var cachedPan = false
    private var generation = 0
    private var retries = 0
    private var submissions = ScreenSubmissions()
    #if os(iOS)
    private var displayScheduled = false
    #endif
    private var requested = [ScreenPage]()
    private(set) var active = Set<Int>()
    var changed: (() -> Void)?
    private(set) var presented = 0
    private(set) var lastPresentationTime = 0.0
    private var finalGeneration: Int?
    private var afterFinalPresentation: (page: Int, completion: () -> Void)?
    var submitted: Int { submissions.submitted }

    override func displayPendingFrame() {
        #if os(iOS)
        guard !displayScheduled else { return }
        displayScheduled = true
        // UIKit can defer a Metal invalidation while the scroll view or the
        // on-screen keyboard is changing layout. Submit the newest ready frame
        // after layout, using the same path for initial frames and viewport changes.
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.displayScheduled = false
            guard self.pending != nil, !self.awaitingRefresh else { return }
            guard self.canPresent else { self.retryWhenVisible(); return }
            self.isHidden = false
            self.draw()
        }
        #else
        super.displayPendingFrame()
        #endif
    }

    func finishAfterPresentation(of page: Int, _ completion: @escaping () -> Void) {
        afterFinalPresentation = (page, completion)
        finishPresentationIfReady()
    }

    func cancelAnnotationPresentation() {
        afterFinalPresentation = nil
    }

    private func finishPresentationIfReady() {
        guard finalGeneration == generation, deferredViewport == nil, let waiting = afterFinalPresentation,
              requested.contains(where: { $0.number == waiting.page }) else { return }
        afterFinalPresentation = nil
        waiting.completion()
    }

    override func windowChanged(attached: Bool) {
        submissions.detach()
        if attached {
            if pending != nil { displayPendingFrame() }
            else if work == nil, !requested.isEmpty {
                requested = []
                changed?()
            }
        } else {
            pageWindow.trimCache()
            finalGeneration = nil
        }
    }

    func setLinkOverlays(_ overlays: ScreenLinkOverlays, redraw: Bool = true) {
        guard overlays != linkOverlays else { return }
        linkOverlays = overlays
        guard redraw else { return }
        if pending == nil { pending = compositedFrame }
        if pending != nil { displayPendingFrame() }
    }

    func reset(for document: PDFDocumentRef? = nil, keepingDrawable: Bool = false) {
        generation &+= 1
        cancelRefresh()
        pageWindow.reset(for: document)
        work?.cancel()
        work = nil
        deferredViewport = nil
        cachedPan = false
        continuing = false
        pending = nil
        compositedFrame = nil
        linkOverlays = ScreenLinkOverlays()
        requested = []
        if !keepingDrawable {
            isHidden = true
            active = []
        }
    }

    func update(document: PDFDocumentRef, base: PDFPage.ScreenRevision, pages: [ScreenPage], size: CGSize,
                continuousColumn: Bool = false, lookup: (Int) -> ScreenPage? = { _ in nil }) {
        if pageWindow.document !== document { reset(for: document) }
        deferredViewport = nil
        guard pages != requested || drawableSize != size else { return }
        let pan = drawableSize == size && ScreenFrame.continuesPan(from: requested, to: pages)
        let vertical = pan && pages.contains { next in
            requested.contains { $0.number == next.number && $0.frame.minY != next.frame.minY }
        }
        let (preview, neighbor, refill) = pageWindow.preview(
            from: requested, to: pages, size: size, vertical: vertical,
            continuousColumn: continuousColumn, probe: motionProbe)
        let cached = pageWindow.cached
        let scaling = drawableSize == size && preview?.isZoomPreview == true
        let incomplete = scaling && preview?.coversPreview(pages) != true
        // Keep one interpreter pass alive when every display tick asks for
        // another nearby window. Only the newest viewport may consume it.
        if (pan || incomplete), work != nil, preview?.coversPreview(pages) != true {
            motionProbe?("defer", generation, CACurrentMediaTime())
            deferredViewport = pages
            return
        }
        cachedPan = false
        continuing = pan || scaling
        requestedAt = observe == nil ? 0 : CACurrentMediaTime()
        readyAt = 0
        // Hiding a live Metal layer between pages can discard the next
        // drawable even after the GPU finishes the composition.
        let keepDrawable = !isHidden && drawableSize == size
        let attached = canPresent && keepDrawable && !awaitingRefresh && presented > 0
        let spread = attached && pages.count > 1 && cached?.size == size
        let column = attached && cached?.canReplaceColumn(with: pages, size: size) == true
        let replace = column || (attached && cached?.canReplaceInPlace(with: pages, size: size) == true)
        generation &+= 1
        work?.cancel()
        work = nil
        compositedFrame = nil
        requested = pages
        if drawableSize != size { drawableSize = size }
        retries = 0
        cancelRefresh()
        guard let viewport = try? pageWindow.request(pages, size: size) else {
            fallback()
            return
        }
        pending = preview.flatMap { prepared($0, for: viewport) }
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
                    if let neighbor {
                        pageWindow.prepareNeighbor(neighbor, size: size, probe: motionProbe, lookup: lookup)
                    }
                } else if let refill {
                    pageWindow.prepareNeighbor(current.number, size: size, previous: window, probe: motionProbe) { _ in refill }
                }
            }
            cachedPan = pan
            frame.isPreview = false
            pageWindow.cached = frame
            pending = prepared(frame, for: viewport)
            if observe != nil { readyAt = CACurrentMediaTime() }
            displayPendingFrame()
            return
        }
        // Keep the last frame attached until every visible page has tiles.
        if keepDrawable, pending?.coversPreview(pages) != true {
            pending = nil
        } else if let pending, !pending.pages.isEmpty {
            if observe != nil { readyAt = CACurrentMediaTime() }
            #if os(macOS)
            if scaling && !incomplete && !isHidden && canPresent {
                // Leave layout before drawing. Collapse same-turn changes and let
                // the presentation callback handle a saturated queue.
                let ticket = generation
                Task { @MainActor [weak self] in
                    guard let self, self.generation == ticket, self.pending?.isZoomPreview == true else { return }
                    if self.submissions.allows(generation: ticket, preview: true, stream: true) {
                        self.draw()
                    } else {
                        self.requestDisplay()
                    }
                }
            } else {
                requestDisplay()
            }
            #else
            displayPendingFrame()
            #endif
        } else {
            pending = nil
            if !keepDrawable { isHidden = true }
        }
        let token = generation
        motionProbe?("prepare", token, CACurrentMediaTime())
        let old = cached
        // A bounded vertical viewport can prepare its first page once before
        // motion exhausts overscan. Keep the normal preview path for zooms.
        let prepareScrollCoverage = vertical || (continuousColumn && old == nil && pages.count == 1)
        let trim = trimZoomOverscan
        let extend = extendZoomWindow
        let serial = serialSpreads
        let probe = pageProbe
        let setup = pageWindow.renderer(for: base, reusing: compositor)
        work = Task { [weak self] in
            defer { if self?.generation == token { self?.work = nil } }
            do {
                let (doc, pipeline) = try await setup.value
                guard !Task.isCancelled, self?.generation == token else { return }
                self?.compositor = pipeline
                let source = PDFMetalWindow.RasterSource(document: doc, pages: pages, previous: old,
                                                         serial: serial, trimOverscan: trim, extendTrimmed: extend,
                                                         scrolling: prepareScrollCoverage, probe: probe)
                let output = try await viewport.prepare(from: source, quality: .final)
                guard let self, self.generation == token, self.pageWindow.accepts(output.presentation),
                      !Task.isCancelled else { return }
                var result = output.frame
                result.presentation = output.presentation
                self.motionProbe?("ready", token, CACurrentMediaTime())
                let complete = result.coversVisible(pages)
                if let latest = self.deferredViewport {
                    self.work = nil
                    if complete { self.pageWindow.cached = result }
                    self.update(document: document, base: base, pages: latest, size: size,
                                continuousColumn: continuousColumn)
                    return
                }
                if self.observe != nil { self.readyAt = CACurrentMediaTime() }
                if !complete {
                    self.requested = []
                    self.changed?()
                    // Do not replace a visible page with a drawable that clears
                    // it while the remaining tiles are unavailable.
                    if keepDrawable { return }
                }
                self.pageWindow.cached = result
                self.pending = result
                self.active = Set(result.windows.keys)
                if self.active.isEmpty {
                    self.pending = nil
                    // Retain only a preview of the same revision and pages.
                    self.isHidden = old?.preview(pages, size: size).pages.isEmpty ?? true
                } else {
                    #if os(macOS)
                    if replace || spread || zoom, self.submissions.allows(generation: token, preview: false),
                          !self.awaitingRefresh, self.window != nil {
                        // Asynchronous preparation has already left layout.
                        self.draw()
                        return
                    }
                    #endif
                    self.displayPendingFrame()
                }
            } catch {
                if self?.generation == token { self?.pageWindow.invalidateRenderer(); self?.fallback() }
            }
        }
    }

    private func prepared(_ frame: ScreenFrame, for viewport: MVGViewport) -> ScreenFrame? {
        guard let presentation = try? frame.presenting(viewport), pageWindow.accepts(presentation) else { return nil }
        var frame = frame
        frame.presentation = presentation
        return frame
    }

    private func fallback() {
        // A later invalidation of the same viewport must be able to retry.
        requested = []
        pending = nil
        compositedFrame = nil
        active = []
        changed?()
    }

    private struct LinkLabelKey: Hashable {
        let title: String
        let width: Int
        let size: Int
    }

    private var linkLabelTextures = [LinkLabelKey: any MTLTexture]()

    private func linkLabel(_ region: ScreenLinkRegion) -> MVGFrameLabel? {
        guard let title = region.title, !title.isEmpty, let device else { return nil }
        let width = Int(min(2048, region.rect.width - 6 * region.density))
        let size = Int(min(24 * region.density, region.rect.height * 0.44))
        guard width >= 8, size >= 6 else { return nil }
        let key = LinkLabelKey(title: String(title.prefix(512)), width: width, size: size)
        let texture: any MTLTexture
        if let cached = linkLabelTextures[key] {
            texture = cached
        } else {
            let attributes: [NSAttributedString.Key: Any] = [
                .init(kCTFontAttributeName as String): CTFontCreateWithName("HelveticaNeue-Medium" as CFString, CGFloat(size), nil),
                .init(kCTForegroundColorAttributeName as String): CGColor(gray: 1, alpha: 1),
            ]
            func line(_ text: String) -> CTLine {
                CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: attributes) as CFAttributedString)
            }
            let full = line(key.title)
            let shortened = CTLineGetTypographicBounds(full, nil, nil, nil) > Double(width - 2)
            let text = shortened ? CTLineCreateTruncatedLine(full, Double(width - 2), .middle, line("…")) ?? line("…") : full
            var ascent: CGFloat = 0
            var descent: CGFloat = 0
            let advance = CTLineGetTypographicBounds(text, &ascent, &descent, nil)
            let w = min(width, max(1, Int(ceil(advance)) + 2))
            let h = max(1, Int(ceil(ascent + descent)) + 2)
            let format = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue
            guard let space = CGColorSpace(name: CGColorSpace.sRGB),
                  let canvas = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8,
                                         bytesPerRow: w * 4, space: space, bitmapInfo: format),
                  let bytes = canvas.data else { return nil }
            canvas.textPosition = CGPoint(x: 1, y: ceil(descent) + 1)
            CTLineDraw(text, canvas)
            let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: w, height: h,
                                                                      mipmapped: false)
            descriptor.storageMode = .shared
            descriptor.usage = .shaderRead
            guard let rendered = device.makeTexture(descriptor: descriptor) else { return nil }
            rendered.replace(region: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0, withBytes: bytes, bytesPerRow: w * 4)
            if linkLabelTextures.count >= 128 { linkLabelTextures.removeAll(keepingCapacity: true) }
            linkLabelTextures[key] = rendered
            texture = rendered
        }
        let widthInPixels = CGFloat(texture.width), heightInPixels = CGFloat(texture.height)
        return MVGFrameLabel(rect: CGRect(x: (region.rect.midX - widthInPixels / 2).rounded(),
                                          y: (region.rect.midY - heightInPixels / 2).rounded(),
                                          width: widthInPixels, height: heightInPixels), texture: texture)
    }

    private func retry(_ frame: ScreenFrame) {
        if canPresent {
            guard retries < 8 else { fallback(); return }
            retries += 1
        }
        pending = frame
        retryWhenVisible()
    }

    private func coversMotion(_ frame: ScreenFrame) -> Bool {
        cachedPan || (frame.isZoomPreview && frame.coversPreview(requested))
    }

    override func draw(_ rect: CGRect) {
        guard !awaitingRefresh, let frame = pending, let presentation = frame.presentation,
              pageWindow.accepts(presentation), let compositor, window != nil,
              submissions.allows(generation: generation, preview: frame.isPreview,
                                 stream: continuing, drawableCount: (layer as? CAMetalLayer)?.maximumDrawableCount ?? 2,
                                 motionTime: coversMotion(frame) ? CACurrentMediaTime() : nil) else { return }
        #if os(macOS)
        guard window?.isVisible == true else { retryWhenVisible(); return }
        #endif
        let drawTime = observe == nil ? 0 : CACurrentMediaTime()
        let links = frame.linkRegions(overlays: linkOverlays)
            .filter { $0.rect.intersects(CGRect(origin: .zero, size: frame.size)) }
        let tints = links.map { MVGFrameTint(rect: $0.rect, color: SIMD4(0.16, 0.61, 0.94, $0.title == nil ? 0.16 : 0.72)) }
            + links.flatMap(\.selectionTints)
        let labels = links.compactMap(linkLabel)
        guard let (drawable, buffer) = try? acquire(presentation, using: compositor, tints: tints, labels: labels) else {
            retry(frame)
            return
        }
        let token = generation
        pending = nil
        compositedFrame = frame
        pageWindow.submitted(presentation)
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
                                   motionRate: coversMotion(frame) ? (window?.screen?.maximumFramesPerSecond ?? 0) : 0)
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
        MVGFrameScheduler.submit(buffer, drawable: drawable, measure: observer != nil) { [weak self] time, callback in
            guard let self else { return }
            #if !targetEnvironment(simulator)
            if let time {
                observer?(.display(id: id, presented: time, callback: callback, main: CACurrentMediaTime()))
            }
            #endif
            switch self.submissions.retire(id, time: time) {
            case .duplicate:
                return
            case .superseded:
                guard !self.submissions.busy || self.continuing else { return }
            case .retry:
                if self.generation == token, self.pending == nil {
                    self.retry(frame)
                    return
                }
            case .displayed(let stamp):
                if self.generation == token, presentation.quality == .final {
                    self.lastPresentationTime = stamp
                    self.presented += 1
                    if !self.requested.isEmpty, frame.coversVisible(self.requested) {
                        self.finalGeneration = token
                        self.finishPresentationIfReady()
                    }
                }
            }
            #if os(macOS)
            // A presentation returned a drawable. Submit the newest
            // covered frame before AppKit coalesces another display cycle.
            if let next = self.pending, self.continuing, self.canPresent, !self.awaitingRefresh,
               self.cachedPan || (next.isZoomPreview && next.coversPreview(self.requested)),
               self.submissions.allows(generation: self.generation, preview: next.isPreview, stream: true) {
                self.draw()
                return
            }
            #endif
            if self.pending != nil { self.displayPendingFrame() }
        }
    }
}
