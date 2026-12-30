#if !PDF_DIRECT_TEST
import GraphicsCore
#endif
import QuartzCore
#if os(macOS)
import AppKit
public typealias PDFWindow = NSWindow
#else
import UIKit
public typealias PDFWindow = UIWindow
#endif

// Convert view coordinates once when entering the page layout model.
private func layoutRect(_ rect: CGRect) -> Rect2D {
    Rect2D(origin: .init(x: rect.minX, y: rect.minY), size: .init(width: rect.width, height: rect.height))
}

#if os(macOS)
extension PDFSidebarPlacement {
    public mutating func update(viewportWidth: CGFloat, page: CGRect, insets: PDFSidebarInsets,
                                scrollbarWidth: CGFloat = 0, centering: Bool = false) {
        update(viewportWidth: viewportWidth, page: layoutRect(page), insets: insets,
               scrollbarWidth: scrollbarWidth, centering: centering)
    }
}
#endif

extension PDFFitMode {
    public func factor(current: CGFloat, row: CGSize, viewport: CGSize) -> CGFloat? {
        factor(current: Double(current), row: Size2D(width: row.width, height: row.height),
               viewport: Size2D(width: viewport.width, height: viewport.height)).map { CGFloat($0) }
    }
}

extension PDFPanDirection {
    public init(movement: CGPoint) {
        self.init(movement: Point2D(x: movement.x, y: movement.y))
    }
    public func distance(in movement: CGPoint) -> CGFloat {
        distance(in: Point2D(x: movement.x, y: movement.y))
    }
}

/// A clock lives only for the duration of a burst. A stalled display link
/// (e.g. an occluded window) must not strand a final position or a rollback.
@MainActor
public final class PDFDisplayClock: NSObject {
    private let ticks = AsyncStream<Double>.makeStream(bufferingPolicy: .bufferingNewest(1))
    private var lastTick = CACurrentMediaTime()
    public private(set) var stalled = false

    @objc private func tick(_ link: CADisplayLink) {
        stalled = false
        lastTick = CACurrentMediaTime()
        ticks.continuation.yield(link.targetTimestamp)
    }

    public func run(in window: PDFWindow?, interactive: Bool = false, _ update: (Double) -> Bool) async {
        let selector = #selector(tick(_:))
        #if os(macOS)
        let link = window?.displayLink(target: self, selector: selector)
        #else
        let link: CADisplayLink?
        if #available(iOS 27, *) {
            link = window?.windowScene?.displayLink(target: self, selector: selector)
        } else {
            link = window?.windowScene?.screen.displayLink(withTarget: self, selector: selector)
        }
        #endif
        let process = ProcessInfo.processInfo
        let active = interactive && !process.isLowPowerModeEnabled && link != nil
        #if os(iOS)
        // Scope the scheduling hint to the same short burst as the link.
        // Cancellation, stalled screens and the last tick all end it.
        let activity = active ? process.beginActivity(options: .userInteractive, reason: "PDF page turn") : nil
        defer { if let activity { process.endActivity(activity) } }
        #endif
        if active {
            #if os(macOS)
            let peak = Float(window?.screen?.maximumFramesPerSecond ?? 60)
            #else
            let peak = Float(window?.windowScene?.screen.maximumFramesPerSecond ?? 60)
            #endif
            let rate = min(120, max(1, peak))
            link?.preferredFrameRateRange = CAFrameRateRange(minimum: rate, maximum: rate, preferred: rate)
        }
        link?.add(to: .main, forMode: .common)
        let watchdog = Task {
            while !Task.isCancelled {
                try await Task.sleep(for: .milliseconds(250))
                let now = CACurrentMediaTime()
                if now - lastTick >= 0.25 {
                    stalled = true
                    ticks.continuation.yield(now)
                }
            }
        }
        defer {
            watchdog.cancel()
            link?.invalidate()
            ticks.continuation.finish()
        }
        for await target in ticks.stream {
            if Task.isCancelled || !update(target) { return }
        }
    }
}

#if os(macOS) || PDF_DIRECT_TEST
/// One per viewport. Frame IDs never restart on a navigation or screen change.
/// The GPU and presentation callbacks may arrive in either order.
struct PDFPresentationBudget {
    struct Reservation: Equatable {
        let id: UInt64
        let generation: UInt64
    }

    enum Result { case presented(Double), discarded, unobserved }
    enum Block { case retired, acquiring, gpu, presentation }

    let pool: Int
    private(set) var limit: Int
    private(set) var generation: UInt64 = 0
    private(set) var reservation: Reservation?
    private(set) var outstanding = Set<UInt64>()
    private(set) var retired = false
    private var sequence: UInt64 = 0
    private var free: [Int]
    private var busy: [UInt64: Int] = [:]
    private var previous: Double?
    private var samples = 0
    private var fast = 0
    private var windows = 0
    private var profile: ClosedRange<Double>?

    init(pool: Int = 3, slots: Int = 3, experimentalLimit: Int = 2) {
        precondition((2...3).contains(pool) && (2...3).contains(slots))
        self.pool = pool
        limit = min(pool, max(2, experimentalLimit))
        free = Array(0..<slots)
    }

    var blocked: Block? {
        if retired { return .retired }
        if reservation != nil { return .acquiring }
        if free.isEmpty { return .gpu }
        if outstanding.count >= limit { return .presentation }
        return nil
    }

    mutating func reserve() -> Reservation? {
        guard blocked == nil else { return nil }
        sequence += 1
        let token = Reservation(id: sequence, generation: generation)
        reservation = token
        return token
    }

    mutating func cancel(_ token: Reservation) {
        if reservation == token { reservation = nil }
    }

    func slot(for token: Reservation) -> Int? {
        guard reservation == token, token.generation == generation, !retired,
              outstanding.count < limit else { return nil }
        return free.last
    }

    mutating func publish(_ token: Reservation) -> Bool {
        guard let slot = slot(for: token) else { return false }
        reservation = nil
        free.removeLast()
        busy[token.id] = slot
        outstanding.insert(token.id)
        return true
    }

    func inUse(_ id: UInt64) -> Bool { busy[id] != nil || outstanding.contains(id) }

    mutating func completed(_ id: UInt64) -> Bool {
        guard let slot = busy.removeValue(forKey: id) else { return false }
        free.append(slot)
        return true
    }

    mutating func end(_ id: UInt64, _ result: Result) -> Bool {
        switch result {
        case .presented(let time): guard time.isFinite, time > 0 else { return false }
        case .discarded: break
        case .unobserved: return false
        }
        return outstanding.remove(id) != nil
    }

    mutating func invalidate(screenChanged: Bool = false) {
        generation += 1
        reservation = nil
        if screenChanged { resetCadence() }
    }

    mutating func retire() {
        retired = true
        invalidate(screenChanged: true)
        outstanding.removeAll()
        // Only completed(_:) can release a busy slot.
    }

    mutating func resetCadence() {
        profile = nil
        previous = nil
        samples = 0
        windows = 0
        fast = 0
        limit = 2
        if outstanding.count >= limit { reservation = nil }
    }

    // Approval belongs to the current display and workload. No approved
    // profile ships by default. A missed/unstable window revokes promotion.
    mutating func observe(_ target: Double, approvedPeriod: ClosedRange<Double>? = nil) {
        guard target.isFinite, target > 0, let approvedPeriod,
              approvedPeriod.upperBound < 1.0 / 60 else { resetCadence(); return }
        if profile != approvedPeriod {
            resetCadence()
            profile = approvedPeriod
        }
        defer { previous = target }
        guard let previous else { return }
        let interval = target - previous
        guard interval > 0, interval < 0.1 else { resetCadence(); return }
        samples += 1
        if approvedPeriod.contains(interval) { fast += 1 }
        guard samples == 30 else { return }
        guard fast == samples else { resetCadence(); return }
        samples = 0
        fast = 0
        windows += 1
        if windows >= 2 { limit = pool }
    }
}

import Metal

/// Acquisition can block. Only the immutable layer reference crosses to the
/// serial acquisition queue. All admission and publication happen on MainActor.
private final class PDFDrawableSource: @unchecked Sendable {
    struct Lease: @unchecked Sendable { let drawable: CAMetalDrawable }
    private let layer: CAMetalLayer
    #if os(macOS)
    private let queue = DispatchQueue(label: "PDFRendering.nextDrawable", qos: .userInteractive)
    #else
    private let queue = DispatchQueue(label: "PDFRendering.nextDrawable", qos: .userInitiated)
    #endif

    init(_ layer: CAMetalLayer) { self.layer = layer }

    func next() async -> Lease? {
        await withCheckedContinuation { continuation in
            queue.async { [self] in
                autoreleasepool { continuation.resume(returning: layer.nextDrawable().map(Lease.init)) }
            }
        }
    }
}

/// The caller retains the last presented Metal frame until replacement. A frame that has crossed commit can no longer be cancelled.
@MainActor
final class PDFMetalPresenter: NSObject {
    #if PDF_DIRECT_TEST
    static var callbacks = 0
    static var discardedCallbacks = 0
    #endif
    typealias Token = PDFPresentationBudget.Reservation
    struct Submission {
        let id: UInt64
        let admitted, acquired, committed: Double
        let older: Int
    }

    private let source: PDFDrawableSource
    private let queue: MTLCommandQueue
    private weak var window: PDFWindow?
    private var budget: PDFPresentationBudget
    private var waiter: CheckedContinuation<Void, Never>?
    private var acquiring = false
    private var latest: UInt64 = 0
    private var finalRequested = false
    private let pressure = DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical], queue: .main)
    private let fixedExperiment: Bool
    private var deadlines: [UInt64: Task<Void, Never>] = [:]
    var onRetire: (Int) -> Void = { _ in }
    var onDiscard: (UInt64) -> Void = { _ in }

    func refresh(target: Double, approvedPeriod: ClosedRange<Double>? = nil) {
        guard !budget.retired, !fixedExperiment else { return }
        budget.observe(target, approvedPeriod: approvedPeriod)
        if budget.blocked == nil { wake() }
    }

    @objc private func screenChanged(_ note: Notification) { invalidate(screenChanged: true) }
    @objc private func closed(_ note: Notification) { retire() }

    init(layer: CAMetalLayer, window: PDFWindow, queue: MTLCommandQueue,
         slots: Int = 3, experimentalLimit: Int? = nil) {
        fixedExperiment = experimentalLimit != nil
        self.window = window
        self.queue = queue
        source = PDFDrawableSource(layer)
        budget = .init(pool: layer.maximumDrawableCount, slots: slots, experimentalLimit: experimentalLimit ?? 2)
        super.init()
        let center = NotificationCenter.default
        #if os(macOS)
        for name in [NSWindow.didChangeScreenNotification, NSWindow.didChangeBackingPropertiesNotification] {
            center.addObserver(self, selector: #selector(screenChanged), name: name, object: window)
        }
        center.addObserver(self, selector: #selector(closed), name: NSWindow.willCloseNotification, object: window)
        center.addObserver(self, selector: #selector(screenChanged), name: NSApplication.didBecomeActiveNotification, object: nil)
        #else
        if let scene = window.windowScene {
            center.addObserver(self, selector: #selector(closed), name: UIScene.didDisconnectNotification, object: scene)
            center.addObserver(self, selector: #selector(screenChanged), name: UIScene.didActivateNotification, object: scene)
        }
        #endif
        pressure.setEventHandler { [weak self] in
            MainActor.assumeIsolated {
                self?.budget.resetCadence()
            }
        }
        pressure.resume()
    }

    func idle(in target: PDFWindow) -> Bool {
        window === target && !budget.retired && !acquiring && waiter == nil &&
            deadlines.isEmpty && budget.outstanding.isEmpty && budget.reservation == nil
    }

    private func wake() {
        let pending = waiter
        waiter = nil
        pending?.resume()
    }

    func invalidate(screenChanged: Bool = false) {
        finalRequested = false
        budget.invalidate(screenChanged: screenChanged)
        wake()
    }

    func retire() {
        guard !budget.retired else { return }
        let missing = budget.outstanding.count
        budget.retire()
        NotificationCenter.default.removeObserver(self)
        pressure.cancel()
        for task in deadlines.values { task.cancel() }
        deadlines.removeAll()
        wake()
        onRetire(missing)
    }

    private func ended(_ token: Token, result: PDFPresentationBudget.Result) -> Bool {
        guard budget.end(token.id, result) else { return false }
        if !budget.inUse(token.id) { deadlines.removeValue(forKey: token.id)?.cancel() }
        wake()
        // A screen change can invalidate a published token after submission.
        // Settle the waiter even when its drawable must not be accepted.
        guard budget.generation == token.generation else {
            onDiscard(token.id)
            return false
        }
        return true
    }

    private func waitForRefresh(plan: UInt64, generation: UInt64) async throws {
        let clock = PDFDisplayClock()
        var target: Double?
        await clock.run(in: window) { target = $0; return false }
        // A superseded wait cannot retire the new path or reset its cadence.
        guard !Task.isCancelled, plan == latest, generation == budget.generation,
              !budget.retired, let target else { throw CancellationError() }
        guard !clock.stalled else { retire(); throw CancellationError() }
        refresh(target: target)
    }

    // Latest plan wins. Replacing a plan invalidates an outstanding
    // acquisition. Even a cancelled acquisition must return before another starts.
    enum Phase { case discrete, progress, landing }

    func submit(phase: Phase = .discrete, encode: (Int, MTLTexture, MTLCommandBuffer) throws -> Void,
                completed: @escaping @MainActor (Double, Double, Bool) -> Void,
                presented: @escaping @MainActor (Double) -> Void) async throws -> Submission {
        #if targetEnvironment(simulator)
        // Only the standalone test host builds this path on Simulator.
        // GPU completion cannot confirm that a drawable reached the display.
        throw CocoaError(.featureUnsupported)
        #else
        // A release/cancel seals this interaction until the owner begins
        // the next navigation with invalidate().
        try Task.checkCancellation()
        guard phase == .discrete || !finalRequested else { throw CancellationError() }
        if phase == .landing { finalRequested = true }
        latest += 1
        let plan = latest
        wake()
        let generation = budget.generation
        var attempts = 0
        var needsTick = phase == .progress
        while !Task.isCancelled, plan == latest, !budget.retired, generation == budget.generation, window != nil {
            if needsTick, !acquiring, budget.blocked == nil {
                try await waitForRefresh(plan: plan, generation: generation)
                needsTick = false
                continue
            }
            guard !acquiring, let token = budget.reserve() else {
                needsTick = phase == .progress
                guard waiter == nil else { throw CancellationError() }
                await withTaskCancellationHandler {
                    await withCheckedContinuation { waiter = $0 }
                } onCancel: {
                    Task { @MainActor [weak self] in self?.wake() }
                }
                continue
            }
            defer { budget.cancel(token) }
            let admitted = CACurrentMediaTime()
            acquiring = true
            let lease = await source.next()
            acquiring = false
            wake()
            guard plan == latest, let slot = budget.slot(for: token), !Task.isCancelled, window != nil else { break }
            guard let lease else {
                budget.cancel(token)
                attempts += 1
                guard attempts < 3 else { retire(); break }
                try await waitForRefresh(plan: plan, generation: generation)
                continue
            }
            let acquired = CACurrentMediaTime()
            PDFSurface.sampleDevice(queue.device.currentAllocatedSize)
            guard let command = queue.makeCommandBuffer() else { throw CancellationError() }
            try encode(slot, lease.drawable.texture, command)
            guard !Task.isCancelled, budget.publish(token) else { break }
            let committed = CACurrentMediaTime()
            lease.drawable.addPresentedHandler { [weak self] drawable in
                let time = drawable.presentedTime
                #if PDF_FRAME_TRACE
                let callback = CACurrentMediaTime()
                #endif
                Task { @MainActor in
                    #if PDF_FRAME_TRACE
                    let resumed = CACurrentMediaTime()
                    print("SHOW", admitted, acquired, committed, time)
                    print("CALLBACK", committed, callback, resumed)
                    #endif
                    #if PDF_DIRECT_TEST
                    PDFMetalPresenter.callbacks += 1
                    if !time.isFinite || time < committed { PDFMetalPresenter.discardedCallbacks += 1 }
                    #endif
                    // A terminal callback with zero time signals a skipped drawable.
                    // A missing callback has no such proof and keeps its credit.
                    if !time.isFinite || time < committed {
                        if self?.ended(token, result: .discarded) == true { self?.onDiscard(token.id) }
                        return
                    }
                    guard self?.ended(token, result: .presented(time)) == true else { return }
                    presented(time)
                }
            }
            command.addCompletedHandler { [self] buffer in
                let start = buffer.gpuStartTime, end = buffer.gpuEndTime
                let success = buffer.status == .completed
                #if PDF_FRAME_TRACE
                print("GPU", committed, start, end)
                #endif
                Task { @MainActor in
                    guard budget.completed(token.id) else { return }
                    if !success, ended(token, result: .discarded) { onDiscard(token.id) }
                    if !budget.inUse(token.id) { deadlines.removeValue(forKey: token.id)?.cancel() }
                    wake()
                    completed(start, end, success)
                }
            }
            command.present(lease.drawable)
            command.commit()
            deadlines[token.id] = Task { [weak self] in
                do { try await Task.sleep(for: .seconds(3)) } catch { return }
                self?.retire()
            }
            return Submission(id: token.id, admitted: admitted, acquired: acquired,
                              committed: committed, older: budget.outstanding.count - 1)
        }
        throw CancellationError()
        #endif
    }
}
/// A spread is one drawable, including all its paper tiles and their marks.
/// The scheduler owns the shared pixel buffers. Commands only copy geometry.
@MainActor
final class PDFMetalCanvas {
    struct Patch {
        let surface: PDFSurface
        let source: Rect2D
        let destination: Rect2D
        let overlay: Bool

        init(surface: PDFSurface, source: CGRect, destination: CGRect, overlay: Bool) {
            self.surface = surface
            self.source = layoutRect(source)
            self.destination = layoutRect(destination)
            self.overlay = overlay
        }
    }

    private final class Pipeline {
        let queue: MTLCommandQueue
        let state: MTLRenderPipelineState
        init?() {
            guard let device = PDFSurface.device, let queue = device.makeCommandQueue() else { return nil }
            self.queue = queue
            let source = """
            #include <metal_stdlib>
            using namespace metal;
            struct V { float4 position [[position]]; float2 texel; };
            vertex V pdfVertex(uint i [[vertex_id]], constant float4 *rect [[buffer(0)]]) {
                float2 unit = float2(i & 1, i >> 1);
                return {float4(rect[0].xy + unit * rect[0].zw, 0, 1),
                        rect[1].xy + unit * rect[1].zw};
            }
            fragment float4 pdfPixel(V in [[stage_in]], const device uchar4 *pixels [[buffer(0)]],
                                     constant uint4 &layout [[buffer(1)]]) {
                uint2 p = min(uint2(max(in.texel, float2(0))), layout.xy - 1);
                float4 c = float4(pixels[p.y * layout.z + p.x]) / 255.0;
                if (!layout.w) c.a = 1;
                return c;
            }
            """
            do {
                let library = try device.makeLibrary(source: source, options: nil)
                let descriptor = MTLRenderPipelineDescriptor()
                descriptor.vertexFunction = library.makeFunction(name: "pdfVertex")
                descriptor.fragmentFunction = library.makeFunction(name: "pdfPixel")
                let target = descriptor.colorAttachments[0]!
                target.pixelFormat = .bgra8Unorm
                target.isBlendingEnabled = true
                target.sourceRGBBlendFactor = .one
                target.sourceAlphaBlendFactor = .one
                target.destinationRGBBlendFactor = .oneMinusSourceAlpha
                target.destinationAlphaBlendFactor = .oneMinusSourceAlpha
                state = try device.makeRenderPipelineState(descriptor: descriptor)
            } catch {
                NSLog("PDF Metal pipeline unavailable: %@", String(describing: error))
                return nil
            }
        }
    }

    private static var cachedPipeline: Pipeline?
    private static var pipeline: Pipeline? {
        if cachedPipeline == nil { cachedPipeline = Pipeline() }
        return cachedPipeline
    }
    private let presenter: PDFMetalPresenter
    private let layer: CAMetalLayer
    private var viewportFrame: CGRect?
    private var drawingFrame: CGRect { viewportFrame ?? layer.frame }
    private var refreshTask: Task<Void, Never>?
    let capacity: Int
    private var parked = false
    private weak var originalHost: CALayer?
    private var unitCrop = CGRect(x: 0, y: 0, width: 1, height: 1)
    private var result: CheckedContinuation<Bool, Never>?
    private var retired = false
    private var task: Task<Void, Never>?
    private(set) var reused = false
    private(set) var discarded = false
    private(set) var missedPresentation = false
    private var presentationWatch: Task<Void, Never>?
    private(set) var presentedTime: Double?
    private(set) var presented = false

    init?(window: PDFWindow, host: CALayer, frame: CGRect, scale: CGFloat, clip: CALayer? = nil) {
        guard let pipeline = Self.pipeline else { return nil }
        let frame = clip.map { host.convert($0.bounds, from: $0) } ?? frame
        if clip != nil { viewportFrame = frame }
        let size = CGSize(width: (frame.width * scale).rounded(), height: (frame.height * scale).rounded())
        guard size.width > 0, size.height > 0, size.width <= 16384, size.height <= 16384,
              size.width * size.height <= 16_777_216 else { return nil }
        let drawableCount = 3
        capacity = Int(size.width * size.height) * 4 * drawableCount
        originalHost = host
        #if PDF_DIRECT_TEST
        // A test host owns this backing layer for its entire window lifetime.
        layer = (clip as? CAMetalLayer) ?? CAMetalLayer()
        #else
        layer = CAMetalLayer()
        #endif
        layer.device = pipeline.queue.device
        layer.maximumDrawableCount = drawableCount
        layer.pixelFormat = .bgra8Unorm
        layer.colorspace = CGColorSpace(name: CGColorSpace.sRGB)
        layer.name = "ReaderPDFMetalSpread"
        if layer !== clip { layer.frame = clip?.bounds ?? frame }
        layer.contentsScale = scale
        layer.drawableSize = size
        layer.minificationFilter = .nearest
        layer.magnificationFilter = .nearest
        #if PDF_DIRECT_TEST
        layer.isOpaque = ReaderPDFRenderingTests.direct && clip != nil
        #else
        layer.isOpaque = false
        #endif
        layer.zPosition = 1.5
        presenter = PDFMetalPresenter(layer: layer, window: window, queue: pipeline.queue)
        presenter.onDiscard = { [weak self] _ in
            guard self?.result != nil else { return }
            self?.discarded = true
            self?.missedPresentation = true
            self?.finish(false)
        }
        presenter.onRetire = { [weak self] _ in self?.finish(false) }
        if layer !== clip { (clip ?? host).addSublayer(layer) }
        PDFMemory.update(canvasDelta: 1, capacityDelta: capacity)
    }

    isolated deinit { retire() }

    private func finish(_ success: Bool) {
        guard let continuation = result else { return }
        presentationWatch?.cancel()
        presentationWatch = nil
        result = nil
        presented = success && !retired && layer.superlayer != nil
        continuation.resume(returning: presented)
    }

    // Pixel snapping can move all page tiles together by a fraction of a
    // document point. Preserve the drawable when their relative layout holds.
    static func translation(from old: [CGRect], to new: [CGRect], scale: CGFloat) -> CGPoint? {
        guard old.count == new.count, let a = old.first, let b = new.first,
              scale.isFinite, scale > 0 else { return nil }
        let dx = b.minX - a.minX, dy = b.minY - a.minY
        let epsilon = 0.001 / scale
        for (before, after) in zip(old, new) {
            guard abs(after.minX - before.minX - dx) < epsilon,
                  abs(after.minY - before.minY - dy) < epsilon,
                  abs(after.maxX - before.maxX - dx) < epsilon,
                  abs(after.maxY - before.maxY - dy) < epsilon else { return nil }
        }
        return CGPoint(x: dx, y: dy)
    }

    #if os(macOS)
    // Sparse Metal updates can return a zero timestamp after an idle gap.
    // Reuse the already pinned surfaces twice, never prolong a turn or
    // count these refreshes as presentation evidence for navigation.
    func bridgeIdleGap(_ patches: [Patch], window: PDFWindow,
                       allowed: @escaping @MainActor () -> Bool) {
        guard let frame = viewportFrame, presented else { return }
        refreshTask?.cancel()
        refreshTask = Task { @MainActor [weak self, weak window] in
            for _ in 0..<2 {
                do { try await Task.sleep(for: .milliseconds(333)) } catch { return }
                guard let self, let window, window.occlusionState.contains(.visible),
                      !ProcessInfo.processInfo.isLowPowerModeEnabled, allowed(),
                      presented, !retired, viewportFrame == frame, presenter.idle(in: window) else { return }
                var release: (@MainActor () -> Void)?
                do {
                    _ = try await presenter.submit { _, texture, command in
                        guard allowed(), self.viewportFrame == frame else { throw CancellationError() }
                        try Self.encode(patches, frame: frame, to: texture, command: command)
                        release = PDFMemory.track(patches.map(\.surface))
                    } completed: { _, _, _ in release?() } presented: { _ in }
                } catch {
                    release?()
                    return
                }
            }
        }
    }

    #endif

    #if os(macOS) || PDF_DIRECT_TEST
    // Transfer only an idle, confirmed front. The recovery ticket still pins
    // the old page data, but must redraw it if the new turn is rejected.
    var viewportMounted: Bool { viewportFrame != nil && layer.superlayer != nil }

    func advance(window: PDFWindow, host: CALayer, frame: CGRect, scale: CGFloat, clip: CALayer?) -> Bool {
        let parent = viewportFrame == nil ? host : clip
        guard let parent, presented, !retired, !parked, result == nil, originalHost === host,
              (layer === parent || layer.superlayer === parent), presenter.idle(in: window),
              abs(layer.contentsScale - scale) < 0.000001 else { return false }
        let frame = parent === host ? frame : host.convert(parent.bounds, from: parent)
        let size = CGSize(width: (frame.width * scale).rounded(), height: (frame.height * scale).rounded())
        // Never stretch the previous drawable to a different paper size.
        guard size == layer.drawableSize else { return false }
        refreshTask?.cancel()
        if parent !== host {
            viewportFrame = frame
            if layer !== parent { layer.frame = parent.bounds }
        } else if layer.frame != frame {
            layer.frame = frame
        }
        presentedTime = nil
        presented = false
        reused = true
        task = nil
        return true
    }
    #endif

    // Return to document coordinates before incremental pan/zoom updates.
    private func followDocument() {
        guard let frame = viewportFrame, let host = originalHost, !retired else { return }
        refreshTask?.cancel()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.frame = frame
        host.addSublayer(layer)
        viewportFrame = nil
        CATransaction.commit()
    }

    // A detached canvas can only return to its original host after GPU settlement.
    // Never attach a previous document's pixels to a different host.
    func park() -> Bool {
        guard viewportFrame == nil, presented, !retired, result == nil, layer.superlayer != nil else { return false }
        parked = true
        PDFMemory.update(parkedDelta: 1)
        layer.removeFromSuperlayer()
        layer.contents = nil
        presentedTime = nil
        presented = false
        task = nil
        return true
    }

    func reuse(window: PDFWindow, host: CALayer, frame: CGRect, scale: CGFloat) -> Bool {
        guard parked, !retired, !presented, layer.superlayer == nil, originalHost === host,
              presenter.idle(in: window), layer.contentsScale == scale,
              layer.drawableSize == CGSize(width: (frame.width * scale).rounded(),
                                           height: (frame.height * scale).rounded()) else { return false }
        parked = false
        reused = true
        PDFMemory.update(parkedDelta: -1)
        presenter.invalidate()
        layer.frame = frame
        host.addSublayer(layer)
        return true
    }

    static func mapped(_ rect: CGRect, from source: CGRect, to target: CGRect) -> CGRect {
        guard !source.isEmpty, !target.isEmpty else { return .zero }
        let x = target.width / source.width, y = target.height / source.height
        return CGRect(x: target.minX + (rect.minX - source.minX) * x,
                      y: target.minY + (rect.minY - source.minY) * y,
                      width: rect.width * x, height: rect.height * y)
    }

    func recordCrop(in extent: CGRect) {
        unitCrop = Self.mapped(drawingFrame, from: extent, to: CGRect(x: 0, y: 0, width: 1, height: 1))
    }

    func covers(_ rect: CGRect) -> Bool {
        rect.isEmpty || drawingFrame.insetBy(dx: -0.001, dy: -0.001).contains(rect)
    }

    func resize(to extent: CGRect) {
        followDocument()
        let frame = Self.mapped(unitCrop, from: CGRect(x: 0, y: 0, width: 1, height: 1), to: extent)
        guard presented, !retired, !frame.isEmpty else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.frame = frame
        CATransaction.commit()
    }

    func follow(from old: [CGRect], to new: [CGRect], host: CALayer?) -> Bool {
        guard presented, !retired, let host, originalHost === host,
              let delta = Self.translation(from: old, to: new, scale: layer.contentsScale) else { return false }
        if viewportFrame != nil, delta == .zero, let clip = host.superlayer,
           layer.superlayer === clip,
           let offset = Self.translation(from: [layer.frame], to: [clip.bounds], scale: layer.contentsScale),
           max(abs(offset.x), abs(offset.y)) * layer.contentsScale < 0.001 { return true }
        followDocument()
        guard layer.superlayer === host else { return false }
        if delta != .zero {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            layer.position = CGPoint(x: layer.position.x + delta.x, y: layer.position.y + delta.y)
            CATransaction.commit()
        }
        return true
    }

    func retire() {
        guard !retired else { return }
        retired = true
        PDFMemory.update(canvasDelta: -1, parkedDelta: parked ? -1 : 0, capacityDelta: -capacity)
        task?.cancel()
        refreshTask?.cancel()
        #if PDF_DIRECT_TEST
        if !ReaderPDFRenderingTests.rootMetal || viewportFrame == nil { layer.removeFromSuperlayer() }
        #else
        layer.removeFromSuperlayer()
        #endif
        presenter.retire()
        finish(false)
    }

    #if os(macOS)
    func retryDiscard(in window: PDFWindow) -> Bool {
        guard discarded, !retired, result == nil, layer.superlayer != nil,
              presenter.idle(in: window) else { return false }
        discarded = false
        missedPresentation = false
        return true
    }
    #endif

    func display(_ patches: [Patch], release: @escaping @MainActor () -> Void) async -> Bool {
        await withCheckedContinuation { continuation in
            result = continuation
            task = Task { @MainActor [weak self] in
                guard let self, !retired else { release(); return }
                var endInputs: (@MainActor () -> Void)?
                do {
                    _ = try await presenter.submit { _, texture, command in
                        try Self.encode(patches, frame: self.drawingFrame, to: texture, command: command)
                        endInputs = PDFMemory.track(patches.map(\.surface))
                    } completed: { [weak self] _, _, success in
                        endInputs?()
                        release()
                        guard let self, result != nil else { return }
                        guard success else { finish(false); return }
                        // A completed command may never receive a presentation
                        // callback on a reattached layer. Retire the whole candidate
                        // without recycling its outstanding presentation credit.
                        presentationWatch = Task { @MainActor [weak self] in
                            do { try await Task.sleep(for: .milliseconds(100)) } catch { return }
                            guard let self, self.result != nil else { return }
                            self.missedPresentation = true
                            self.retire()
                        }
                    } presented: { [weak self] time in
                        self?.presentedTime = time
                        self?.finish(true)
                    }
                } catch {
                    endInputs?()
                    release()
                    finish(false)
                }
            }
        }
    }

    static func encode(_ patches: [Patch], frame: CGRect, to texture: MTLTexture, command: MTLCommandBuffer) throws {
        guard let pipeline, !frame.isEmpty else { throw CancellationError() }
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = texture
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 0)
        #if PDF_DIRECT_TEST
        if ReaderPDFRenderingTests.direct {
            pass.colorAttachments[0].clearColor = MTLClearColorMake(0.08, 0.08, 0.08, 1)
        }
        #endif
        pass.colorAttachments[0].storeAction = .store
        guard let encoder = command.makeRenderCommandEncoder(descriptor: pass) else { throw CancellationError() }
        defer { encoder.endEncoding() }
        encoder.setRenderPipelineState(pipeline.state)
        for patch in patches {
            let pixels = patch.surface.buffer
            let image = patch.surface
            let rect = patch.destination
            let crop = patch.source
            let geometry = [
                Float((rect.origin.x - frame.minX) * 2 / frame.width - 1),
                Float(1 - (rect.origin.y - frame.minY) * 2 / frame.height),
                Float(rect.size.width * 2 / frame.width), Float(-rect.size.height * 2 / frame.height),
                Float(crop.origin.x), Float(crop.origin.y), Float(crop.size.width), Float(crop.size.height)
            ]
            geometry.withUnsafeBytes { encoder.setVertexBytes($0.baseAddress!, length: $0.count, index: 0) }
            var layout = SIMD4<UInt32>(UInt32(image.width), UInt32(image.height),
                                       UInt32(image.bytesPerRow / 4), patch.overlay ? 1 : 0)
            encoder.setFragmentBuffer(pixels, offset: 0, index: 0)
            encoder.setFragmentBytes(&layout, length: MemoryLayout.size(ofValue: layout), index: 1)
            encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
        }
    }
}
#endif
