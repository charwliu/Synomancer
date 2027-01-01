#if READER_LIBRARY_TESTS
import AppKit
import PDFCore
import GraphicsCore
import PDFViewer
#else
import PDFKit
#endif
import QuartzCore
import Metal
import os.signpost

private func tilePoint(_ point: CGPoint) -> Point2D { .init(x: point.x, y: point.y) }
private func tileSize2D(_ size: CGSize) -> Size2D { .init(width: size.width, height: size.height) }
private func tileBox(_ rect: CGRect) -> Rect2D {
    .init(origin: tilePoint(rect.origin), size: tileSize2D(rect.size))
}
private func platformBox(_ rect: Rect2D) -> CGRect {
    CGRect(x: rect.origin.x, y: rect.origin.y, width: rect.size.width, height: rect.size.height)
}

extension PDFRaster {
    var bounds: CGRect { platformBox(pageBounds) }
    var size: CGSize { CGSize(width: pixelSize.width, height: pixelSize.height) }
    var region: CGRect { platformBox(displayRect) }
    var sample: CGRect { platformBox(sampleRect) }

    init(session: UUID, index: Int, box: Int, bounds: CGRect, rotation: Int, size: CGSize,
         region: CGRect, sample: CGRect, tileSize: Int, bleed: Int) {
        self.init(session: session, index: index, box: box, pageBounds: tileBox(bounds),
                  rotation: rotation, pixelSize: tileSize2D(size), displayRect: tileBox(region),
                  sampleRect: tileBox(sample), tileSize: tileSize, bleed: bleed)
    }

    static func tiles(size: CGSize, visible: CGRect, edge: Int = 512, bleed: Int = 2) -> [(CGRect, CGRect)] {
        pixelTiles(size: tileSize2D(size), visible: tileBox(visible), edge: edge, bleed: bleed)
            .map { (platformBox($0.0), platformBox($0.1)) }
    }
}

extension PDFOverlayKey {
    var crop: CGRect { platformBox(cropRect) }
    init(paper: PDFRaster, crop: CGRect, marks: [Mark], transient: [Appearance]?, owner: UUID? = nil) {
        self.init(paper: paper, cropRect: tileBox(crop), marks: marks, transient: transient, owner: owner)
    }
}

// The PDFKit comparison layers require stable image identities while mounted.
// Weak entries keep unmounted layers from pinning Metal allocations.
@MainActor private let comparisonImages = NSMapTable<PDFSurface, CGImage>.weakToWeakObjects()

extension PDFSurface {
    @MainActor var comparisonImage: CGImage? {
        if let existing = comparisonImages.object(forKey: self) { return existing }
        let storage = Unmanaged.passRetained(self)
        guard let provider = CGDataProvider(dataInfo: storage.toOpaque(), data: buffer.contents(),
                                            size: bytesPerRow * height, releaseData: { info, _, _ in
            if let info { Unmanaged<PDFSurface>.fromOpaque(info).release() }
        }) else { storage.release(); return nil }
        let alpha: CGImageAlphaInfo = opaque ? .noneSkipLast : .premultipliedLast
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let image = CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
                                  bytesPerRow: bytesPerRow, space: space, bitmapInfo: .init(rawValue: alpha.rawValue),
                                  provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
        else { return nil }
        comparisonImages.setObject(image, forKey: self)
        return image
    }
}

extension PDFRenderScheduler {
    func image(_ key: PDFRaster) -> CGImage? { surface(key)?.comparisonImage }
}

// Legacy comparison clients still supply platform drawing closures.
extension PDFSurface {
    static func draw(width: Int, height: Int, stride: Int, alpha: CGImageAlphaInfo,
                     space: CGColorSpace, paint: (CGContext) throws -> Void) rethrows -> PDFSurface? {
        guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                      bytesPerRow: stride, space: space, bitmapInfo: alpha.rawValue),
              let bytes = context.data else { return nil }
        try paint(context)
        context.flush()
        return copy(width: width, height: height, stride: stride, opaque: alpha == .noneSkipLast,
                    bytes: Data(bytes: bytes, count: stride * height), rowBytes: stride)
    }
}

extension PDFOverlayKey {
    func bitmap(_ draw: (CGContext) throws -> Void) rethrows -> PDFSurface? {
        try PDFSurface.draw(width: Int(crop.width), height: Int(crop.height), stride: stride,
                              alpha: .premultipliedLast, space: CGColorSpaceCreateDeviceRGB()) { context in
            context.translateBy(x: -crop.minX, y: crop.maxY - paper.size.height)
            let size = paper.bounds.size
            let rotated = !paper.rotation.isMultiple(of: 180)
            context.scaleBy(x: paper.size.width / (rotated ? size.height : size.width),
                            y: paper.size.height / (rotated ? size.width : size.height))
            try draw(context)
        }
    }
}

extension PDFDocument: PDFRenderSource {}

enum PDFPreparation: Sendable { case ready, native, failed }

@MainActor
public protocol PDFViewportRestoring: AnyObject {
    var fitMode: PDFFitMode? { get }
    var readingViewport: CGRect { get }
    func capturePageTurnOrigin() -> () -> Void
}

#if os(macOS) || PDF_DIRECT_TEST
@MainActor
public final class PDFPageBuffer {
    public init(scheduler: PDFRenderScheduler = .shared, submissionLimit: Int = 2) {
        precondition((1...2).contains(submissionLimit))
        self.submissionLimit = submissionLimit
        self.scheduler = scheduler
    }

    // Geometry is separate from the layer tree. Only the Metal canvas ever
    // publishes pixels. Weak references don't extend the scheduler's leases.
    final class Tile: Equatable {
        static func == (lhs: Tile, rhs: Tile) -> Bool { lhs === rhs }
        weak var host: CALayer?
        weak var surface: PDFSurface?
        @MainActor var image: CGImage? { surface?.comparisonImage }
        var frame = CGRect.zero
        var ink: Tile?
        init(host: CALayer, surface: PDFSurface) {
            self.host = host
            self.surface = surface
        }
    }

    var presentedTime: Double? { primary.canvas?.presentedTime }

    var mountedTiles: [Tile] {
        var tiles = visible.sorted { $0.key < $1.key }.flatMap { $0.value.layers }
        tiles += back
        return tiles.filter { $0.host != nil }
    }

    var mountedOverlays: [(PDFRaster, PDFOverlayKey?, CGImage?)] {
        zip(primary.displayed ?? [], primary.layers).map { spec, tile in
            (spec, primary.marks.first { $0.paper == spec }, tile.ink?.image)
        }
    }

    private weak var managedDocument: PDFDocument?
    private var identity: PDFRenderIdentity?

    func bindManagedDocument(_ document: PDFDocument, identity: PDFRenderIdentity) {
        managedDocument = document
        self.identity = identity
    }

    private weak var source: PDFDocument?
    private let scheduler: PDFRenderScheduler
    private var nativeRequest: UInt64?
    private let owner = UUID()
    private var session = UUID()
    private var generation: UInt64 = 0
    static let didTakeOver = Notification.Name("ReaderPDFPageBuffer.didTakeOver")
    private(set) var metrics = PDFRenderMetrics()
    #if os(macOS)
    // Preserve individual taps during preparation and Metal takeover. Held
    // keys only drive idle frames, so releasing a key never leaves a backlog.
    private var pendingKeyTurns: [Bool] = []
    private var suppressMomentum = false

    public func ignoresScrollMomentum(_ event: NSEvent) -> Bool {
        if event.momentumPhase.isEmpty {
            if event.phase.contains(.began) || event.scrollingDeltaY != 0 { suppressMomentum = false }
            return false
        }
        return suppressMomentum
    }

    public func pageKey(_ forward: Bool, repeating: Bool, turn: (Bool) -> Void) {
        suppressMomentum = true
        if metrics.current != nil {
            if !repeating { pendingKeyTurns.append(forward) }
            return
        }
        pendingKeyTurns.removeAll()
        turn(forward)
    }

    public func resumePageKeys(enabled: Bool, turn: (Bool) -> Void) {
        guard !pendingKeyTurns.isEmpty else { return }
        // Starting the next request clears the previous navigation state.
        // Keep the remaining taps local until the new request owns them.
        var turns = pendingKeyTurns[...]
        pendingKeyTurns.removeAll()
        guard enabled else { return }
        while let forward = turns.popFirst() {
            turn(forward)
            if metrics.current != nil {
                pendingKeyTurns = Array(turns)
                return
            }
        }
    }
    #endif

    private var committing = false
    private var recovering: UUID?
    private var pendingPresentation: UUID?
    public var defersPosition: Bool { committing || nativeRequest != nil || recovering != nil || pendingPresentation != nil || waiting != nil }

    // Transfer the short-lived overlay lease across prepare → stage. A
    // transient image is evicted immediately when its last pin goes away.
    private var prepared: UUID?
    private func releasePrepared() {
        if let prepared { self.prepared = nil; scheduler.release(prepared) }
    }
    private var waiting: UUID?
    private var retryPrediction: UUID?
    // Keep object identities alive only in their originating viewport.
    private var predictedInk: [UUID: [PDFAnnotation]] = [:]
    private var speculative: [[PDFRaster]: UUID] = [:]
    // Every visible spread owns its own front and pending lease. The staging
    // scratch space is shared only during synchronous main-actor transactions.
    @MainActor
    private final class Spread {
        var canvas: PDFMetalCanvas?
        var pending: PDFMetalCanvas?
        var submitting = false
        var openingWaiters: [@MainActor @Sendable (PDFPreparation) -> Void] = []

        func finishOpening(_ result: PDFPreparation) {
            let waiters = openingWaiters
            openingWaiters.removeAll()
            for waiter in waiters { waiter(result) }
        }

        func cancelSubmission() {
            submitting = false
            pending?.retire()
            pending = nil
            finishOpening(.failed)
        }

        func clearCanvas() {
            cancelSubmission()
            canvas?.retire()
            canvas = nil
        }

        var pan = PDFPanHistory()
        var ticket: UUID?
        var layers: [Tile] = []
        var displayed: [PDFRaster]?
        var marks: Set<PDFOverlayKey> = []
        var refresh: UUID?
        var refreshing: [PDFRaster]?
        var refreshingMarks: Set<PDFOverlayKey> = []
    }
    private var primary = Spread()
    private weak var recoveryView: PDFView?
    private var restoreOrigin: (() -> Void)?
    private var recovery: (spread: Spread, restore: () -> Void)?
    private var visible: [Int: Spread] = [:]
    private weak var reusing: Spread?
    private var backTicket: UUID?
    private var lastIndex: Int?
    private var lastTurn: CFTimeInterval?
    private var forward = true
    private var intervals: [Double] = []
    private var durations: [Double] = []
    private(set) var requestedPage: PDFPage?
    private var back: [Tile] = []
    private var staged: [PDFRaster]?
    private var stagedMarks: Set<PDFOverlayKey> = []
    private var enabled = true
    private var budget: Int { scheduler.limit }

    isolated deinit { reset() }

    func setEnabled(_ enabled: Bool) {
        self.enabled = enabled
        if !enabled { reset() }
    }

    public func cancelRequest() {
        generation &+= 1
        for queued in metalQueue { queued.resume.resume(returning: false) }
        metalQueue.removeAll()
        releasePrepared()
        recovering = nil
        requestedPage = nil
        pendingPresentation = nil
        if !committing {
            #if os(macOS)
            pendingKeyTurns.removeAll()
            #endif
            nativeRequest = nil
            metrics.finish(metrics.current, .cancelled)
            if recovery != nil { reject(primary, in: recoveryView, navigation: true) }
        }
        if let waiting { scheduler.release(waiting) }
        waiting = nil
        cancelRefresh()
    }

    private var reuseCooldown = 0
    private var spare: PDFMetalCanvas?
    private(set) var reusedCanvases = 0
    #if PDF_RENDER_WINDOW && os(macOS)
    private(set) var mountedAttempts = 0
    private(set) var mountedTurns = 0
    #endif

    private func recycle(_ canvas: PDFMetalCanvas?) {
        guard let canvas else { return }
        if reuseCooldown > 0 {
            reuseCooldown -= 1
            canvas.retire()
            return
        }
        guard !scheduler.constrained, canvas.capacity <= scheduler.limit, canvas.park() else { canvas.retire(); return }
        spare?.retire()
        spare = canvas
    }

    private func discardRecovery(recycleCanvas: Bool = false) {
        if let recovery {
            self.recovery = nil
            if recycleCanvas {
                recycle(recovery.spread.canvas)
                recovery.spread.canvas = nil
            }
            retire(recovery.spread)
        }
    }

    private func cancelRefresh() {
        for spread in visible.values { cancelRefresh(spread) }
    }

    private func cancelRefresh(_ spread: Spread) {
        spread.refreshing = nil
        spread.refreshingMarks.removeAll()
        if let id = spread.refresh { spread.refresh = nil; scheduler.release(id) }
    }

    private func retire(_ spread: Spread, preservingRefresh: Bool = false) {
        dropQueued(spread)
        spread.clearCanvas()
        if !preservingRefresh { cancelRefresh(spread) }
        if let id = spread.ticket, id == pendingPresentation {
            pendingPresentation = nil
            metrics.finish(metrics.current, .cancelled)
        }
        spread.layers.forEach { $0.host = nil }
        spread.layers.removeAll()
        spread.displayed = nil
        spread.marks.removeAll()
        spread.pan = .init()
        if let id = spread.ticket { spread.ticket = nil; scheduler.release(id) }
    }

    private func cancelPrefetch() {
        stopPreview()
        scrollPlan = nil
        scroll = .init()
        rowBytes = 0
        rowHeight = 1
        retryPrediction = nil
        for id in speculative.values { scheduler.release(id) }
        speculative.removeAll()
        predictedInk.removeAll()
    }

    public func reset() {
        suspend()
        scheduler.close(session, owner: owner)
        session = UUID()
        source = nil
        lastIndex = nil
        reuseCooldown = 0
        lastTurn = nil
        intervals.removeAll()
        durations.removeAll()
    }

    func suspend(keepingPaper: Bool = false) {
        // An annotation change invalidates the displayed layers, but the
        // immutable paper underneath may still serve the next presentation.
        let keep: Set<PDFRaster> = keepingPaper
            ? Set(visible.values.flatMap { $0.displayed ?? [] }) : []
        // Teardown and permission changes must never reattach old content.
        discardRecovery()
        releaseIdleResources()
        cancelRequest()
        cancelPrefetch()
        discardBack()
        for spread in visible.values { retire(spread) }
        visible.removeAll()
        retire(primary)
        scheduler.retain(keep, session: session, owner: owner)
    }

    // Invalidate whole affected spreads, preserving other rows and paper.
    // A pending navigation can own a separate recovery front and staging ticket.
    func annotationsChanged(in view: PDFView) {
        guard let document = view.document, document === source else { return }
        guard !defersPosition, staged == nil, recovery == nil, view.currentSelection == nil,
              !document.isLocked, view.window != nil, let focus = view.currentPage else {
            suspend(keepingPaper: true)
            return
        }
        releasePrepared()
        cancelPrefetch()
        refreshVisible(focus, in: view, invalidatingAnnotations: true)
    }

    private var preview: Spread?

    func discardBack() {
        if let preview { dropQueued(preview) }
        preview?.ticket = nil
        preview?.cancelSubmission()
        preview = nil
        staged = nil
        stagedMarks.removeAll()
        // A live scroll can share unchanged tiles with the front until swap.
        let retained = Set((reusing?.layers ?? []).map(ObjectIdentifier.init))
        reusing = nil
        for layer in back where !retained.contains(ObjectIdentifier(layer)) { layer.host = nil }
        back.removeAll()
        if let backTicket { scheduler.release(backTicket) }
        backTicket = nil
    }

    private func stops(_ view: PDFView, _ document: PDFDocument) -> PDFPageStops {
        .init(pageCount: document.pageCount, spread: view.displayMode.readerShowsSpread, cover: view.displaysAsBook)
    }

    private func releaseIdleResources() {
        stopPreview()
        #if os(macOS)
        lastTurnStart = nil
        #endif
        turnClock?.cancel()
        turnDeadline = 0
        scrollPlan = nil
        scroll = .init()
        markCache.removeAll()
        predictedInk.removeAll()
        spare?.retire()
        spare = nil
    }

    private func open(_ document: PDFDocument, in view: PDFView) {
        session = scheduler.open(document, owner: owner, verified: managedDocument === document ? identity : nil)
        scheduler.trackViewport(owner, onPressure: { [weak self] in
            self?.releaseIdleResources()
        }) { [weak view] in
            guard let window = view?.window else { return 0 }
            #if os(macOS)
            guard window.isVisible, !window.isMiniaturized else { return 0 }
            #else
            guard !window.isHidden, window.windowScene?.activationState == .foregroundActive else { return 0 }
            #endif
            return window.isKeyWindow ? 2 : 1
        }
    }

    // Fit-width leaves replay the same PDF stream for every tile. Coarsen
    // the grid while keeping the initial padded strip close to its old extent.
    static func tileEdge(size: CGSize, viewport: CGSize) -> Int {
        #if os(macOS)
        if size.width <= viewport.width, size.width <= 2048, size.height <= 3072 {
            let rows = Int(ceil((viewport.height + 128) / 512))
            if rows == 3 { return 768 }
            if rows >= 4 {
                // A five-row strip can cover the entire leaf on a Retina
                // display. Otherwise keep its outer edge within two pixels.
                if rows == 5 && size.height > 2560 { return 854 }
                return 1024
            }
        }
        #endif
        return 512
    }

    private func plan(_ page: PDFPage, in view: PDFView, viewport: PDFPageTurnViewport?, live: Bool = false) -> [PDFRaster]? {
        guard enabled, let document = view.document, page.document === document, !document.isLocked, !document.isEncrypted,
              let url = document.documentURL, url.isFileURL, !view.bounds.isEmpty,
              let indices = stops(view, document).pages(containing: document.index(for: page)) else { return nil }
        #if os(macOS)
        guard let display = view.window?.backingScaleFactor else { return nil }
        #else
        guard view.window != nil else { return nil }
        let display = view.traitCollection.displayScale
        #endif
        if source !== document {
            reset()
            source = document
            open(document, in: view)
        }
        let scale = (live ? view.scaleFactor : viewport?.scale ?? view.scaleFactor) * display
        guard scale.isFinite, scale > 0 else { return nil }
        var pages: [PDFRaster] = []
        for index in indices {
            guard let item = document.page(at: index), item.pageRef?.pageNumber == index + 1 else { return nil }
            let box = item.bounds(for: view.displayBox)
            let rotated = !item.rotation.isMultiple(of: 180)
            guard box.minX.isFinite, box.minY.isFinite, box.width > 0, box.height > 0 else { return nil }
            let size = CGSize(width: ((rotated ? box.height : box.width) * scale).rounded(.toNearestOrEven),
                              height: ((rotated ? box.width : box.height) * scale).rounded(.toNearestOrEven))
            guard size.width >= 1, size.height >= 1, size.width < 1e7, size.height < 1e7 else { return nil }
            // At high zoom only retain the portion near the landing position.
            let width = min(size.width, ceil(view.bounds.width * display) + 8)
            let height = min(size.height, ceil(view.bounds.height * display) + 8)
            let x = (size.width - width) * CGFloat(viewport?.horizontalFraction ?? 0)
            let y = (size.height - height) * CGFloat(viewport?.verticalFraction ?? 0)
            var region = CGRect(x: x.rounded(), y: y.rounded(), width: width, height: height)
            guard region.minX.isFinite, region.minY.isFinite else { return nil }
            let tiled = size.width > width || size.height > height
            if live && tiled {
                guard let host = view.documentView else { return nil }
                let frame = host.convert(view.convert(box, from: item), from: view).standardized
                let overlap = host.convert(view.bounds, from: view).standardized.intersection(frame)
                guard !overlap.isEmpty else { continue }
                let top = overlap.minY - frame.minY
                region = CGRect(x: (overlap.minX - frame.minX) * size.width / frame.width,
                                y: top * size.height / frame.height,
                                width: overlap.width * size.width / frame.width,
                                height: overlap.height * size.height / frame.height)
            }
            guard region.width * region.height <= CGFloat(budget / 4) else { return nil }
            let edge = Self.tileEdge(size: size, viewport: CGSize(width: width, height: height))
            var pieces = tiled ? PDFRaster.tiles(size: size, visible: region, edge: edge) : [(region, region)]
            #if os(macOS)
            // Keep a small strip mounted beyond the clip. A cached tile alone
            // cannot hide PDFKit during the frame before the scroll callback.
            if tiled, !scheduler.constrained {
                let padded = PDFRaster.tiles(size: size, visible: region.insetBy(dx: -128, dy: -128), edge: edge)
                let bytes = padded.reduce(0) { $0 + PDFRaster.rowBytes($1.1.width) * Int($1.1.height) }
                if !padded.isEmpty, bytes <= budget / 4 { pieces = padded }
            }
            #endif
            guard !pieces.isEmpty else { return nil }
            for (core, sample) in pieces {
                pages.append(.init(session: session, index: index, box: view.displayBox.rawValue, bounds: box,
                                   rotation: item.rotation, size: size, region: core, sample: sample,
                                   tileSize: tiled ? edge : 0, bleed: tiled ? 2 : 0))
            }
        }
        guard !pages.isEmpty, pages.reduce(0, { $0 + $1.bytes }) <= budget else { return nil }
        return pages
    }

    private func acquire(_ pages: [PDFRaster], replacing: UUID? = nil, speculative: Bool = false, adjacent: Bool = false,
                         plans: [PDFRaster: MarkPlan]? = nil) -> UUID? {
        guard let source, let url = source.documentURL, let first = pages.first,
              let box = PDFDisplayBox(rawValue: first.box),
              let plans = plans ?? markPlans(pages, document: source) else { return nil }
        let included = plans.values.filter { plan in
            !speculative || plan.key.transient == nil || plan.annotations.allSatisfy {
                type(of: $0) == PDFAnnotation.self || Bundle(for: type(of: $0)) == Bundle(for: PDFAnnotation.self)
            }
        }
        var recordings: [PDFOverlayKey: Data] = [:]
        var remaining = min(2 * 1024 * 1024, budget - scheduler.used)
        // One recording per visible annotation set. The same immutable drawing commands apply
        // to each clipped tile of that page.
        var recorded: [[ObjectIdentifier]: Data] = [:]
        var attempted = Set<[ObjectIdentifier]>()
        for plan in included where scheduler.needsRecording(plan.key) {
            let index = plan.annotations.map(ObjectIdentifier.init)
            if let data = recorded[index] {
                recordings[plan.key] = data
            } else if remaining > 0, attempted.insert(index).inserted,
                      let data = scheduler.recordOverlay(maximum: min(512 * 1024, remaining), draw: {
                plan.recording(box: box, maximum: $0)
            }) {
                recordings[plan.key] = data
                recorded[index] = data
                remaining -= data.count
            }
        }
        // Do not speculate on unrecordable or custom appearances. They
        // still have a synchronous drawing path for a visible request.
        let marks = Set(included.compactMap { plan -> PDFOverlayKey? in
            if speculative && scheduler.needsRecording(plan.key) && recordings[plan.key] == nil { return nil }
            return plan.key
        })
        let id = scheduler.reserve(pages, url: url, owner: owner, marks: marks,
                                   speculative: speculative, adjacent: adjacent, replacing: replacing, recordings: recordings)
        if speculative, let id, marks.contains(where: { $0.transient != nil }) {
            predictedInk[id] = included.filter { $0.key.transient != nil && marks.contains($0.key) }
                .flatMap(\.annotations)
        }
        return id
    }

    // Bound input, never queue excess travel. Multiple events in one display
    // interval share the same allowance. A stalled UI gets no catch-up burst.
    struct ScrollLimiter {
        private var last: Double?
        private var credit = 0.0
        #if os(macOS)
        // Feed the native scroll view one delta. Correcting its bounds after
        // scrolling exposes the overshoot to PDFKit and its observers.
        mutating func limitedWheel(_ event: NSEvent, height: CGFloat, speed: Double) -> NSEvent? {
            guard event.hasPreciseScrollingDeltas, event.scrollingDeltaY != 0 else { return nil }
            let dy = event.scrollingDeltaY
            let allowed = travel(dy, height: height, speed: speed, at: event.timestamp)
            guard abs(allowed) < abs(dy), let copy = event.cgEvent?.copy() else { return nil }
            let points = allowed.rounded()
            let ratio = points / dy
            let lines = copy.getDoubleValueField(.scrollWheelEventFixedPtDeltaAxis1)
            copy.setDoubleValueField(.scrollWheelEventFixedPtDeltaAxis1, value: lines * ratio)
            copy.setIntegerValueField(.scrollWheelEventPointDeltaAxis1, value: Int64(points))
            return NSEvent(cgEvent: copy)
        }
        #endif

        private var previousTick: Double?
        private var ticks = 0
        private var misses = 0
        private var cadenceScale = 1.0

        // Only compare consecutive display-link ticks, never wheel event
        // intervals. Sparse input and lower refresh screens are not overload.
        mutating func frame(at target: Double, peak: Int) {
            defer { previousTick = target }
            guard let previousTick, let last, target - last < 0.1,
                  target > previousTick, target - previousTick < 0.1 else {
                ticks = 0
                misses = 0
                cadenceScale = 1
                return
            }
            let hz = min(120, max(1, peak))
            if (target - previousTick) * Double(hz) > 1.5 { misses += 1 }
            ticks += 1
            if ticks >= hz / 2 {
                if misses >= 2 { cadenceScale = max(0.5, cadenceScale * 0.8) }
                if misses == 0 { cadenceScale = min(1, cadenceScale + 0.05) }
                ticks = 0
                misses = 0
            }
        }

        mutating func travel(_ delta: CGFloat, height: CGFloat, speed: Double, at time: Double) -> CGFloat {
            guard height > 0, delta != 0 else { return delta }
            let dt = time - (last ?? time)
            let frame = 1.0 / 120
            credit = last == nil || dt < 0 || dt > 0.1 ? frame : min(2 * frame, credit + dt)
            last = time
            let rate = height * speed * cadenceScale
            guard rate > 0 else { return 0 }
            let amount = min(abs(delta), rate * credit)
            credit = max(0, credit - amount / rate)
            return delta < 0 ? -amount : amount
        }
    }

    struct ScrollForecast {
        // Probe upwards only after a cache hit at the current limit. A miss
        // backs off immediately, even when the last raster has yet to finish.
        private(set) var ceiling = 2.0
        mutating func entered(ready: Bool) {
            if !ready {
                ceiling = max(1, min(speed, ceiling) * 0.75)
            } else if speed >= ceiling * 0.9 {
                ceiling += 0.125
            }
        }

        func limit(rows: Double, spare: Int) -> Double {
            // One worker interval per row, plus two display ticks for mounting
            // and presentation. No free prediction slot doubles the reserve.
            let frames = ceil(tail * 120) + 2
            let capacity = rows * 120 / frames
            return min(ceiling, capacity * (spare > 0 ? 1 : 0.5))
        }

        private var last: (position: Double, time: Double)?
        private var costs: [Double] = []
        private var tail = 0.15
        func moving(at time: Double) -> Bool {
            speed > 0 && time - (last?.time ?? 0) < 0.25
        }
        private(set) var speed = 0.0
        private(set) var forward = true
        var depth: Int {
            guard speed > 0 else { return 0 }
            // Keep one row ready while the next is rasterizing.
            let lead = speed * (tail + 0.04)
            return max(speed >= 4 ? 2 : 1, 1 + Int(min(2, lead)))
        }

        mutating func record(_ seconds: Double) {
            guard seconds.isFinite, seconds > 0 else { return }
            costs = Array((costs + [seconds]).suffix(24))
            tail = costs.sorted()[Int(ceil(Double(costs.count) * 0.95)) - 1]
        }

        mutating func sample(position: Double, time: Double) {
            guard position.isFinite, time.isFinite else { self = .init(); return }
            guard let prior = last else { last = (position, time); return }
            let delta = position - prior.position
            let dt = time - prior.time
            if abs(delta) < 0.0005 {
                if dt > 0.25 { speed = 0 }
                return
            }
            last = (position, time)
            guard dt > 0, dt < 0.25, abs(delta) < 1 else { speed = 0; return }
            let next = delta > 0
            let rate = abs(delta) / max(dt, 1.0 / 240)
            speed = speed == 0 || forward != next ? rate : speed * 0.75 + rate * 0.25
            forward = next
        }
    }

    private struct ScrollPlan: Equatable {
        let edge: Int
        let forward: Bool
        let depth: Int
        let preview: Bool
    }
    private var scroll = ScrollForecast()
    private var fastScroll = false
    private var refinement: Task<Void, Never>?
    private var refineAfter = ContinuousClock.now

    private func stopPreview() {
        fastScroll = false
        refinement?.cancel()
        refinement = nil
    }

    #if os(macOS)
    // A single wakeup follows the last movement, including when PDFKit
    // sends no final bounds notification at the end of momentum.
    private func updatePreview(in view: PDFView) {
        guard scroll.speed >= (fastScroll ? 1.25 : 1.75) else {
            if fastScroll { stopPreview() }
            return
        }
        fastScroll = true
        refineAfter = .now + .milliseconds(90)
        guard refinement == nil else { return }
        refinement = Task { @MainActor [weak self, weak view] in
            while let end = self?.refineAfter, end > .now {
                do { try await Task.sleep(until: end, clock: .continuous) } catch { return }
            }
            guard !Task.isCancelled, let self else { return }
            self.refinement = nil
            guard let view, view.window != nil, view.document === self.source,
                  let page = view.currentPage, !self.defersPosition else { self.fastScroll = false; return }
            self.cancelPrefetch()
            self.refreshVisible(page, in: view)
            self.prefetch(around: page, in: view, viewport: nil)
        }
    }
    #endif

    // Reduce both axes together, keeping paper and ink on the same grid.
    // Never downgrade a resident spread or replace the zoom tile pipeline.
    private func scrollKeys(_ keys: [PDFRaster]) -> [PDFRaster] {
        guard fastScroll, keys.allSatisfy({ $0.tileSize == 0 }), !scheduler.contains(keys) else { return keys }
        return keys.map { key in
            let size = CGSize(width: ceil(key.size.width / 2), height: ceil(key.size.height / 2))
            let rect = CGRect(origin: .zero, size: size)
            return PDFRaster(session: key.session, index: key.index, box: key.box,
                                   bounds: key.bounds, rotation: key.rotation, size: size,
                                   region: rect, sample: rect, tileSize: 0, bleed: 0)
        }
    }
    private var rowHeight = 1.0
    private var rowBytes = 0
    var scrollSpeedLimit: Double {
        let slots = rowBytes > 0 ? budget / rowBytes : 0
        let spare = scheduler.constrained ? 0 : slots - visible.count
        return scroll.limit(rows: rowHeight, spare: spare)
    }
    private var scrollPlan: ScrollPlan?
    private var scrollScale: CGFloat = 0
    private var scrollSize = CGSize.zero
    private var scrollLayout: PDFPageStops?
    #if PDF_DIRECT_TEST
    private(set) var predictedRows = 0
    private(set) var readyRows = 0
    private(set) var maximumDepth = 0
    private(set) var previewSpreads = 0

    func fullResolutionVisible(in view: PDFView) -> Bool {
        guard !fastScroll, !visible.isEmpty else { return false }
        return visible.values.allSatisfy { spread in
            guard !spread.submitting, spread.canvas?.presented == true,
                  let keys = spread.displayed, let first = keys.first,
                  let page = view.document?.page(at: first.index) else { return false }
            return keys == plan(page, in: view, viewport: nil, live: true)
        }
    }

    func resetScrollMeasurements() {
        predictedRows = 0
        readyRows = 0
        maximumDepth = 0
        previewSpreads = 0
    }
    #endif

    private func sampleScroll(_ view: PDFView, layout: PDFPageStops) {
        guard view.displayMode.readerIsContinuous, view.displayDirection == .vertical,
              !scheduler.constrained, let host = view.documentView else {
            if scrollPlan != nil { cancelPrefetch() }
            scroll = .init()
            return
        }
        let rect = host.convert(view.bounds, from: view).standardized
        guard rect.height > 0 else { return }
        if scrollScale != view.scaleFactor || scrollSize != view.bounds.size ||
            scrollLayout?.spread != layout.spread || scrollLayout?.cover != layout.cover ||
            scrollLayout?.pageCount != layout.pageCount {
            if scrollPlan != nil { cancelPrefetch() }
            scroll = .init()
            scrollScale = view.scaleFactor
            scrollSize = view.bounds.size
            scrollLayout = layout
        }
        #if os(macOS)
        let position = (host.isFlipped ? rect.midY : -rect.midY) / rect.height
        #else
        let position = rect.midY / rect.height
        #endif
        scroll.sample(position: position, time: CACurrentMediaTime())
        #if os(macOS)
        updatePreview(in: view)
        #endif
    }

    // Give visible requests priority over the next predicted row.
    private func predictScroll(_ view: PDFView, document: PDFDocument, layout: PDFPageStops,
                               rows: [Int: PDFPage]) {
        guard scroll.depth > 0, let edge = scroll.forward ? rows.keys.max() : rows.keys.min() else {
            if scrollPlan != nil { cancelPrefetch() }
            return
        }
        let request = ScrollPlan(edge: edge, forward: scroll.forward, depth: scroll.depth, preview: fastScroll)
        guard request != scrollPlan, let page = rows[edge],
              let current = plan(page, in: view, viewport: nil),
              current.allSatisfy({ $0.tileSize == 0 }) else { return }
        let height = view.convert(page.bounds(for: view.displayBox), from: page).standardized.height
        rowHeight = height > 0 ? min(1, height / view.bounds.height) : 1
        if rowBytes == 0 { rowBytes = current.reduce(0) { $0 + $1.bytes } }
        scrollPlan = request
        var plans = [scrollKeys(current)]
        var cursor = edge
        for _ in 0..<request.depth {
            guard let next = layout.nextPage(from: cursor, forward: request.forward),
                  let item = document.page(at: next), !requiresInteraction(item, in: view),
                  let keys = plan(item, in: view, viewport: nil),
                  keys.allSatisfy({ $0.tileSize == 0 }) else { break }
            plans.append(scrollKeys(keys))
            cursor = next
        }
        let scrollNeighbor = plans.dropFirst().first?.first?.index
        #if PDF_DIRECT_TEST
        maximumDepth = max(maximumDepth, request.depth)
        #endif
        predict(plans, next: scrollNeighbor, document: document, scrolling: true)
    }

    static func predictionDepth(intervals: [Double], durations: [Double]) -> Int {
        #if os(macOS)
        let intervals = intervals.suffix(5)
        guard intervals.count >= 2 else { return 1 }
        #else
        guard intervals.count >= 3 else { return 1 }
        #endif
        let cadence = max(0.001, intervals.sorted()[intervals.count / 2])
        let minimum = cadence < 0.25 ? 2 : 1
        guard durations.count >= 5 else { return minimum }
        let tail = durations.sorted()[Int(ceil(Double(durations.count) * 0.95)) - 1]
        return max(minimum, Int(min(3, ceil(tail / cadence))))
    }

    func prefetch(around page: PDFPage, in view: PDFView, viewport: PDFPageTurnViewport?) {
        // A PDFViewPageChanged notification can trail the leading edge.
        if scrollPlan != nil, scroll.moving(at: CACurrentMediaTime()), view.displayMode.readerIsContinuous,
           view.scaleFactor == scrollScale, view.document === source { return }
        scrollPlan = nil
        guard !requiresInteraction(page, in: view), enabled, !scheduler.constrained, requestedPage == nil, let document = view.document, page.document === document,
              let current = plan(page, in: view, viewport: viewport) else { return }
        let stops = stops(view, document)
        let index = document.index(for: page)
        if let previous = lastIndex, previous != index {
            let direction = index > previous
            let adjacent = stops.nextPage(from: previous, forward: direction) == index
            #if os(macOS)
            // Adjacent reversals still describe the same reading cadence.
            let restart = !adjacent
            #else
            let restart = direction != forward || !adjacent
            #endif
            if restart {
                intervals.removeAll()
                durations.removeAll()
            } else if let lastTurn {
                intervals = Array((intervals + [CACurrentMediaTime() - lastTurn]).suffix(32))
            }
            forward = direction
        }
        if index != lastIndex { lastTurn = CACurrentMediaTime() }
        lastIndex = index
        // A miss measures only the remaining wait after prediction. During a
        // fast run, queue one additional spread before a slow pair stalls it.
        let depth = Self.predictionDepth(intervals: intervals, durations: durations)
        var plans = [current]
        let next = stops.nextPage(from: index, forward: forward)
        var reserve: [PDFRaster] = []
        for direction in [forward, !forward] {
            var cursor = index
            // At either end use the otherwise idle forward slot for
            // a second spread in the only possible reading direction.
            let count = direction == forward ? depth : (next == nil ? 2 : 1)
            for _ in 0..<count {
                guard let target = stops.nextPage(from: cursor, forward: direction),
                      let item = document.page(at: target),
                      let keys = plan(item, in: view, viewport: viewport) else { break }
                plans.append(keys)
                cursor = target
            }
            #if os(macOS)
            // Keep the second trailing spread only if already complete. It
            // owns no ticket or pins and remains evictable under pressure.
            if direction != forward, count == 1, cursor != index,
               let target = stops.nextPage(from: cursor, forward: direction),
               let item = document.page(at: target),
               let keys = plan(item, in: view, viewport: viewport), scheduler.contains(keys) {
                reserve = keys
            }
            #endif
        }
        predict(plans, next: next, document: document, scrolling: false, reserve: reserve)
    }

    private func predict(_ plans: [[PDFRaster]], next: Int?, document: PDFDocument, scrolling: Bool, reserve: [PDFRaster] = []) {
        for (keys, id) in speculative where keys == plans.first || !plans.contains(keys) || !scheduler.isActive(id) {
            scheduler.release(id)
            predictedInk[id] = nil
            speculative[keys] = nil
        }
        scheduler.retain(Set(plans.joined()).union(reserve), session: session, owner: owner)
        for keys in plans.dropFirst() where speculative[keys] == nil {
            guard let ink = markPlans(keys, document: document),
                  !scheduler.contains(keys) || ink.values.contains(where: { $0.key.transient != nil || !scheduler.hasOverlay($0.key) }) else { continue }
            let adjacent = next.map { index in keys.contains { $0.index == index } } ?? false
            speculative[keys] = acquire(keys, speculative: true, adjacent: adjacent, plans: ink)
            if scrolling, let id = speculative[keys] {
                let start = CACurrentMediaTime()
                scheduler.whenReady(id) { [weak self] ready in
                    guard ready, let self, self.speculative[keys] == id else { return }
                    self.scroll.record(CACurrentMediaTime() - start)
                }
            }
            if adjacent && speculative[keys] == nil, let pendingPresentation {
                retryPrediction = pendingPresentation
            }
        }
    }

    // Only a required native owner can bypass the Metal path.
    private func requiresInteraction(_ page: PDFPage, in view: PDFView) -> Bool {
        // Protected and in-memory documents cannot be reopened by an independent
        // file worker. Keep their original owner, as with editing and selection.
        guard enabled, view.currentSelection == nil, let document = view.document,
              !document.isEncrypted, document.documentURL?.isFileURL == true else { return true }
        guard let group = stops(view, document).pages(containing: document.index(for: page)) else { return false }
        return group.contains { index in
            document.page(at: index)?.annotations.contains { $0.shouldDisplay && $0.type == "Widget" } == true
        }
    }

    private func visibleGroup(_ page: PDFPage, in view: PDFView) -> Bool {
        guard let document = view.document, page.document === document,
              let indices = stops(view, document).pages(containing: document.index(for: page)) else { return false }
        let reader = view as? PDFViewportRestoring
        let viewport = reader?.readingViewport ?? view.bounds
        let visible = view.visiblePages
        var extent = CGRect.null
        var count = 0
        for index in indices {
            guard let item = document.page(at: index) else { return false }
            let rect = view.convert(item.bounds(for: view.displayBox), from: item).standardized
            guard !rect.isEmpty, !rect.isInfinite else { return false }
            extent = extent.union(rect)
            if visible.contains(where: { $0 === item }), !rect.intersection(viewport).isEmpty {
                count += 1
            }
        }
        return Self.acceptsSpread(visible: count, total: indices.count, mode: reader?.fitMode,
                                  extent: extent.size, viewport: viewport.size)
    }

    // Fit-page promises both leaves. At manual zoom the visible fragment can
    // legitimately belong to just one leaf, including a mixed-height spread.
    static func acceptsSpread(visible: Int, total: Int, mode: PDFFitMode?,
                              extent: CGSize, viewport: CGSize) -> Bool {
        guard visible > 0, visible <= total else { return false }
        let fits = extent.width <= viewport.width + 0.5 && extent.height <= viewport.height + 0.5
        return visible == total || (mode != .page && !fits)
    }

    private func nativeLanding(_ page: PDFPage, in view: PDFView, finished: @escaping @MainActor @Sendable (Bool) -> Void) {
        let token = generation
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        CATransaction.setCompletionBlock { [weak self, weak view, weak page] in
            Task { @MainActor in
                guard let self, token == self.generation, let view, let page,
                      view.window != nil, let document = view.document, !document.isLocked,
                      page.document === document, view.documentView != nil
                else { finished(false); return }
                finished(self.visibleGroup(page, in: view))
            }
        }
        #if os(macOS)
        view.layoutSubtreeIfNeeded()
        #else
        view.layoutIfNeeded()
        #endif
        CATransaction.commit()
    }

    private func routeInteraction(_ page: PDFPage, in view: PDFView, request: UInt64,
                                  rollback: (() -> Void)? = nil, commit: () -> Void) {
        guard view.window != nil, let document = view.document, !document.isLocked, page.document === document else {
            metrics.finish(request, .failed)
            reject(primary, in: view, navigation: true)
            return
        }
        let prior = view.currentPage
        let restore = rollback ?? (view as? PDFViewportRestoring)?.capturePageTurnOrigin() ?? { [weak view] in
            if let prior { view?.go(to: prior) }
        }
        nativeRequest = request
        cancelPrefetch()
        discardBack()
        if recovery == nil, primary.ticket != nil {
            primary.cancelSubmission()
            recoveryView = view
            recovery = (primary, restore)
            primary.layers.forEach { $0.host = nil }
            primary = Spread()
        }
        for spread in visible.values where spread !== recovery?.spread { retire(spread) }
        visible.removeAll()
        // ReaderPDFView clears prior jump state inside commit. Its nested
        // cancelRequest must not cancel the very landing we are publishing.
        committing = true
        commit()
        committing = false
        guard nativeRequest == request else { return }
        nativeLanding(page, in: view) { [weak self, weak view] valid in
            guard let self, self.nativeRequest == request else { return }
            self.nativeRequest = nil
            self.metrics.finish(request, valid ? .native : .failed)
            if valid {
                self.discardRecovery()
                NotificationCenter.default.post(name: Self.didTakeOver, object: view)
            } else {
                if self.recovery != nil { self.reject(self.primary, in: view, navigation: true) }
                else if view?.document === document, !document.isLocked { restore() }
            }
        }
    }

    func request(_ page: PDFPage, in view: PDFView, viewport: PDFPageTurnViewport?, commit: @escaping () -> Void) {
        stopPreview()
        scroll = .init()
        scrollPlan = nil
        // A second turn may arrive before the first CA completion. Carry the
        // last confirmed front across that cancellation, never the candidate.
        let previous = recovery
        recovery = nil
        let superseded = waiting
        waiting = nil
        cancelRequest()
        recovery = previous
        defer { if let superseded { scheduler.release(superseded) } }
        let trace = OSSignpostID(log: readerPDFRenderLog)
        os_signpost(.begin, log: readerPDFRenderLog, name: "PageRequest", signpostID: trace)
        let start = CACurrentMediaTime()
        let pages = plan(page, in: view, viewport: viewport)
        let plans = pages.flatMap { keys in source.flatMap { markPlans(keys, document: $0) } }
        let mandatory = requiresInteraction(page, in: view)
        let hit = pages.map(scheduler.contains) == true && plans?.values.allSatisfy { scheduler.hasOverlay($0.key) } == true
        let request = metrics.begin(mandatory: mandatory, ready: hit)
        if mandatory {
            routeInteraction(page, in: view, request: request, commit: commit)
            os_signpost(.end, log: readerPDFRenderLog, name: "PageRequest", signpostID: trace, "interaction")
            return
        }
        guard let pages, let plans, let id = acquire(pages, replacing: superseded, plans: plans) else {
            metrics.finish(request, .failed)
            if recovery != nil { reject(primary, in: view, navigation: true) }
            os_signpost(.end, log: readerPDFRenderLog, name: "PageRequest", signpostID: trace, "denied")
            return
        }
        let current = generation
        waiting = id
        requestedPage = page
        // Keep the next prediction alive while its predecessor is promoted.
        if let lastIndex, let document = view.document,
           speculative[pages] != nil ||
           stops(view, document).nextPage(from: lastIndex, forward: forward) == document.index(for: page) {
            if let promoted = speculative.removeValue(forKey: pages) {
                scheduler.release(promoted)
                predictedInk[promoted] = nil
            }
        } else {
            cancelPrefetch()
        }
        scheduler.whenReady(id) { [weak self, weak view] ready in
            guard let self, self.generation == current, self.waiting == id else {
                os_signpost(.end, log: readerPDFRenderLog, name: "PageRequest", signpostID: trace, "superseded")
                return
            }
            defer {
                os_signpost(.end, log: readerPDFRenderLog, name: "PageRequest", signpostID: trace,
                            "resident=%d ready=%d buffered=%d", hit ? 1 : 0, ready ? 1 : 0, self.primary.displayed == pages ? 1 : 0)
            }
            self.waiting = nil
            self.requestedPage = nil
            defer { self.scheduler.release(id) }
            guard let view, view.document === page.document, view.window != nil else {
                self.discardRecovery()
                self.metrics.finish(request, .cancelled)
                return
            }
            if ready && !hit {
                self.durations = Array((self.durations + [CACurrentMediaTime() - start]).suffix(32))
            }
            guard ready else {
                self.metrics.finish(request, .failed)
                if self.recovery != nil { self.reject(self.primary, in: view, navigation: true) }
                return
            }
            let origin = view.currentPage
            self.restoreOrigin = (view as? PDFViewportRestoring)?.capturePageTurnOrigin() ?? { [weak view] in
                if let origin { view?.go(to: origin) }
            }
            self.committing = true
            #if os(macOS)
            self.trackTurn(in: view)
            #endif
            commit()
            #if os(iOS)
            if self.pendingPresentation != nil { self.trackTurn(in: view) }
            #endif
            self.committing = false
            let rollback = self.restoreOrigin
            self.restoreOrigin = nil
            if self.metrics.current == request, self.pendingPresentation == nil, self.waiting == nil {
                if self.requiresInteraction(page, in: view) {
                    self.routeInteraction(page, in: view, request: request, rollback: rollback) {}
                } else {
                    self.metrics.finish(request, .failed)
                    if self.recovery != nil { self.reject(self.primary, in: view, navigation: true) }
                    else { rollback?() }
                }
            }
        }
    }

    // Keep a single display link across a burst. For isolated turns it
    // ends with the drawable. Repeated input can bridge one more observed
    // interval plus jitter, never more than 1.25 seconds.
    private var turnClock: Task<Void, Never>?
    private var turnDeadline: CFTimeInterval = 0
    #if os(macOS)
    private var lastTurnStart: CFTimeInterval?
    #endif

    private func trackTurn(in view: PDFView) {
        let now = CACurrentMediaTime()
        turnDeadline = now
        #if os(macOS)
        // lastTurn is updated after presentation. Measuring from it shortens
        // the next refresh window by the previous drawable's display latency.
        let lastTurn = lastTurnStart
        lastTurnStart = now
        #endif
        if let lastTurn, now - lastTurn < 1.2, !ProcessInfo.processInfo.isLowPowerModeEnabled {
            turnDeadline += min(1.25, (now - lastTurn) * 1.2)
        }
        guard turnClock == nil, let window = view.window, !scheduler.constrained else { return }
        turnClock = Task { @MainActor [weak self, weak view, weak window] in
            defer { self?.turnClock = nil }
            guard let window, !Task.isCancelled else { return }
            let clock = PDFDisplayClock()
            await clock.run(in: window, interactive: true) { tick in
                guard let self, !clock.stalled, view?.window === window, !self.scheduler.constrained else { return false }
                return self.pendingPresentation != nil || (tick < self.turnDeadline && self.primary.canvas?.presented == true)
            }
        }
    }

    @discardableResult
    func prepare(_ page: PDFPage, in view: PDFView, viewport: PDFPageTurnViewport?) async -> PDFPreparation {
        guard let document = view.document, page.document === document, view.window != nil,
              !document.isLocked, !Task.isCancelled else { return .failed }
        releasePrepared()
        if requiresInteraction(page, in: view) { return .native }
        guard let pages = plan(page, in: view, viewport: viewport),
              let plans = markPlans(pages, document: document),
              let id = acquire(pages, plans: plans) else { return .failed }
        let token = generation
        let scheduler = scheduler
        defer { if prepared != id { scheduler.release(id) } }
        let ready: Bool = await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                scheduler.whenReady(id) { continuation.resume(returning: $0) }
            }
        } onCancel: {
            Task { @MainActor in scheduler.release(id) }
        }
        guard !Task.isCancelled, token == generation, !document.isLocked, view.document === document,
              view.window != nil else { return .failed }
        guard ready else { return .failed }
        if plans.values.contains(where: { $0.key.transient != nil }) {
            releasePrepared()
            prepared = id
        }
        return .ready
    }

    func presentOpening(_ page: PDFPage, in view: PDFView, viewport: PDFPageTurnViewport?) async -> Bool {
        let result = await prepare(page, in: view, viewport: viewport)
        guard !Task.isCancelled, result != .failed else { return false }
        let token = generation
        if result == .ready {
            let staged: PDFPreparation = await withCheckedContinuation { continuation in
                present(page, in: view, viewport: viewport) { continuation.resume(returning: $0) }
            }
            guard !Task.isCancelled, generation == token else { return false }
            return staged == .ready
        }

        // The CA callback runs in another task. Only the original caller can
        // check its cancellation before retiring the previous front.
        discardBack()
        let valid: Bool = await withCheckedContinuation { continuation in
            nativeLanding(page, in: view) { continuation.resume(returning: $0) }
        }
        guard valid, !Task.isCancelled, token == generation, view.window != nil,
              view.document?.isLocked == false, visibleGroup(page, in: view) else { return false }
        suspend()
        return true
    }

    @discardableResult func stage(_ page: PDFPage, in view: PDFView, viewport: PDFPageTurnViewport?) -> Bool {
        guard !requiresInteraction(page, in: view), let pages = plan(page, in: view, viewport: viewport) else { releasePrepared(); discardBack(); return false }
        stage(pages, in: view)
        return backTicket != nil && staged == pages
    }

    // An interactive turn exposes the destination before the normal page
    // commit. Submit its drawable now and transfer it with the staging ticket.
    func stageDrag(_ page: PDFPage, in view: PDFView, viewport: PDFPageTurnViewport?) async -> Bool {
        guard stage(page, in: view, viewport: viewport), let ticket = backTicket else { return false }
        let target = Spread()
        target.layers = back
        target.ticket = ticket
        target.displayed = staged
        target.marks = stagedMarks
        preview = target
        await publishMetal(target, in: view)
        guard preview === target else { target.cancelSubmission(); return false }
        guard !Task.isCancelled, ticket == backTicket, target.pending?.presented == true else {
            discardBack()
            return false
        }
        return true
    }

    private static func overlayFrame(_ rect: CGRect, core: CGRect, size: CGSize) -> CGRect {
        CGRect(x: (rect.minX - core.minX) * size.width / core.width,
               y: (rect.minY - core.minY) * size.height / core.height,
               width: rect.width * size.width / core.width, height: rect.height * size.height / core.height)
    }

    private func position(_ layer: Tile, spec: PDFRaster, in view: PDFView) -> Bool {
        guard let item = view.document?.page(at: spec.index), let host = view.documentView,
              item.rotation == spec.rotation, view.displayBox.rawValue == spec.box,
              item.bounds(for: view.displayBox) == spec.bounds else { return false }
        var frame = host.convert(view.convert(spec.bounds, from: item), from: view).standardized
        guard !frame.isEmpty, !frame.isInfinite else { return false }
        #if os(macOS)
        // Round the whole sheet once. Rounding each tile independently can
        // duplicate a text edge at a seam. Leave scaled previews proportional.
        let pixels = host.convertToBacking(frame)
        let nativeSize = abs(pixels.width - spec.size.width) <= 1 && abs(pixels.height - spec.size.height) <= 1
        if nativeSize {
            // Snap scroll motion once in document coordinates. Rounding the
            // two absolute origins independently makes unequal sheets move
            // a pixel relative to each other as the scroll fraction changes.
            let anchor = host.convertToBacking(CGPoint.zero)
            let x = anchor.x.rounded() + (pixels.minX - anchor.x).rounded()
            let y = anchor.y.rounded() + (pixels.minY - anchor.y).rounded()
            frame = host.convertFromBacking(CGRect(origin: CGPoint(x: x, y: y), size: spec.size))
        }
        #endif
        let core = spec.region
        let sx = frame.width / spec.size.width
        let sy = frame.height / spec.size.height
        let left = frame.minX + core.minX * sx
        let top = frame.minY + core.minY * sy
        let prior = CGRect(origin: .zero, size: layer.frame.size)
        layer.frame = CGRect(x: left, y: top, width: frame.minX + core.maxX * sx - left,
                             height: frame.minY + core.maxY * sy - top)
        if let ink = layer.ink, !prior.isEmpty, prior.size != layer.frame.size {
            ink.frame = Self.overlayFrame(ink.frame, core: prior, size: layer.frame.size)
        }
        return true
    }

    private func align(_ layers: [Tile], pages: [PDFRaster], in view: PDFView) -> Bool {
        guard pages.count == layers.count else { return false }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        for (layer, spec) in zip(layers, pages) {
            guard layer.host != nil, position(layer, spec: spec, in: view) else { return false }
        }
        return true
    }

    func scaleChanged(in view: PDFView) {
        cancelRequest()
        cancelPrefetch()
        discardBack()
        scheduler.retain([], session: session, owner: owner)
        for spread in visible.values {
            spread.cancelSubmission()
            if let pages = spread.displayed, align(spread.layers, pages: pages, in: view) {
                spread.canvas?.resize(to: spread.layers.reduce(CGRect.null) { $0.union($1.frame) })
            } else { retire(spread) }
        }
    }

    /// PDFKit owns mutable annotation objects. Capture only value fields on the
    /// main actor. Custom drawing and embedded appearances get one-use leases.
    // CGDataConsumer may append a large stream in a single call. Discard
    // overflow without returning a partial PDF or growing the scratch lease.
    private final class RecordingSink {
        var data = Data()
        let maximum: Int
        var overflow = false
        init(_ maximum: Int) { self.maximum = maximum }
    }

    private struct MarkPlan {
        let key: PDFOverlayKey
        let annotations: [PDFAnnotation]

        private static func points(_ annotation: PDFAnnotation) -> [CGPoint] {
            (annotation.quadrilateralPoints ?? []).map { value in
                #if os(macOS)
                value.pointValue
                #else
                value.cgPointValue
                #endif
            }
        }

        // Freeze path elements rather than retaining mutable PDFKit paths.
        // Keep subpath boundaries, control points and close commands.
        private static func elements(_ path: CGPath, previous: [Double]?) -> [Double] {
            // PDFKit paths may mutate in place. Compare coordinates directly
            // and only copy the matching prefix on the first difference.
            var result: [Double] = []
            var matched = 0
            func append(_ value: CGFloat) {
                if result.isEmpty, let previous, matched < previous.count {
                    if previous[matched] == value { matched += 1; return }
                }
                if result.isEmpty, matched > 0, let previous {
                    result = Array(previous.prefix(matched))
                }
                result.append(value)
            }
            path.applyWithBlock { pointer in
                let element = pointer.pointee
                append(CGFloat(element.type.rawValue))
                let count: Int
                switch element.type {
                case .moveToPoint, .addLineToPoint: count = 1
                case .addQuadCurveToPoint: count = 2
                case .addCurveToPoint: count = 3
                case .closeSubpath: count = 0
                @unknown default: count = 0
                }
                for i in 0..<count {
                    append(element.points[i].x)
                    append(element.points[i].y)
                }
            }
            if result.isEmpty, let previous {
                return matched == previous.count ? previous : Array(previous.prefix(matched))
            }
            return result
        }

        private static let sRGB = CGColorSpace(name: CGColorSpace.sRGB)!

        static func appearance(_ item: PDFAnnotation, kind: String?, priorPaths: [[Double]]) -> PDFOverlayKey.Appearance {
            let border = item.border
            let text = kind == "FreeText" || kind == "Text" || type(of: item) != PDFAnnotation.self
            let font = text ? item.font : nil
            let color = item.color.cgColor
            let stream = item.hasAppearanceStream
            let markup = ["Highlight", "Underline", "StrikeOut", "Squiggly"].contains(kind ?? "")
            let simple = markup && type(of: item) == PDFAnnotation.self && !stream
            let rgb = simple ? color.converted(to: sRGB,
                                              intent: .defaultIntent, options: nil)?.components : nil
            let stroke = border.map {
                PDFOverlayKey.Stroke(style: $0.style.rawValue,
                                     dash: ($0.dashPattern as? [NSNumber] ?? []).map(\.doubleValue))
            }
            let line = kind == "Line" ? PDFOverlayKey.Line(
                start: tilePoint(item.startPoint), end: tilePoint(item.endPoint),
                startStyle: item.startLineStyle.rawValue, endStyle: item.endLineStyle.rawValue) : nil
            let paths: [[Double]] = kind == "Ink" ? (item.paths ?? []).enumerated().map { index, path in
                elements(path.cgPath, previous: index < priorPaths.count ? priorPaths[index] : nil)
            } : []
            func components(_ values: [CGFloat]?) -> [Double] { (values ?? []).map { Double($0) } }
            return .init(identity: ObjectIdentifier(item), kind: kind, modified: item.modificationDate,
                         bounds: tileBox(item.bounds), contents: item.contents, color: components(rgb ?? color.components),
                         fill: components(item.interiorColor?.cgColor.components), lineWidth: Double(border?.lineWidth ?? 0),
                         stroke: stroke, line: line, paths: paths, font: font?.fontName, fontSize: Double(font?.pointSize ?? 0),
                         alignment: kind == "FreeText" ? item.alignment.rawValue : nil,
                         icon: kind == "Text" ? item.iconType.rawValue : nil,
                         ink: text ? components(item.fontColor?.cgColor.components) : [],
                         points: markup || text ? points(item).map(tilePoint) : [], stream: stream, simple: rgb != nil)
        }

        struct Snapshot: Equatable {
            let appearance: PDFOverlayKey.Appearance
            let stable: PDFOverlayKey.Mark?
            let bounded: Bool

            init(_ annotation: PDFAnnotation, _ value: PDFOverlayKey.Appearance) {
                appearance = value
                let kind = value.kind ?? ""
                let standard = Bundle(for: type(of: annotation)) == Bundle(for: PDFAnnotation.self)
                bounded = standard && (value.stream || ["Highlight", "Underline", "StrikeOut", "Squiggly", "Text", "Popup"].contains(kind))
                stable = value.simple ? .init(type: kind, bounds: value.bounds, points: value.points,
                                             color: value.color, width: value.lineWidth, stroke: value.stroke) : nil
            }

            func extent(in spec: PDFRaster) -> CGRect {
                // Preserve the whole sample for custom, rotated or offset
                // appearances whose drawing bounds cannot be inferred safely.
                let bounds = platformBox(appearance.bounds)
                guard bounded, spec.rotation == 0, spec.bounds.origin == .zero,
                      !bounds.isEmpty, !bounds.isInfinite else { return .infinite }
                let sx = spec.size.width / spec.bounds.width
                let sy = spec.size.height / spec.bounds.height
                let pixels = CGRect(x: bounds.minX * sx, y: spec.size.height - bounds.maxY * sy,
                                    width: bounds.width * sx, height: bounds.height * sy)
                let pad = max(4, stable != nil ? pixels.height : 8 * sy, appearance.lineWidth * max(sx, sy))
                return pixels.insetBy(dx: -pad, dy: -pad).integral
            }
        }

        final class Page {
            // Charge value storage and variable payloads once per index, not
            // every time an unchanged page is validated. PDFKit owns the objects.
            lazy var estimatedBytes: Int = {
                var bytes = signatures.count * MemoryLayout<Snapshot>.stride
                bytes += rasters.count * MemoryLayout<PDFRaster>.stride
                for snapshot in signatures {
                    let value = snapshot.appearance
                    bytes += (value.contents?.utf8.count ?? 0) + (value.font?.utf8.count ?? 0)
                    bytes += value.points.count * MemoryLayout<CGPoint>.stride
                    bytes += (value.color.count + value.ink.count + value.fill.count) * MemoryLayout<CGFloat>.stride
                    bytes += (value.stroke?.dash.count ?? 0) * MemoryLayout<Double>.stride
                    for path in value.paths { bytes += MemoryLayout<[CGFloat]>.stride + path.count * MemoryLayout<CGFloat>.stride }
                }
                for plan in plans.values {
                    bytes += MemoryLayout<MarkPlan>.stride + MemoryLayout<PDFRaster>.stride
                    bytes += plan.annotations.count * MemoryLayout<PDFAnnotation>.stride
                    bytes += plan.key.marks.count * MemoryLayout<PDFOverlayKey.Mark>.stride
                    bytes += (plan.key.transient?.count ?? 0) * MemoryLayout<PDFOverlayKey.Appearance>.stride
                }
                return bytes
            }()

            let rasters: [PDFRaster]
            let signatures: [Snapshot]
            let plans: [PDFRaster: MarkPlan]

            init(_ rasters: [PDFRaster], annotations: [PDFAnnotation], signatures: [Snapshot],
                 previous: Page?, owner: UUID) {
                self.rasters = rasters
                self.signatures = signatures
                // Invert the page into tile buckets in paint order. Include
                // sampling bleed on both sides of an edge.
                var buckets: [PDFRaster: [Int]] = [:]
                var crops: [PDFRaster: CGRect] = [:]
                let first = rasters[0]
                // Entries outside the changed range keep their relative paint order.
                // Dirty both old and new bounds, including removals and moves.
                var result: [PDFRaster: MarkPlan] = [:]
                var dirty = rasters
                if let previous {
                    let old = previous.signatures
                    let prefix = zip(old, signatures).prefix { $0 == $1 }.count
                    let suffix = zip(old.dropFirst(prefix).reversed(), signatures.dropFirst(prefix).reversed())
                        .prefix { $0 == $1 }.count
                    let changes = old.dropFirst(prefix).dropLast(suffix) + signatures.dropFirst(prefix).dropLast(suffix)
                    let extents = changes.map { $0.extent(in: first) }
                    let mounted = Set(previous.rasters)
                    dirty = rasters.filter { tile in
                        if !mounted.contains(tile) || extents.contains(where: { $0.intersects(tile.sample) }) { return true }
                        result[tile] = previous.plans[tile]
                        return false
                    }
                }
                if dirty.isEmpty { plans = result; return }
                for (index, entry) in signatures.enumerated() {
                    let extent = entry.extent(in: first)
                    for tile in dirty where extent.intersects(tile.sample) {
                        let clip = extent.intersection(tile.sample)
                        guard !clip.isEmpty else { continue }
                        buckets[tile, default: []].append(index)
                        crops[tile, default: .null] = crops[tile, default: .null].union(clip)
                    }
                }
                for (tile, indices) in buckets {
                    let marks = indices.compactMap { signatures[$0].stable }
                    let stable = marks.count == indices.count && tile.rotation == 0 && tile.bounds.origin == .zero
                    let key = PDFOverlayKey(paper: tile, crop: crops[tile]!, marks: stable ? marks : [],
                                                  transient: stable ? nil : indices.map { signatures[$0].appearance },
                                                  owner: stable ? nil : owner)
                    result[tile] = MarkPlan(key: key, annotations: indices.map { annotations[$0] })
                }
                plans = result
            }
        }

        // PDFKit records only the annotation drawing commands. No live
        // annotation, page, view or original document crosses actors.
        func recording(box: PDFDisplayBox, maximum: Int) -> Data? {
            // Bound recording by data size, including dense highlight pages.
            guard maximum > 0 else { return nil }
            let output = RecordingSink(maximum)
            var callbacks = CGDataConsumerCallbacks(putBytes: { info, bytes, count in
                guard let info else { return 0 }
                let output = Unmanaged<RecordingSink>.fromOpaque(info).takeUnretainedValue()
                if count > output.maximum - output.data.count { output.overflow = true }
                if !output.overflow { output.data.append(bytes.assumingMemoryBound(to: UInt8.self), count: count) }
                return count
            }, releaseConsumer: nil)
            var media = key.paper.bounds
            guard let sink = CGDataConsumer(info: Unmanaged.passUnretained(output).toOpaque(), cbks: &callbacks),
                  let context = CGContext(consumer: sink, mediaBox: &media, nil) else { return nil }
            context.beginPDFPage(nil)
            paint(box: box, in: context, sink: output)
            context.endPDFPage()
            context.closePDF()
            return output.overflow ? nil : output.data
        }

        func draw(box: PDFDisplayBox) -> PDFSurface? {
            key.bitmap { paint(box: box, in: $0) }
        }

        private func paint(box: PDFDisplayBox, in context: CGContext, sink: RecordingSink? = nil) {
            for annotation in annotations {
                if sink?.overflow == true { break }
                context.saveGState()
                annotation.draw(with: box, in: context)
                context.restoreGState()
            }
        }
    }

    // Only retain the six latest annotated page plans in this viewport.
    // Never cache PDFKit objects in the cross-document render scheduler.
    private var markCache: [MarkPlan.Page] = []
    var annotationIndexBytes: Int { markCache.reduce(0) { $0 + $1.estimatedBytes } }
    var annotationIndexLimit: Int { min(4 * 1024 * 1024, budget / 48) }

    private func markPlans(_ pages: [PDFRaster], document: PDFDocument) -> [PDFRaster: MarkPlan]? {
        if scheduler.constrained { markCache.removeAll() }
        var plans: [PDFRaster: MarkPlan] = [:]
        for (index, tiles) in Dictionary(grouping: pages, by: \.index) {
            guard let item = document.page(at: index) else { return nil }
            let previous = markCache.firstIndex { $0.rasters.first?.index == index }.map { markCache.remove(at: $0) }
            let old = previous?.signatures ?? []
            // Reuse the immutable array until the first difference. A changed
            // object can keep its identity and modification date.
            var signatures = old
            var annotations = [PDFAnnotation]()
            var unchanged = true
            for annotation in item.annotations where annotation.shouldDisplay {
                let kind = annotation.type
                if kind == "Link" { continue }
                if kind == "Widget" { return nil }
                let offset = annotations.count
                annotations.append(annotation)
                let paths = kind == "Ink" && offset < old.count ? old[offset].appearance.paths : []
                let value = MarkPlan.appearance(annotation, kind: kind, priorPaths: paths)
                if offset < old.count, old[offset].appearance == value { continue }
                unchanged = false
                let snapshot = MarkPlan.Snapshot(annotation, value)
                if offset < old.count { signatures[offset] = snapshot }
                else { signatures.append(snapshot) }
            }
            guard !annotations.isEmpty else { continue }
            if annotations.count < old.count {
                signatures.removeLast(old.count - annotations.count)
                unchanged = false
            }
            let page: MarkPlan.Page
            if unchanged, let previous, previous.rasters == tiles {
                page = previous
            } else {
                page = MarkPlan.Page(tiles, annotations: annotations, signatures: signatures, previous: previous, owner: owner)
            }
            if !scheduler.constrained, page.estimatedBytes <= annotationIndexLimit {
                while markCache.count >= 6 || annotationIndexBytes > annotationIndexLimit - page.estimatedBytes {
                    markCache.removeFirst()
                }
                markCache.append(page)
            }
            if plans.isEmpty { plans = page.plans }
            else { plans.merge(page.plans) { _, new in new } }
        }
        return plans
    }

    private func stage(_ pages: [PDFRaster], in view: PDFView, reusingVisibleTiles spread: Spread? = nil) {
        defer { releasePrepared() }
        guard let host = view.documentView, let document = view.document, source === document,
              view.currentSelection == nil else { discardBack(); return }
        #if os(macOS)
        guard let root = host.layer else { discardBack(); return }
        #else
        let root = host.layer
        #endif
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        guard scheduler.contains(pages), let url = document.documentURL else { discardBack(); return }
        guard let plans = markPlans(pages, document: document) else { discardBack(); return }
        let marks = Set(plans.values.map(\.key))
        if staged == pages, stagedMarks == marks, back.allSatisfy({ $0.host === root }),
           align(back, pages: pages, in: view) { return }
        discardBack()
        guard let id = scheduler.reserve(pages, url: url, owner: owner, marks: marks) else { return }
        stagedMarks = marks
        backTicket = id
        var reusable: [PDFRaster: Tile] = [:]
        reusing = spread
        if let spread, let displayed = spread.displayed {
            for (key, layer) in zip(displayed, spread.layers) where key.tileSize > 0 && layer.host === root {
                reusable[key] = layer
            }
        }
        for spec in pages {
            if let layer = reusable[spec], plans[spec] == nil, layer.ink == nil,
               position(layer, spec: spec, in: view) {
                back.append(layer)
                continue
            }
            guard let surface = scheduler.surface(spec) else { discardBack(); return }
            let core = spec.region
            let layer = Tile(host: root, surface: surface)
            guard position(layer, spec: spec, in: view) else { discardBack(); return }
            if let plan = plans[spec] {
                guard let surface = scheduler.renderOverlay(plan.key, ticket: id, draw: { plan.draw(box: view.displayBox) }) else {
                    discardBack()
                    return
                }
                let visible = plan.key.crop.intersection(core)
                if !visible.isEmpty {
                    let ink = Tile(host: root, surface: surface)
                    ink.frame = Self.overlayFrame(visible, core: core, size: layer.frame.size)
                    layer.ink = ink
                }
            }
            back.append(layer)
        }
        staged = pages
    }

    func present(_ page: PDFPage, in view: PDFView, viewport: PDFPageTurnViewport?) {
        present(page, in: view, viewport: viewport, confirmation: nil)
    }

    private func present(_ page: PDFPage, in view: PDFView, viewport: PDFPageTurnViewport?,
                         confirmation: (@MainActor @Sendable (PDFPreparation) -> Void)?) {
        guard nativeRequest == nil else { confirmation?(.failed); return }
        if requiresInteraction(page, in: view) {
            if !committing && confirmation == nil { suspend(keepingPaper: true) }
            confirmation?(.failed)
            return
        }
        cancelRefresh()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        stage(page, in: view, viewport: viewport)
        if backTicket == nil {
            CATransaction.commit()
            confirmation?(.failed)
            return
        }
        // A synchronous present may already own this opening frame.
        // Keep its drawable and wait for its real presentation callback.
        if let confirmation, primary.ticket != nil, staged == primary.displayed,
           stagedMarks == primary.marks, back.count == primary.layers.count,
           zip(back, primary.layers).allSatisfy({ $0.host === $1.host && $0.frame == $1.frame }),
           visibleGroup(page, in: view), primary.submitting || primary.canvas?.presented == true {
            discardBack()
            if primary.submitting {
                primary.openingWaiters.append(confirmation)
                CATransaction.commit()
            } else {
                CATransaction.commit()
                confirmation(.ready)
            }
            return
        }
        for spread in visible.values where spread !== primary { retire(spread) }
        visible.removeAll()
        if committing, recovery == nil, let restoreOrigin, primary.ticket != nil, backTicket != nil {
            primary.cancelSubmission()
            recoveryView = view
            recovery = (primary, restoreOrigin)
            primary.layers.forEach { $0.host = nil }
            primary = Spread()
        }
        exchange(primary, in: view, navigation: committing, target: page, viewport: viewport, confirmation: confirmation)
        if let document = view.document, page.document === document,
           let group = stops(view, document).pages(containing: document.index(for: page)) {
            visible[group.lowerBound] = primary
        }
        CATransaction.commit()
        if !committing { prefetch(around: page, in: view, viewport: viewport) }
    }

    private func intact(_ layer: Tile, spec: PDFRaster, plan: MarkPlan?) -> Bool {
        guard let paper = scheduler.surface(spec), layer.surface === paper else { return false }
        guard let plan else { return layer.ink == nil }
        let visible = plan.key.crop.intersection(spec.region)
        if visible.isEmpty { return layer.ink == nil }
        guard let ink = layer.ink, let image = scheduler.surface(plan.key), ink.surface === image else { return false }
        let expected = Self.overlayFrame(visible, core: spec.region, size: layer.frame.size)
        return ink.frame.insetBy(dx: -0.001, dy: -0.001).contains(expected)
            && expected.insetBy(dx: -0.001, dy: -0.001).contains(ink.frame)
    }

    private func reject(_ spread: Spread, in view: PDFView?, navigation: Bool) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        // Late validation of an old frame must not cancel a newer annotation or pan request.
        // A failed live resize or pan must not remove the last good drawable.
        // Clear its candidate metadata so the next refresh retries.
        let front = navigation ? nil : spread.canvas
        if front != nil { spread.canvas = nil }
        retire(spread, preservingRefresh: !navigation)
        spread.canvas = front
        guard navigation, let recovery else { return }
        self.recovery = nil
        let prior = recovery.spread
        guard let view, view.window != nil, let document = view.document, document === source,
              !document.isLocked, let pages = prior.displayed, let index = pages.first?.index,
              let group = stops(view, document).pages(containing: index)
        else { retire(prior); return }
        let recoveryID = UUID()
        recovering = recoveryID
        let finish: @MainActor @Sendable (PDFPreparation) -> Void = { [weak self] _ in
            guard let self, self.recovering == recoveryID else { return }
            self.recovering = nil
        }
        recovery.restore()
        guard let host = view.documentView, view.currentSelection == nil,
              let plans = markPlans(pages, document: document) else {
            retire(prior)
            finish(.failed)
            return
        }
        let oldFrames = prior.layers.map(\.frame)
        if let root = host.layer as CALayer?, let canvas = prior.canvas,
           Set(plans.values.map(\.key)) == prior.marks, prior.layers.count == pages.count,
           zip(prior.layers, pages).allSatisfy({ intact($0, spec: $1, plan: plans[$1]) }) {
            prior.layers.forEach { $0.host = root }
            if align(prior.layers, pages: pages, in: view),
               canvas.follow(from: oldFrames, to: prior.layers.map(\.frame), host: root) {
                primary = prior
                visible = [group.lowerBound: prior]
                // This front has already presented. Only its transform changed.
                CATransaction.setCompletionBlock { Task { @MainActor in finish(.ready) } }
                return
            }
        }
        // A replacement has no presentation evidence yet. Hold the recovery
        // gate through Metal confirmation, without recording another jump.
        stage(pages, in: view)
        #if os(macOS)
        // An advanced canvas no longer proves that the old page is visible.
        // Preserve the validated tile identities and re-present their pixels.
        if prior.canvas == nil, let root = host.layer, backTicket != nil,
           prior.marks == stagedMarks, prior.layers.count == pages.count,
           zip(prior.layers, pages).allSatisfy({ intact($0, spec: $1, plan: plans[$1]) }),
           back.count == pages.count {
            for (tile, stagedTile) in zip(prior.layers, back) {
                tile.host = root
                tile.frame = stagedTile.frame
                if let frame = stagedTile.ink?.frame { tile.ink?.frame = frame }
            }
            back = prior.layers
            prior.layers.removeAll()
        }
        #endif
        retire(prior)
        guard backTicket != nil else { finish(.failed); return }
        primary = Spread()
        visible = [group.lowerBound: primary]
        CATransaction.begin()
        exchange(primary, in: view, target: document.page(at: index), confirmation: finish)
        CATransaction.commit()
    }

    private struct Submission {
        let group: ObjectIdentifier
        let resume: CheckedContinuation<Bool, Never>
    }
    private var metalQueue: [Submission] = []
    private func dropQueued(_ spread: Spread) {
        if let index = metalQueue.firstIndex(where: { $0.group == ObjectIdentifier(spread) }) {
            metalQueue.remove(at: index).resume.resume(returning: false)
        }
    }
    // A permit spans drawable acquisition through presentation. A second
    // independent row can encode while the first waits for the display.
    private let submissionLimit: Int
    private var publishing = Set<ObjectIdentifier>()
    private(set) var peakPublishing = 0
    #if PDF_RENDER_WINDOW && os(macOS)
    var admissionBarrier: (() async -> Void)?
    var queuedSpreadCount: Int { metalQueue.count }
    private(set) var turnRetries = 0
    #endif
    var confirmedSpreadCount: Int {
        visible.values.filter { !$0.submitting && $0.canvas?.presented == true }.count
    }

    private func admitSubmissions() {
        let limit = scheduler.constrained ? 1 : submissionLimit
        while publishing.count < limit,
              let index = metalQueue.firstIndex(where: { !publishing.contains($0.group) }) {
            let next = metalQueue.remove(at: index)
            publishing.insert(next.group)
            peakPublishing = max(peakPublishing, publishing.count)
            next.resume.resume(returning: true)
        }
    }

    // Only ordinary page turns own the clip-sized surface. A tiled zoom,
    // preview or continuous scroll must stay with its document group.
    private func navigationClip(_ view: PDFView, host: CALayer, scale: CGFloat,
                                keys: [PDFRaster]) -> CALayer? {
        #if PDF_DIRECT_TEST
        if ReaderPDFRenderingTests.direct {
            return ReaderPDFRenderingTests.rootMetal ? view.superview?.layer : view.layer
        }
        #endif
        #if os(macOS)
        guard !scheduler.constrained, keys.allSatisfy({ $0.tileSize == 0 }),
              let clip = view.documentView?.enclosingScrollView?.contentView.layer,
              host.superlayer === clip, !clip.bounds.isEmpty else { return nil }
        let frame = host.convert(clip.bounds, from: clip)
        let w = (frame.width * scale).rounded(), h = (frame.height * scale).rounded()
        guard w > 0, h > 0, w <= 16384, h <= 16384, w * h <= 16_777_216 else { return nil }
        return clip
        #else
        return nil
        #endif
    }

    /// Publish a complete group while retaining the last Metal front. A
    /// separate lease pins all inputs through GPU completion, even on close.
    private func publishMetal(_ spread: Spread, in view: PDFView) async {
        guard PDFSurface.metalEnabled, let ticket = spread.ticket else { return }
        let token = generation
        let group = ObjectIdentifier(spread)
        if metalQueue.isEmpty, publishing.count < (scheduler.constrained ? 1 : submissionLimit),
           publishing.insert(group).inserted {
            peakPublishing = max(peakPublishing, publishing.count)
        } else {
            let admitted = await withCheckedContinuation { (resume: CheckedContinuation<Bool, Never>) in
                dropQueued(spread)
                let item = Submission(group: group, resume: resume)
                if ticket == pendingPresentation || spread === preview || spread === primary {
                    metalQueue.insert(item, at: 0)
                } else {
                    metalQueue.append(item)
                }
                admitSubmissions()
            }
            guard admitted else { return }
        }
        defer {
            publishing.remove(group)
            admitSubmissions()
        }
        #if PDF_RENDER_WINDOW && os(macOS)
        await admissionBarrier?()
        #endif
        guard generation == token, ticket == spread.ticket,
              source === view.document, view.document?.isLocked == false, view.currentSelection == nil,
              let window = view.window, let root = spread.layers.first?.host,
              let keys = spread.displayed, keys.count == spread.layers.count,
              let url = source?.documentURL else { return }
        // PDFKit may scale its document view independently of the window.
        guard let first = keys.first, let tile = spread.layers.first, tile.frame.width > 0 else { return }
        let scale = first.region.width / tile.frame.width
        var patches = [PDFMetalCanvas.Patch]()
        var bounds = CGRect.null
        for (layer, key) in zip(spread.layers, keys) {
            guard layer.host === root, let paper = scheduler.surface(key) else { return }
            bounds = bounds.union(layer.frame)
            let crop = key.region.offsetBy(dx: -key.sample.minX, dy: -key.sample.minY)
            patches.append(.init(surface: paper, source: crop, destination: layer.frame, overlay: false))
            if let mark = spread.marks.first(where: { $0.paper == key }) {
                let visible = key.region.intersection(mark.crop)
                if visible.isEmpty { continue }
                guard let surface = scheduler.surface(mark), let ink = layer.ink else { return }
                patches.append(.init(surface: surface,
                                     source: visible.offsetBy(dx: -mark.crop.minX, dy: -mark.crop.minY),
                                     destination: ink.frame.offsetBy(dx: layer.frame.minX, dy: layer.frame.minY),
                                     overlay: true))
            }
        }
        let extent = bounds
        // Far-apart tiles of a zoomed spread can span a huge transparent
        // gutter. Bound the drawable to what the viewport can expose.
        if (bounds.width * scale) * (bounds.height * scale) > 16_777_216 ||
            max(bounds.width, bounds.height) * scale > 16384 {
            guard let host = view.documentView else { return }
            let clip = host.convert(view.bounds, from: view).standardized.intersection(bounds)
            guard !clip.isEmpty else { return }
            let x = floor((clip.minX - bounds.minX) * scale)
            let y = floor((clip.minY - bounds.minY) * scale)
            bounds = CGRect(x: bounds.minX + x / scale, y: bounds.minY + y / scale,
                            width: (ceil(clip.width * scale) + 1) / scale,
                            height: (ceil(clip.height * scale) + 1) / scale)
        }
        func stillValid() -> Bool {
            generation == token && ticket == spread.ticket && source === view.document &&
                view.window === window && view.document?.isLocked == false && view.currentSelection == nil &&
                spread.layers.first?.host === root && !Task.isCancelled
        }
        // Every submission pins its own inputs until GPU completion, including
        // when the target is superseded or a drawable is lost.
        #if os(macOS)
        let flushNavigation = ticket == pendingPresentation
        #else
        let flushNavigation = false
        #endif
        var retryFresh = false
        for attempt in 0...3 {
            if attempt > 0 && !retryFresh {
                let clock = PDFDisplayClock()
                await clock.run(in: window) { _ in false }
                guard !clock.stalled else { return }
            }
            guard stillValid() else { return }
            retryFresh = false
            if spread.pending == nil {
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                let clip = ticket == pendingPresentation && spread === primary
                    ? navigationClip(view, host: root, scale: scale, keys: keys) : nil
                if clip == nil, attempt == 0, let spare, !scheduler.constrained,
                   spare.reuse(window: window, host: root, frame: bounds, scale: scale) {
                    spread.pending = spare
                    reusedCanvases += 1
                } else {
                    spare?.retire()
                    spread.pending = PDFMetalCanvas(window: window, host: root, frame: bounds, scale: scale, clip: clip)
                }
                spare = nil
                spread.pending?.recordCrop(in: extent)
                // Navigation already has a Metal presentation fence. Flush
                // new Mac layers before acquiring a drawable, even on the
                // first attempt. Do not gate retries on unrelated animations.
                if flushNavigation || (attempt == 0 && ticket == pendingPresentation) {
                    CATransaction.commit()
                    #if os(macOS)
                    CATransaction.flush()
                    #endif
                } else {
                    await withCheckedContinuation { (attached: CheckedContinuation<Void, Never>) in
                        CATransaction.setCompletionBlock { attached.resume() }
                        CATransaction.commit()
                        #if os(macOS)
                        CATransaction.flush()
                        #endif
                    }
                }
            }
            guard stillValid() else { return }
            // A scrolling host can keep the implicit transaction open across
            // the attachment callback. Publish the new layer before acquiring
            // its first drawable. Resident movement never enters this path.
            if !flushNavigation, (ticket != pendingPresentation || attempt > 0), spread.pending != nil {
                CATransaction.flush()
                guard stillValid() else { return }
            }
            guard let candidate = spread.pending,
                  let lease = scheduler.reserve(keys, url: url, owner: owner, marks: spread.marks) else { continue }
            scheduler.holdUntilRemoved(lease)
            let shown = await candidate.display(patches) { [scheduler] in scheduler.release(lease) }
            guard spread.pending === candidate, stillValid() else { return }
            if shown {
                #if os(macOS)
                candidate.bridgeIdleGap(patches, window: window) { [weak self, weak spread, weak view] in
                    guard let self, let spread, let view else { return false }
                    return self.generation == token && self.primary === spread && spread.ticket == ticket &&
                        !self.scheduler.constrained && view.document === self.source && view.currentSelection == nil
                }
                #endif
                return
            }
            // A discarded drawable never counts as a confirmed page.
            os_signpost(.event, log: readerPDFRenderLog, name: "MetalRetry", "attempt=%d reused=%d",
                        attempt, candidate.reused ? 1 : 0)
            retryFresh = candidate.reused && ticket == pendingPresentation && candidate.missedPresentation
            #if os(macOS)
            #if PDF_RENDER_WINDOW
            if ticket == pendingPresentation && attempt < 3 { turnRetries += 1 }
            #endif
            // Try the attached layer once before replacing it. Recreating
            // it on every retry can repeatedly lose the first drawable.
            if attempt.isMultiple(of: 2), candidate.retryDiscard(in: window) {
                retryFresh = true
                continue
            }
            if attempt == 0, ticket == pendingPresentation, candidate.discarded {
                retryFresh = true
            }
            #endif
            if candidate.reused && candidate.missedPresentation {
                reuseCooldown = 64
                spare?.retire()
                spare = nil
            }
            candidate.retire()
            spread.pending = nil
        }
    }

    private func exchange(_ spread: Spread, in view: PDFView, navigation: Bool = false, target: PDFPage? = nil,
                          viewport: PDFPageTurnViewport? = nil,
                          confirmation: (@MainActor @Sendable (PDFPreparation) -> Void)? = nil) {
        // A commit can be superseded before CA runs its completion. Bind the
        // evidence to this particular ticket and layer tree, never a page number.
        guard backTicket != nil else { confirmation?(.failed); return }
        spread.cancelSubmission()
        if let preview, preview.ticket == backTicket {
            spread.pending = preview.pending
            preview.pending = nil
            self.preview = nil
        }
        spread.submitting = true
        let old = spread.ticket
        if let old { scheduler.holdUntilRemoved(old) }
        let candidate = backTicket
        let frames = back.map(\.frame)
        let token = generation
        #if PDF_FRAME_TRACE
        let exchangeStart = CACurrentMediaTime()
        #endif
        let tracksPosition = navigation || (old != nil && pendingPresentation == old)
        if tracksPosition { pendingPresentation = candidate }
        let request = metrics.current
        let ledger = scheduler
        // Overlap navigation's first submission with the host transaction.
        // Both must finish before accepting the replacement below.
        let publishing: Task<Void, Never>?
        if navigation && spread.pending == nil {
            #if os(macOS) || PDF_DIRECT_TEST
            // Move the resident layer in the very same transaction as the
            // PDFKit clip. A later move can leave it offscreen for one refresh.
            #if os(macOS)
            let transfer = true
            #else
            let transfer = ReaderPDFRenderingTests.direct
            #endif
            if transfer, spread === primary, !scheduler.constrained,
               let prior = recovery?.spread, let front = prior.canvas,
               // The cooldown limits reattachment of detached canvases.
               // A confirmed replacement in the clip is already on screen.
               reuseCooldown == 0 || front.viewportMounted,
               let window = view.window, let root = back.first?.host, let first = staged?.first,
               let tile = back.first, tile.frame.width > 0 {
                let extent = frames.reduce(CGRect.null) { $0.union($1) }
                let scale = first.region.width / tile.frame.width
                let clip = navigationClip(view, host: root, scale: scale, keys: staged ?? [])
                if front.advance(window: window, host: root, frame: extent, scale: scale, clip: clip) {
                    prior.canvas = nil
                    spread.pending = front
                    front.recordCrop(in: extent)
                    #if PDF_RENDER_WINDOW
                    mountedAttempts += 1
                    #endif
                    reusedCanvases += 1
                }
            }
            #endif
            publishing = Task { @MainActor [weak self, weak view, weak spread] in
                guard let self, let view, let spread, spread.ticket == candidate, self.generation == token else { return }
                #if PDF_FRAME_TRACE
                print("MOUNT", exchangeStart, CACurrentMediaTime())
                #endif
                await self.publishMetal(spread, in: view)
            }
        } else {
            publishing = nil
        }
        #if PDF_RENDER_WINDOW && os(macOS)
        let mounted = publishing != nil ? spread.pending : nil
        #endif
        let confirm: () -> Void = { [weak self, weak view, weak spread] in
            Task { @MainActor in
                var accepted = false
                defer { confirmation?(accepted ? .ready : .failed) }
                if let old { ledger.release(old) }
                guard let self, let candidate, let spread, spread.ticket == candidate else { return }
                if let publishing {
                    await publishing.value
                    guard spread.ticket == candidate else { return }
                } else if spread.pending == nil, let view, self.generation == token, self.source === view.document,
                   view.currentSelection == nil, view.document?.isLocked == false {
                    await self.publishMetal(spread, in: view)
                    guard spread.ticket == candidate else { return }
                }
                let pending = self.pendingPresentation == candidate
                defer {
                    if !accepted && pending { self.pendingPresentation = nil }
                    if !accepted { spread.cancelSubmission() }
                    if !accepted && self.generation == token {
                        if pending { self.metrics.finish(request, .failed) }
                        self.reject(spread, in: view, navigation: pending)
                    }
                }
                guard let canvas = spread.pending, canvas.presented,
                      self.generation == token, let view, view.window != nil,
                      let document = view.document, self.source === document, !document.isLocked,
                      let host = view.documentView, let keys = spread.displayed,
                      spread.layers.count == frames.count, keys.count == frames.count,
                      view.currentSelection == nil,
                      let plans = self.markPlans(keys, document: document),
                      Set(plans.values.map(\.key)) == spread.marks else { return }
                let confirmsOpening = confirmation != nil || !spread.openingWaiters.isEmpty
                if pending || confirmsOpening {
                    guard let page = target ?? keys.first.flatMap({ document.page(at: $0.index) }),
                          self.visibleGroup(page, in: view) else { return }
                }
                for (i, layer) in spread.layers.enumerated() {
                    guard layer.host === host.layer,
                          self.intact(layer, spec: keys[i], plan: plans[keys[i]]),
                          let page = document.page(at: keys[i].index),
                          page.rotation == keys[i].rotation, view.displayBox.rawValue == keys[i].box,
                          page.bounds(for: view.displayBox) == keys[i].bounds else { return }
                }
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                #if PDF_RENDER_WINDOW && os(macOS)
                if canvas === mounted { self.mountedTurns += 1 }
                #endif
                // Pixel snapping during an in-flight scroll can translate the
                // entire spread. Reuse only a rigid move on the original host.
                if frames != spread.layers.map(\.frame) {
                    guard !navigation, !pending, !confirmsOpening,
                          canvas.follow(from: frames, to: spread.layers.map(\.frame), host: host.layer)
                    else { CATransaction.commit(); return }
                }
                self.recycle(spread.canvas)
                spread.submitting = false
                spread.canvas = canvas
                spread.pending = nil
                CATransaction.commit()
                os_signpost(.event, log: readerPDFRenderLog, name: "MetalTakeover", "layers=%d", frames.count)
                #if PDF_FRAME_TRACE
                if pending { print("ACCEPT", exchangeStart, CACurrentMediaTime()) }
                #endif
                accepted = true
                spread.finishOpening(.ready)
                if pending {
                    // Recording the next spread can invoke PDFKit on the main
                    // actor. Start only after this drawable is on screen, while
                    // the previous front still pins any reusable transient ink.
                    if spread === self.primary, let target {
                        self.prefetch(around: target, in: view, viewport: viewport)
                    }
                    self.pendingPresentation = nil
                    self.discardRecovery(recycleCanvas: true)
                }
                os_signpost(.event, log: readerPDFRenderLog, name: "LayerTakeover", "layers=%d", frames.count)
                if pending && spread === self.primary {
                    // The recovery spread held its full reservation during the
                    // first prediction. Retry once after releasing those pins.
                    if self.retryPrediction == candidate, let target {
                        self.retryPrediction = nil
                        self.prefetch(around: target, in: view, viewport: viewport)
                    }
                    self.metrics.finish(request, .buffered)
                    NotificationCenter.default.post(name: Self.didTakeOver, object: view)
                }
            }
        }
        // A mounted Mac turn with no retiring ticket can finalize as
        // soon as the drawable is presented and its geometry validated.
        // Keep the transaction fence for old leases and non-navigation work.
        #if os(macOS)
        if navigation, publishing != nil, old == nil {
            confirm()
        } else {
            CATransaction.setCompletionBlock(confirm)
        }
        #else
        CATransaction.setCompletionBlock(confirm)
        #endif
        os_signpost(.event, log: readerPDFRenderLog, name: "LayerExchange", "layers=%d", back.count)
        let retained = Set(back.map(ObjectIdentifier.init))
        for layer in spread.layers where !retained.contains(ObjectIdentifier(layer)) { layer.host = nil }
        spread.ticket = backTicket
        backTicket = nil
        spread.displayed = staged
        spread.marks = stagedMarks
        reusing = nil
        stagedMarks.removeAll()
        staged = nil
        swap(&spread.layers, &back)
        back.removeAll()
    }

    /// Scroll notifications are coalesced by the navigation view. An unchanged
    /// tile set moves with its host without producing a new raster request.
    func refreshVisible(_ page: PDFPage, in view: PDFView, invalidatingAnnotations: Bool = false) {
        guard enabled, !defersPosition, staged == nil, view.currentSelection == nil,
              let document = view.document, page.document === document, !document.isLocked, !document.isEncrypted,
              view.window != nil else { return }
        if source !== document {
            reset()
            source = document
            open(document, in: view)
        }
        let layout = stops(view, document)
        guard let target = layout.pages(containing: document.index(for: page))?.lowerBound else { return }
        var groups = [Int: PDFPage]()
        if view.displayMode.readerIsContinuous {
            // PDFKit may still report a fully clipped row after zooming.
            // A drawable outside the viewport may never be presented. Keep
            // the explicit target and include a row if either leaf intersects.
            for item in view.visiblePages where item.document === document {
                guard let group = layout.pages(containing: document.index(for: item)),
                      groups[group.lowerBound] == nil else { continue }
                let rect = view.convert(item.bounds(for: view.displayBox), from: item).standardized
                if !rect.intersection(view.bounds).isEmpty { groups[group.lowerBound] = item }
            }
        }
        sampleScroll(view, layout: layout)
        let rows = groups
        groups[target] = page
        for (index, spread) in visible where groups[index] == nil {
            visible[index] = nil
            retire(spread)
        }
        for index in groups.keys where visible[index] == nil {
            visible[index] = Spread()
            metrics.enterSpread()
            os_signpost(.event, log: readerPDFRenderLog, name: "SpreadEnter", "index=%d", index)
        }
        guard let selected = visible[target] else { return }
        primary = selected
        refreshSpread(selected, page: page, in: view, invalidatingAnnotations: invalidatingAnnotations)
        for (index, item) in groups where index != target {
            if let spread = visible[index] {
                refreshSpread(spread, page: item, in: view, invalidatingAnnotations: invalidatingAnnotations)
            }
        }
        predictScroll(view, document: document, layout: layout, rows: rows)
    }

    private func liveKeys(_ spread: Spread, page: PDFPage, in view: PDFView) -> [PDFRaster]? {
        guard let keys = plan(page, in: view, viewport: nil, live: true) else { return nil }
        #if os(macOS)
        if fastScroll, keys.first?.tileSize == 0, spread.displayed != keys, spread.refreshing != keys { return scrollKeys(keys) }
        // Reversing across the padding boundary must not tear down a complete
        // drawable just to drop an edge strip and immediately need it again.
        if !scheduler.constrained, let mounted = spread.displayed,
           mounted.count > keys.count, keys.contains(where: { $0.tileSize > 0 }),
           Set(mounted.map(\.index)) == Set(keys.map(\.index)), Set(mounted).isSuperset(of: keys) {
            return mounted
        }
        #endif
        return keys
    }

    private func refreshSpread(_ spread: Spread, page: PDFPage, in view: PDFView, invalidatingAnnotations: Bool) {
        guard !requiresInteraction(page, in: view) else { retire(spread); return }
        guard let keys = liveKeys(spread, page: page, in: view) else {
            if invalidatingAnnotations { retire(spread) }
            return
        }
        guard let document = view.document, let plans = markPlans(keys, document: document) else {
            retire(spread)
            return
        }
        let marks = Set(plans.values.map(\.key))
        if invalidatingAnnotations && spread.marks != marks { retire(spread) }
        let original = spread.layers.map(\.frame)
        let viewport = view.documentView?.convert(view.bounds, from: view) ?? .zero
        if spread.displayed == keys, spread.marks == marks,
           zip(spread.layers, keys).allSatisfy({ intact($0, spec: $1, plan: plans[$1]) }),
           align(spread.layers, pages: keys, in: view),
           spread.submitting || spread.canvas?.follow(from: original, to: spread.layers.map(\.frame),
                                                         host: spread.layers.first?.host) == true &&
                spread.canvas?.covers(viewport.intersection(spread.layers.reduce(CGRect.null) { $0.union($1.frame) })) == true {
            cancelRefresh(spread)
            return
        }
        guard spread.refreshing != keys || spread.refreshingMarks != marks else { return }
        // Pin shared tiles before relinquishing the previous subscription.
        let started = CACurrentMediaTime()
        let resident = scheduler.contains(keys)
        if scrollPlan != nil, spread.displayed == nil, spread.refresh == nil {
            let ready = resident && marks.allSatisfy { scheduler.hasOverlay($0) }
            scroll.entered(ready: ready)
            rowBytes = keys.reduce(0) { $0 + $1.bytes } + marks.reduce(0) { $0 + $1.bytes }
            #if PDF_DIRECT_TEST
            predictedRows += 1
            if ready { readyRows += 1 }
            #endif
        }
        let previousTicket = spread.refresh
        spread.refresh = nil
        spread.refreshing = nil
        spread.refreshingMarks.removeAll()
        let ticket = acquire(keys, replacing: previousTicket, plans: plans)
        if let previousTicket { scheduler.release(previousTicket) }
        guard let id = ticket else { return }
        if spread === primary, keys.contains(where: { $0.tileSize > 0 }) { cancelPrefetch() }
        spread.refreshing = keys
        spread.refreshingMarks = marks
        spread.refresh = id
        // Keep the target page alive through asynchronous rasterization.
        // PDFKit may release a non-current leaf while the row is still visible.
        scheduler.whenReady(id) { [weak self, weak view, weak spread] ready in
            guard let self, let spread, spread.refresh == id else { return }
            spread.refresh = nil
            spread.refreshing = nil
            spread.refreshingMarks.removeAll()
            defer { self.scheduler.release(id) }
            guard ready else { return }
            guard let view, page.document === view.document, view.window != nil, self.staged == nil, view.currentSelection == nil,
                  self.liveKeys(spread, page: page, in: view) == keys else { return }
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            defer { CATransaction.commit() }
            #if PDF_DIRECT_TEST
            if self.fastScroll, let full = self.plan(page, in: view, viewport: nil, live: true),
               keys.first?.size != full.first?.size { self.previewSpreads += 1 }
            #endif
            let previous = spread.displayed
            self.stage(keys, in: view, reusingVisibleTiles: spread)
            self.exchange(spread, in: view)
            if !resident { self.scroll.record(CACurrentMediaTime() - started) }
            guard spread === self.primary else { return }
            if keys.contains(where: { $0.tileSize > 0 }) {
                var keep = Set(keys)
                if spread.displayed == keys, let previous, let url = self.source?.documentURL,
                   !self.scheduler.constrained {
                    let depth = spread.pan.depth(from: previous, to: keys, at: started,
                                                 missLatency: resident ? nil : CACurrentMediaTime() - started)
                    let edge = PDFRaster.leadingEdge(from: previous, to: keys, depth: depth)
                    // Guard tiles are optional. Never displace another viewport's
                    // working set or delay the visible group for them.
                    let missing = edge.filter { self.scheduler.surface($0) == nil }
                    keep.formUnion(edge)
                    if !missing.isEmpty, missing.reduce(0, { $0 + $1.bytes }) <= self.budget - self.scheduler.used,
                       let ticket = self.scheduler.reserve(missing, url: url, owner: self.owner, speculative: true) {
                        self.speculative[missing] = ticket
                    }
                }
                self.scheduler.retain(keep, session: self.session, owner: self.owner)
            } else if self.scrollPlan == nil {
                self.prefetch(around: page, in: view, viewport: nil)
            }
        }
    }
}

#if PDF_DIRECT_TEST
extension PDFPageBuffer {
    // Sample already mounted paper and ink. Avoid rebuilding the annotation index at each tick.
    var measuredPages: Set<Int> {
        var result = Set<Int>()
        for spread in visible.values where !spread.submitting && spread.canvas?.presented == true {
            guard let keys = spread.displayed, keys.count == spread.layers.count else { continue }
            for (key, tile) in zip(keys, spread.layers) where tile.surface != nil {
                if tile.ink?.surface != nil || !spread.marks.contains(where: { $0.paper == key }) {
                    result.insert(key.index)
                }
            }
        }
        return result
    }

    func measureRasterPages(_ document: PDFDocument, in view: PDFView, url: URL) async throws {
        let probe = PDFRasterProbe()
        let id = UUID()
        let scale = view.scaleFactor * (view.window.map {
            #if os(macOS)
            $0.backingScaleFactor
            #else
            $0.traitCollection.displayScale
            #endif
        } ?? 1)
        for index in 0..<document.pageCount {
            guard let page = document.page(at: index) else { throw CancellationError() }
            let box = page.bounds(for: view.displayBox)
            let rotated = !page.rotation.isMultiple(of: 180)
            let size = CGSize(width: ((rotated ? box.height : box.width) * scale).rounded(),
                              height: ((rotated ? box.width : box.height) * scale).rounded())
            let rect = CGRect(origin: .zero, size: size)
            let spec = PDFRaster(session: id, index: index, box: Int(view.displayBox.rawValue),
                                       bounds: box, rotation: page.rotation, size: size,
                                       region: rect, sample: rect, tileSize: 0, bleed: 0)
            let start = CACurrentMediaTime()
            guard await probe.draw(spec, url: url) else { throw CancellationError() }
            let paper = CACurrentMediaTime()
            guard let plans = markPlans([spec], document: document) else { throw CancellationError() }
            let planned = CACurrentMediaTime()
            if let plan = plans[spec], plan.draw(box: view.displayBox) == nil { throw CancellationError() }
            let end = CACurrentMediaTime()
            print("RASTER", document.pageCount, index + 1, Int(size.width), Int(size.height),
                  (paper - start) * 1000, (planned - paper) * 1000, (end - planned) * 1000,
                  plans.count, (end - start) * 1000)
            if index % 50 == 0 { fflush(nil) }
        }
        await probe.close(id)
        fflush(nil)
    }
}
#endif
#endif
