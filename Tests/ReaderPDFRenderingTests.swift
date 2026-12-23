import PDFKit
import QuartzCore
#if os(iOS)
import UIKit
#endif

/// See docs/PDFRenderingImplementation.md for the standalone test commands.
#if os(macOS)
private final class MetalBenchmarkHost: NSView {
    override func makeBackingLayer() -> CALayer { CAMetalLayer() }
    override var isFlipped: Bool { true }
}

private final class BenchmarkWindow: NSWindow {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect {
        styleMask.contains(.titled) ? super.constrainFrameRect(frameRect, to: screen) : frameRect
    }
}

@main
private struct ReaderPDFDisplayRunner {
    @MainActor
    static func main() {
        let application = NSApplication.shared
        application.setActivationPolicy(ReaderPDFRenderingTests.requiresForeground ? .regular : .accessory)
        Task { @MainActor in
            do {
                try await ReaderPDFRenderingTests.main()
                exit(EXIT_SUCCESS)
            } catch {
                print("PDF rendering test failed", error)
                exit(EXIT_FAILURE)
            }
        }
        application.run()
        exit(EXIT_FAILURE)
    }
}
#endif
struct ReaderPDFRenderingTests {
    static let requiresForeground = CommandLine.arguments.contains("--acceptance") || CommandLine.arguments.contains("--takeover")
    static let rootMetal = CommandLine.arguments.contains("--metal-root")
    static let direct = rootMetal || CommandLine.arguments.contains("--direct")

    private static func requireWindow(_ condition: Bool, _ message: String = "Window check failed",
                                      line: Int = #line) throws {
        guard condition else {
            print("ReaderPDFRenderingTests line", line, message)
            throw CancellationError()
        }
    }

    #if PDF_RENDER_WINDOW && os(macOS)
    @MainActor
    private static func isBuiltin(_ screen: NSScreen) -> Bool {
        guard let id = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? UInt32 else { return false }
        return CGDisplayIsBuiltin(id) != 0
    }

    @MainActor
    private static func selectBenchmarkScreen(_ window: NSWindow) throws {
        guard CommandLine.arguments.contains("--builtin") else { return }
        guard let screen = NSScreen.screens.first(where: { isBuiltin($0) }) else { throw CancellationError() }
        window.setFrameOrigin(CGPoint(x: screen.visibleFrame.midX - window.frame.width / 2,
                                      y: screen.visibleFrame.midY - window.frame.height / 2))
        guard window.screen === screen else { throw CancellationError() }
        print("Built-in", screen.localizedName, screen.maximumFramesPerSecond)
    }

    // Exercise real PDFViews and the process-wide budget without synthesizing
    // keyboard events. This measures residency, not scanout or drag quality.
    @MainActor
    static func checkThreeWindows(_ url: URL) async throws {
        _ = NSApplication.shared
        var windows: [NSWindow] = []
        var readers: [ReaderPDFPageBuffer] = []
        defer {
            readers.forEach { $0.reset() }
            windows.forEach { $0.close() }
        }
        for index in 0..<3 {
            guard let document = PDFDocument(url: url), document.pageCount >= 103,
                  let first = document.page(at: 0) else { throw CocoaError(.fileReadCorruptFile) }
            let window = NSWindow(contentRect: CGRect(x: index * 24, y: 0, width: 1660, height: 1050),
                                  styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            windows.append(window)
            let view = PDFView(frame: window.contentView!.bounds)
            window.contentView = view
            view.document = document
            view.displayMode = .singlePageContinuous
            view.autoScales = false
            view.scaleFactor = 2.82
            window.orderFrontRegardless()
            view.layoutSubtreeIfNeeded()
            view.go(to: first)
            let buffer = ReaderPDFPageBuffer()
            readers.append(buffer)
            guard await buffer.presentOpening(first, in: view, viewport: nil) else { throw CancellationError() }
        }
        let reader = readers[2]
        let view = windows[2].contentView as! PDFView
        var baseline = reader.metrics
        var metalFrames = 0
        for index in 1...102 {
            if index == 3 { baseline = reader.metrics }
            let page = view.document!.page(at: index)!
            let before = reader.metrics
            reader.request(page, in: view, viewport: nil) {
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                defer { CATransaction.commit() }
                view.go(to: page)
                view.layoutSubtreeIfNeeded()
                reader.present(page, in: view, viewport: nil)
            }
            let deadline = ContinuousClock.now + .seconds(5)
            while reader.defersPosition && ContinuousClock.now < deadline { await Task.yield() }
            guard !reader.defersPosition, view.visiblePages.contains(page),
                  reader.metrics.total == before.total + 1,
                  reader.metrics.failures == before.failures, reader.metrics.mandatory == before.mandatory
            else { print("Unconfirmed window request", index, reader.metrics, view.visiblePages.map { view.document!.index(for: $0) }); throw CancellationError() }
            if index >= 3 {
                let layers = view.documentView?.layer?.sublayers ?? []
                let tiles = reader.mountedTiles
                guard tiles.count > 1, tiles.allSatisfy({ $0.image != nil }),
                      !layers.contains(where: { $0.name == "ReaderPDFBufferedPage" }) else { throw CancellationError() }
                if layers.contains(where: { $0.name == "ReaderPDFMetalSpread" && !$0.isHidden }) { metalFrames += 1 }
            }
            if index < 102 { try await Task.sleep(for: .milliseconds(200)) }
        }
        let hits = reader.metrics.hits - baseline.hits
        print("Three windows at 282%, warm pre-render hits", hits, "of 100")
        print("Confirmed Metal frames", metalFrames, "of 100")
        print("Three-window foreground canvas reuses", reader.reusedCanvases)
        try requireWindow(reader.reusedCanvases > 0)
        if metalFrames != 100 { throw CancellationError() }
        guard hits >= 90 else { throw CancellationError() }
    }
    #endif

    private static func checkPresentationBudget() {
        typealias Budget = ReaderPDFPresentationBudget
        var budget = Budget()
        func publish() -> Budget.Reservation {
            let token = budget.reserve()!
            precondition(budget.blocked == .acquiring && budget.slot(for: token) != nil)
            precondition(budget.publish(token))
            return token
        }
        let a = publish(), b = publish()
        precondition(budget.completed(a.id) && !budget.completed(a.id))
        precondition(budget.completed(b.id) && budget.blocked == .presentation)
        precondition(!budget.end(a.id, .unobserved) && !budget.end(a.id, .presented(0)))
        precondition(budget.reserve() == nil && budget.end(b.id, .discarded))
        precondition(!budget.end(b.id, .presented(2)))
        let c = publish()
        budget.invalidate()
        precondition(budget.blocked == .presentation && budget.end(a.id, .presented(1)))
        precondition(c.generation != budget.generation && budget.end(c.id, .presented(2)))
        for _ in 0..<2 {
            let frame = publish()
            precondition(budget.end(frame.id, .presented(3)))
        }
        precondition(budget.blocked == .gpu && budget.completed(c.id))
        let stale = budget.reserve()!
        budget.invalidate(screenChanged: true)
        let replacement = budget.reserve()!
        budget.cancel(stale)
        precondition(!budget.publish(stale) && budget.publish(replacement))
        budget.retire()
        precondition(budget.outstanding.isEmpty && budget.blocked == .retired)
        precondition(!budget.end(replacement.id, .presented(4)) && budget.completed(replacement.id))

        budget = Budget()
        let approved = 0.007...0.010
        for i in 0...60 { budget.observe(1 + Double(i) / 120) }
        precondition(budget.limit == 2)
        for i in 0..<60 { budget.observe(2 + Double(i) / 120, approvedPeriod: approved) }
        precondition(budget.limit == 2)
        budget.observe(2.5, approvedPeriod: approved)
        precondition(budget.limit == 3)
        let first = publish(), second = publish(), third = publish()
        for i in 1...30 { budget.observe(2.5 + Double(i) / 60, approvedPeriod: approved) }
        precondition(budget.limit == 2 && budget.outstanding.count == 3)
        precondition(budget.completed(first.id) && budget.end(first.id, .presented(4)))
        precondition(budget.reserve() == nil && budget.end(second.id, .discarded))
        let pending = budget.reserve()!
        budget.cancel(pending)
        precondition(budget.blocked == nil && !budget.publish(pending))
        precondition(budget.end(third.id, .presented(5)))
        budget = Budget(experimentalLimit: 3)
        _ = publish()
        _ = publish()
        let revoked = budget.reserve()!
        budget.resetCadence()
        precondition(budget.reservation == nil && !budget.publish(revoked))
        precondition(Budget(pool: 2, experimentalLimit: 3).limit == 2)
        print("PDF presentation budget, reordered callbacks, stale leases, retirement and cadence passed.")
    }

    @MainActor
    static func main() async throws {
        #if PDF_RENDER_WINDOW || os(iOS)
        let arguments = CommandLine.arguments
        if direct && !(arguments.contains("--fullscreen") && arguments.contains("--acceptance")) {
            throw CocoaError(.fileReadInvalidFileName)
        }
        if arguments.contains("--markup-audit") {
            let observe = CommandLine.arguments.contains("--hold-first") || CommandLine.arguments.contains("--hold-six")
            #if os(iOS)
            let application = UIApplication.shared
            let wasDisabled = application.isIdleTimerDisabled
            application.isIdleTimerDisabled = true
            defer { application.isIdleTimerDisabled = wasDisabled }
            let files = ["plain", "marked"].map { FileManager.default.temporaryDirectory.appendingPathComponent("audit-\($0).pdf") }
            defer { for file in files { try? FileManager.default.removeItem(at: file) } }
            #else
            let flags = ["--scroll-audit", "--uncapped", "--acceptance", "--paced", "--builtin", "--fullscreen", "--direct", "--metal-root"]
            let count = 2 + (observe ? 1 : 0) + arguments.filter { flags.contains($0) }.count
            let paths = arguments.dropFirst(count)
            guard paths.count == 2 || (paths.count == 1 && arguments.contains("--acceptance") && !observe)
            else { throw CocoaError(.fileReadInvalidFileName) }
            let files = paths.map { URL(fileURLWithPath: $0) }
            #endif
            for (index, file) in files.enumerated() {
                #if PDF_DIRECT_TEST
                if arguments.contains("--scroll-audit") {
                    try await scrollAudit(file)
                    continue
                }
                #endif
                if index == 0 && observe { continue }
                if CommandLine.arguments.contains("--acceptance") {
                    try await benchmark(file, paced: CommandLine.arguments.contains("--paced"))
                } else {
                    try await auditMarkup(file, annotated: index == 1)
                }
            }
            return
        }
        #endif
        checkPresentationBudget()
        let source = CGRect(x: -100, y: 40, width: 8000, height: 4000)
        let crop = CGRect(x: 1900, y: 1040, width: 2000, height: 1000)
        let zoom = CGRect(x: 50, y: -20, width: 4000, height: 2000)
        let scaled = ReaderPDFMetalCanvas.mapped(crop, from: source, to: zoom)
        try requireWindow(scaled == CGRect(x: 1050, y: 480, width: 1000, height: 500))
        try requireWindow(ReaderPDFMetalCanvas.mapped(scaled, from: zoom, to: source) == crop)
        #if !targetEnvironment(simulator)
        try await ReaderPDFMetalTests.checkCanvas()
        #endif
        #if PDF_RENDER_WINDOW && os(macOS)
        if CommandLine.arguments.dropFirst().first == "--takeover" {
            #if PDF_FRAME_TRACE
            guard CommandLine.arguments.count >= 3 else { throw CocoaError(.fileReadInvalidFileName) }
            try await benchmark(URL(fileURLWithPath: CommandLine.arguments[2]), paced: false)
            return
            #else
            try requireWindow(false, "--takeover requires PDF_FRAME_TRACE=1")
            #endif
        }
        if CommandLine.arguments.dropFirst().first == "--three-windows", CommandLine.arguments.count >= 3 {
            try await checkThreeWindows(URL(fileURLWithPath: CommandLine.arguments[2]))
            return
        }
        if let option = CommandLine.arguments.dropFirst().first, ["--benchmark", "--paced"].contains(option) {
            precondition(CommandLine.arguments.count == 3, "Expected --benchmark fixture.pdf")
            try await benchmark(URL(fileURLWithPath: CommandLine.arguments[2]), paced: option == "--paced")
            return
        }
        #endif
        // Command-line overrides apply even to named suites. Exercise the
        // decision table independently and check the running backend below.
        guard ReaderPDFSurface.metalEnabled else { throw CocoaError(.featureUnsupported) }
        checkMetrics()
        let viewport = CGSize(width: 820, height: 680)
        let zoomed = CGSize(width: 1600, height: 1200)
        func accepts(_ visible: Int, _ total: Int, _ mode: ReaderPDFFitMode?, _ extent: CGSize) -> Bool {
            ReaderPDFPageBuffer.acceptsSpread(visible: visible, total: total, mode: mode,
                                               extent: extent, viewport: viewport)
        }
        precondition(!accepts(1, 2, .page, viewport) && !accepts(1, 2, .page, zoomed))
        precondition(accepts(2, 2, .page, viewport) && accepts(1, 1, .page, viewport))
        precondition(accepts(1, 2, .width, zoomed) && accepts(1, 2, nil, zoomed))
        precondition(!accepts(0, 2, nil, zoomed))
        var limiter = ReaderPDFPageBuffer.ScrollLimiter()
        precondition(limiter.travel(100, height: 1200, speed: 2, at: 0) == 20)
        precondition(limiter.travel(100, height: 1200, speed: 2, at: 0) == 0)
        precondition(limiter.travel(-4, height: 1200, speed: 2, at: 0.01) == -4)
        precondition(limiter.travel(-100, height: 1200, speed: 1, at: 2) == -10)
        var slow = ReaderPDFPageBuffer.ScrollLimiter()
        for tick in 0...60 {
            let time = Double(tick) / 60
            slow.frame(at: time, peak: 120)
            _ = slow.travel(100, height: 1200, speed: 2, at: time)
        }
        var recovered: CGFloat = 0
        for tick in 1...240 {
            let time = 1 + Double(tick) / 120
            slow.frame(at: time, peak: 120)
            recovered = slow.travel(100, height: 1200, speed: 2, at: time)
            if tick == 1 { precondition(abs(recovered - 16) < 0.001) }
            if tick == 60 { precondition(abs(recovered - 17) < 0.001) }
        }
        precondition(abs(recovered - 20) < 0.001)
        var forecast = ReaderPDFPageBuffer.ScrollForecast()
        forecast.sample(position: 0, time: 0)
        forecast.sample(position: 0.01, time: 0.01)
        precondition(forecast.forward && forecast.depth == 1)
        forecast.sample(position: 0.09, time: 0.02)
        forecast.sample(position: 0.17, time: 0.03)
        forecast.sample(position: 0.25, time: 0.04)
        precondition(forecast.depth == 2)
        forecast.record(0.42)
        precondition(forecast.depth == 3)
        forecast.entered(ready: true)
        precondition(forecast.ceiling > 2)
        forecast.entered(ready: false)
        precondition(forecast.ceiling < 2)
        precondition(forecast.limit(rows: 1, spare: 0) < forecast.limit(rows: 1, spare: 1))
        forecast.sample(position: 0.24, time: 0.05)
        precondition(!forecast.forward && forecast.depth == 1)
        forecast.sample(position: 0.24, time: 0.5)
        precondition(forecast.depth == 0)
        forecast.sample(position: 20, time: 0.51)
        precondition(forecast.depth == 0)
        let depth = ReaderPDFPageBuffer.predictionDepth(intervals:durations:)
        precondition(depth([], []) == 1 && depth([1, 1, 1], []) == 1)
        precondition(depth([0.13, 0.14, 0.12], []) == 2)
        #if os(macOS)
        precondition(depth([0.2, 0.2], []) == 2)
        precondition(depth(Array(repeating: 1, count: 20) + [0.2, 0.2, 0.2], []) == 2)
        let leaf = CGSize(width: 1700, height: 2400)
        for (height, expected) in [(1300, 768), (1800, 1024), (1940, 1024)] {
            let viewport = CGSize(width: 1700, height: CGFloat(height))
            let edge = ReaderPDFPageBuffer.tileEdge(size: leaf, viewport: viewport)
            precondition(edge == expected)
            let area = CGRect(origin: .zero, size: viewport).insetBy(dx: -128, dy: -128)
            let original = ReaderPDFRaster.tiles(size: leaf, visible: area)
            let larger = ReaderPDFRaster.tiles(size: leaf, visible: area, edge: edge)
            precondition(larger.count < original.count)
            precondition(larger.reduce(CGRect.null) { $0.union($1.0) } == original.reduce(CGRect.null) { $0.union($1.0) })
        }
        precondition(ReaderPDFPageBuffer.tileEdge(size: leaf, viewport: CGSize(width: 900, height: 1300)) == 512)
        #endif
        precondition(depth([0.1, 0.1, 0.1], Array(repeating: 0.5, count: 5)) == 3)
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".pdf")
        defer { try? FileManager.default.removeItem(at: url) }
        var rect = CGRect(x: 0, y: 0, width: 1024, height: 512)
        let context = CGContext(url as CFURL, mediaBox: &rect, nil)!
        context.beginPDFPage(nil)
        context.fill(CGRect(x: 500, y: 300, width: 32, height: 60))
        context.endPDFPage()
        for _ in 1..<8 {
            context.beginPDFPage(nil)
            context.fill(CGRect(x: 30, y: 70, width: 80, height: 100))
            context.endPDFPage()
        }
        context.closePDF()
        let document = PDFDocument(url: url)!
        let owner = UUID()
        let other = UUID()
        let scheduler = ReaderPDFRenderScheduler(limit: (2112 + 2112) * 512, concurrency: 2)
        let session = scheduler.open(document, owner: owner)
        precondition(scheduler.open(document, owner: other) == session)
        let separate = scheduler.open(PDFDocument(url: url)!, owner: other)
        precondition(separate != session)
        scheduler.close(separate, owner: other)
        let managed = ReaderPDFRenderIdentity(url: url.standardizedFileURL, generation: "a:1", revision: nil, fingerprint: "a")
        let secondDocument = PDFDocument(url: url)!
        let shared = scheduler.open(document, owner: owner, verified: managed)
        precondition(shared != session && scheduler.open(secondDocument, owner: other, verified: managed) == shared)
        for isolated in [
            ReaderPDFRenderIdentity(url: managed.url, generation: "a:2", revision: nil, fingerprint: "a"),
            ReaderPDFRenderIdentity(url: managed.url, generation: "a:1", revision: "r", fingerprint: "b"),
            ReaderPDFRenderIdentity(url: managed.url, generation: "a:1", revision: nil, fingerprint: "b")
        ] {
            let distinct = scheduler.open(secondDocument, owner: other, verified: isolated)
            precondition(distinct != shared)
            scheduler.close(distinct, owner: other)
        }
        scheduler.close(shared, owner: owner)
        scheduler.close(shared, owner: other)
        let scratch = ReaderPDFRenderScheduler(limit: 128, concurrency: 1)
        let overflow = scratch.recordOverlay(maximum: 256) { capacity in
            precondition(capacity == 128 && scratch.used == 128)
            return Data(count: 129)
        }
        precondition(overflow == nil && scratch.used == 0 && scratch.peak == 128)
        let trace = ReaderPDFNavigationTrace(.opening)
        trace.finish(.confirmed)
        trace.finish(.cancelled)
        precondition(trace.outcome == .confirmed)
        print("Verified PDF sharing, generation isolation, scratch accounting and terminal traces passed.")
        let tiles = ReaderPDFRaster.tiles(size: rect.size, visible: rect)
        precondition(tiles.count == 2 && tiles[0].0.maxX == tiles[1].0.minX)
        precondition(tiles[0].1.maxX == 514 && tiles[1].1.minX == 510)
        precondition(ReaderPDFRaster.tiles(size: rect.size, visible: tiles[0].0).count == 1)
        precondition(ReaderPDFRaster.tiles(size: rect.size, visible: .null).isEmpty)
        func key(_ i: Int, edge: Int = 512, bleed: Int = 2, page: Int = 0) -> ReaderPDFRaster {
            ReaderPDFRaster(session: session, index: page, box: Int(CGPDFBox.mediaBox.rawValue),
                            bounds: rect, rotation: 0, size: rect.size, region: tiles[i].0, sample: tiles[i].1,
                            tileSize: edge, bleed: bleed)
        }
        let left = key(0), right = key(1)
        let wide = CGSize(width: 2300, height: 512)
        let row = ReaderPDFRaster.tiles(size: wide, visible: CGRect(origin: .zero, size: wide)).map {
            ReaderPDFRaster(session: session, index: 0, box: left.box, bounds: rect, rotation: 0,
                            size: wide, region: $0.0, sample: $0.1, tileSize: 512, bleed: 2)
        }
        let start = Array(row[1...2]), end = Array(row[2...3])
        precondition(ReaderPDFRaster.leadingEdge(from: start, to: end) == [row[4]])
        precondition(ReaderPDFRaster.leadingEdge(from: end, to: start) == [row[0]])
        precondition(ReaderPDFRaster.leadingEdge(from: start, to: start).isEmpty)
        precondition(ReaderPDFRaster.leadingEdge(from: start, to: [row[4]]).isEmpty)
        precondition(ReaderPDFRaster.leadingEdge(from: end, to: Array(row[3...4])).isEmpty)
        let longSize = CGSize(width: 8192, height: 512)
        let strip = ReaderPDFRaster.tiles(size: longSize, visible: CGRect(origin: .zero, size: longSize)).map {
            ReaderPDFRaster(session: session, index: 0, box: left.box, bounds: rect, rotation: 0,
                            size: longSize, region: $0.0, sample: $0.1, tileSize: 512, bleed: 2)
        }
        var history = ReaderPDFPanHistory()
        for i in 0..<5 {
            let previous = Array(strip[i...i+1]), now = Array(strip[i+1...i+2])
            let depth = history.depth(from: previous, to: now, at: Double(i) * 0.01, missLatency: 0.05)
            precondition(depth == (i < 4 ? 1 : 3))
            precondition(ReaderPDFRaster.leadingEdge(from: previous, to: now, depth: depth) == Array(strip[i+3...i+2+depth]))
        }
        precondition(history.depth(from: Array(strip[5...6]), to: Array(strip[4...5]), at: 0.05, missLatency: 0.05) == 1)
        precondition(Set([left, key(0, edge: 256), key(0, bleed: 1)]).count == 3)
        precondition(scheduler.limit == left.bytes + right.bytes)
        func ready(_ ticket: UUID) async -> Bool {
            await withCheckedContinuation { c in scheduler.whenReady(ticket) { c.resume(returning: $0) } }
        }
        let a = scheduler.reserve([left], url: url, owner: owner, speculative: true)!
        let b = scheduler.reserve([left, right], url: url, owner: other)!
        scheduler.release(a)
        scheduler.release(a)
        scheduler.close(session, owner: owner)
        precondition(scheduler.open(document, owner: owner) == session)
        precondition(scheduler.used == scheduler.limit)
        precondition(scheduler.reserve([left, right], url: url, owner: owner, extra: 1) == nil)
        let result = await ready(b)
        precondition(result && scheduler.draws == 2)
        for tile in [left, right] {
            let image = scheduler.image(tile)!
            precondition(image.bytesPerRow * image.height == tile.bytes)
            let data = image.dataProvider!.data!
            let raw = CFDataGetBytePtr(data)!
            let x = Int(tile.region.minX == 0 ? 511 : 512 - tile.sample.minX)
            precondition(raw[180 * image.bytesPerRow + x * 4] < 50)
            precondition(raw[380 * image.bytesPerRow + x * 4] > 200)
        }
        try await ReaderPDFMetalTests.run([scheduler.image(left)!, scheduler.image(right)!], fixtureURL: url)
        scheduler.trim()
        precondition(scheduler.contains([left, right]))
        scheduler.retain([left], session: session, owner: owner)
        scheduler.retain([right], session: session, owner: other)
        scheduler.release(b)
        scheduler.retain([], session: session, owner: owner)
        precondition(scheduler.used == right.bytes && scheduler.contains([right]))
        scheduler.retain([], session: session, owner: other)
        precondition(scheduler.used == 0 && scheduler.peak <= scheduler.limit)
        // One worker draws a prediction for the other viewport. The second
        // prediction is queued, so a visible request can reclaim just that slot.
        let running = scheduler.reserve([left], url: url, owner: other, speculative: true)!
        let queued = scheduler.reserve([key(1, page: 3)], url: url, owner: owner, speculative: true)!
        let visible = scheduler.reserve([right], url: url, owner: owner)!
        precondition(!scheduler.isActive(queued) && scheduler.isActive(running))
        precondition(scheduler.used == scheduler.limit)
        let promoted = scheduler.reserve([left], url: url, owner: other)!
        let rightReady = await ready(visible)
        let leftReady = await ready(promoted)
        precondition(leftReady && rightReady && scheduler.draws == 4)
        scheduler.release(promoted)
        scheduler.release(visible)
        scheduler.trim()
        precondition(scheduler.used == 0)
        let missing = scheduler.reserve([key(0, page: 9)], url: url, owner: owner)!
        let failed = await ready(missing)
        precondition(!failed && scheduler.used == 0)
        let c = scheduler.reserve([left, right], url: url, owner: owner)!
        var cancelled = 0
        scheduler.whenReady(c) { if !$0 { cancelled += 1 } }
        scheduler.close(session, owner: other)
        scheduler.close(session, owner: owner)
        precondition(cancelled == 1 && !scheduler.isActive(c))
        let deadline = ContinuousClock.now + .seconds(5)
        while scheduler.used > 0 && ContinuousClock.now < deadline { await Task.yield() }
        precondition(scheduler.used == 0)
        print("PDF tiles, seam pixels, shared subscriptions, memory pressure, failure and close passed.")
        try await scheduling(document: document, url: url)
        await stress(document: document, url: url)
        #if !targetEnvironment(simulator)
        try await saturateBudget(url)
        #endif
        #if PDF_RENDER_WINDOW && os(macOS)
        try await windowCheck(document)
        try await windowCompetition(document, url: url)
        #elseif targetEnvironment(simulator)
        print("SKIP device presentation checks: Simulator does not report drawable presentation")
        #elseif os(iOS)
        try await deviceCheck(document)
        #endif
    }

    static func checkMetrics() {
        var stats = ReaderPDFRenderMetrics()
        for _ in 0..<20 {
            let id = stats.begin(mandatory: true, ready: false)
            stats.finish(id, .native)
        }
        precondition(stats.hitRate == nil && stats.readyRate == nil && stats.overallRate == 0)
        for i in 0..<80 {
            let id = stats.begin(mandatory: false, ready: i < 76)
            stats.finish(id, (72..<76).contains(i) ? .failed : .buffered)
            stats.finish(id, .failed)
        }
        let obsolete = stats.begin(mandatory: false, ready: true)
        let latest = stats.begin(mandatory: false, ready: true)
        stats.finish(obsolete, .buffered)
        stats.finish(latest, .cancelled)
        precondition(stats.total == 100 && stats.cancelled == 2 && stats.failures == 4)
        precondition(stats.readyRate == 0.95 && stats.hitRate == 0.9 && stats.overallRate == 0.72)
    }

    @MainActor
    static func quotas(document: PDFDocument, url: URL) async throws {
        let scheduler = ReaderPDFRenderScheduler(limit: 6 << 20, concurrency: 1)
        let owner = UUID()
        let session = scheduler.open(document, owner: owner)
        let box = CGRect(x: 0, y: 0, width: 1024, height: 512)
        func page(_ i: Int) -> ReaderPDFRaster {
            .init(session: session, index: i, box: Int(CGPDFBox.mediaBox.rawValue),
                  bounds: box, rotation: 0, size: box.size, region: box, sample: box, tileSize: 0, bleed: 0)
        }
        // Three pages of capacity split 2:1:0. Background predictions
        // cannot take a page. A visible subscription can promote shared work.
        let other = UUID(), hidden = UUID()
        precondition(scheduler.open(document, owner: other) == session)
        precondition(scheduler.open(document, owner: hidden) == session)
        scheduler.trackViewport(owner) { 2 }
        scheduler.trackViewport(other) { 1 }
        scheduler.trackViewport(hidden) { 0 }
        precondition(scheduler.reserve([page(0)], url: url, owner: hidden, speculative: true) == nil)
        precondition(scheduler.reserve([page(0), page(1)], url: url, owner: other, speculative: true) == nil)
        let prediction = scheduler.reserve([page(0), page(1)], url: url, owner: owner, speculative: true)!
        let neighbor = scheduler.reserve([page(2)], url: url, owner: other, speculative: true)!
        let shared = scheduler.reserve([page(0)], url: url, owner: other)!
        precondition(scheduler.used == scheduler.limit)
        try await scheduler.waitForForeground()
        scheduler.release(shared)
        scheduler.release(prediction)
        scheduler.release(neighbor)
        scheduler.trim()
        let timeout = ContinuousClock.now + .seconds(5)
        while scheduler.used > 0 && ContinuousClock.now < timeout { await Task.yield() }
        let foreground = scheduler.reserve([page(0)], url: url, owner: other)!
        precondition(scheduler.reserve([page(1)], url: url, owner: owner, speculative: true) == nil)
        try await scheduler.waitForForeground()
        // Three visible windows leave two pages free. The active window's
        // half-share cannot hold the next spread. Only that spread may borrow.
        scheduler.trackViewport(hidden) { 1 }
        let pair = [page(1), page(2)]
        precondition(scheduler.reserve(pair, url: url, owner: owner, speculative: true) == nil)
        precondition(scheduler.reserve(pair, url: url, owner: other, speculative: true, adjacent: true) == nil)
        let borrowed = scheduler.reserve(pair, url: url, owner: owner, speculative: true, adjacent: true)!
        precondition(scheduler.used == scheduler.limit && scheduler.image(page(0)) != nil)
        precondition(scheduler.reserve([page(3)], url: url, owner: owner, speculative: true, adjacent: true) == nil)
        scheduler.release(borrowed)
        scheduler.trim()
        let settled = ContinuousClock.now + .seconds(5)
        while scheduler.used > page(0).bytes && ContinuousClock.now < settled { await Task.yield() }
        precondition(scheduler.used == page(0).bytes)
        // During a key-window transition all three visible windows may have
        // equal weight. The next group still has to fit as one reservation.
        scheduler.trackViewport(owner) { 1 }
        precondition(scheduler.reserve(pair, url: url, owner: owner, speculative: true) == nil)
        let tied = scheduler.reserve(pair, url: url, owner: owner, speculative: true, adjacent: true)!
        precondition(scheduler.used == scheduler.limit && scheduler.image(page(0)) != nil)
        scheduler.release(tied)
        scheduler.trim()
        let tieDeadline = ContinuousClock.now + .seconds(5)
        while scheduler.used > page(0).bytes && ContinuousClock.now < tieDeadline { await Task.yield() }
        precondition(scheduler.used == page(0).bytes)
        scheduler.trackViewport(owner) { 2 }
        let resumed = scheduler.reserve([page(1)], url: url, owner: owner, speculative: true)!
        scheduler.release(resumed)
        scheduler.release(foreground)
        scheduler.close(session, owner: other)
        scheduler.close(session, owner: hidden)
        scheduler.trim()
        let drain = ContinuousClock.now + .seconds(5)
        while scheduler.used > 0 && ContinuousClock.now < drain { await Task.yield() }
        precondition(scheduler.used == 0)
        scheduler.close(session, owner: owner)
    }

    @MainActor
    static func scheduling(document: PDFDocument, url: URL) async throws {
        try await quotas(document: document, url: url)
        let scheduler = ReaderPDFRenderScheduler(limit: 6 << 20, concurrency: 1)
        let owner = UUID()
        let session = scheduler.open(document, owner: owner)
        let box = CGRect(x: 0, y: 0, width: 1024, height: 512)
        func page(_ i: Int) -> ReaderPDFRaster {
            .init(session: session, index: i, box: Int(CGPDFBox.mediaBox.rawValue),
                  bounds: box, rotation: 0, size: box.size, region: box, sample: box, tileSize: 0, bleed: 0)
        }
        // Replace the entire ranked queue while the selector is off actor.
        // No other worker completion can wake the new demand.
        let gate = scheduler.reserve([page(0)], url: url, owner: owner)!
        let a = scheduler.reserve([page(1)], url: url, owner: owner)!
        let b = scheduler.reserve([page(2)], url: url, owner: owner)!
        await withCheckedContinuation { done in
            scheduler.whenReady(gate) { ok in precondition(ok); done.resume() }
        }
        scheduler.release(gate)
        let replacement = scheduler.reserve([page(3)], url: url, owner: owner)!
        scheduler.release(a)
        scheduler.release(b)
        let resumed = await withCheckedContinuation { done in
            scheduler.whenReady(replacement) { done.resume(returning: $0) }
        }
        guard resumed else { throw CancellationError() }
        scheduler.release(replacement)
        scheduler.trim()
        let initialDraws = scheduler.draws
        // All admissions happen before the first worker can publish. The
        // replacement must keep page 1 queued but relinquish page 2.
        let first = scheduler.reserve([page(0)], url: url, owner: owner)!
        let old = scheduler.reserve([page(1), page(2)], url: url, owner: owner)!
        var cancelled = 0
        scheduler.whenReady(old) { if !$0 { cancelled += 1 } }
        let next = scheduler.reserve([page(1), page(3)], url: url, owner: owner, deadline: 2, replacing: old)!
        scheduler.release(old)
        precondition(cancelled == 1 && scheduler.used == scheduler.limit)
        scheduler.release(next)
        let late = scheduler.reserve([page(4)], url: url, owner: owner, deadline: 3)!
        let early = scheduler.reserve([page(5)], url: url, owner: owner, deadline: 1)!
        let expired = scheduler.reserve([page(4)], url: url, owner: owner)!
        var expirations = 0
        scheduler.whenReady(expired, timeout: .zero) { ok in precondition(!ok); expirations += 1 }
        precondition(!scheduler.isActive(expired) && scheduler.isActive(late))
        var completed: [Int] = []
        for (id, index) in [(first, 0), (late, 4), (early, 5)] {
            scheduler.whenReady(id) { ok in precondition(ok); completed.append(index) }
        }
        try await scheduler.waitForForeground()
        precondition(completed == [0, 5, 4] && scheduler.draws == initialDraws + 3 && expirations == 1)
        scheduler.holdUntilRemoved(first)
        scheduler.close(session, owner: owner)
        precondition(scheduler.used == page(0).bytes && scheduler.isActive(first))
        scheduler.release(first)
        scheduler.release(first)
        precondition(scheduler.used == 0 && scheduler.peak <= scheduler.limit)
        print("Shared ticket replacement, cancellation, deadline order and background resumption passed.")
    }

    // Pin real shared Metal allocations up to the production ledger limit.
    // The next unique raster must be rejected without losing existing pins.
    @MainActor
    static func saturateBudget(_ url: URL) async throws {
        let limit = ReaderPDFRenderScheduler.shared.limit
        let scheduler = ReaderPDFRenderScheduler(limit: limit, concurrency: limit > 96 << 20 ? 3 : 2)
        let owners = (0..<5).map { _ in UUID() }
        let documents = owners.compactMap { _ in PDFDocument(url: url) }
        try requireWindow(documents.count == owners.count)
        let sessions = zip(documents, owners).map { scheduler.open($0, owner: $1) }
        defer { for (session, owner) in zip(sessions, owners) { scheduler.close(session, owner: owner) } }
        let pixels = CGRect(x: 0, y: 0, width: 2048, height: 1024)
        func key(_ i: Int) -> ReaderPDFRaster {
            .init(session: sessions[i % owners.count], index: i / owners.count,
                  box: Int(CGPDFBox.mediaBox.rawValue), bounds: CGRect(x: 0, y: 0, width: 1024, height: 512),
                  rotation: 0, size: pixels.size, region: pixels, sample: pixels, tileSize: 0, bleed: 0)
        }
        let count = limit / key(0).bytes
        var pins = [UUID]()
        let baseline = ReaderPDFSurface.usage.live
        for i in 0..<count {
            guard let pin = scheduler.reserve([key(i)], url: url, owner: owners[i % owners.count]) else {
                throw CancellationError()
            }
            pins.append(pin)
        }
        try requireWindow(scheduler.used == limit && scheduler.peak == limit)
        try requireWindow(scheduler.reserve([key(count)], url: url, owner: owners[count % owners.count]) == nil)
        for pin in pins {
            let ready = await withCheckedContinuation { c in scheduler.whenReady(pin) { c.resume(returning: $0) } }
            try requireWindow(ready)
        }
        let full = ReaderPDFMemory()
        try requireWindow(full.buffers >= limit && full.usage.peak >= full.buffers)
        if let surface = scheduler.surface(key(0)) {
            let size = surface.buffer.allocatedSize
            let first = ReaderPDFMemory.track([surface])
            let second = ReaderPDFMemory.track([surface])
            first()
            try requireWindow(ReaderPDFMemory.inFlight == size)
            second()
            try requireWindow(ReaderPDFMemory.inFlight == 0)
        } else { throw CancellationError() }
        scheduler.setMemoryPressure(true)
        try requireWindow(scheduler.used == limit && scheduler.contains((0..<count).map(key)))
        for pin in pins { scheduler.release(pin) }
        try requireWindow(scheduler.used == 0 && scheduler.reserve([key(0)], url: url, owner: owners[0], speculative: true) == nil)
        for pressure in [true, false] {
            scheduler.setMemoryPressure(pressure)
            guard let pin = scheduler.reserve([key(count)], url: url, owner: owners[count % owners.count]) else {
                throw CancellationError()
            }
            let ready = await withCheckedContinuation { c in scheduler.whenReady(pin) { c.resume(returning: $0) } }
            try requireWindow(ready)
            scheduler.release(pin)
            scheduler.trim()
        }
        let deadline = ContinuousClock.now + .seconds(5)
        while ReaderPDFSurface.usage.live > baseline && ContinuousClock.now < deadline { await Task.yield() }
        try requireWindow(scheduler.used == 0 && ReaderPDFSurface.usage.live <= baseline)
        print("Saturation", limit, "live", full.buffers, "peak", full.usage.peak, "device", full.device,
              "footprint", full.footprint ?? 0, "after", ReaderPDFSurface.usage.live)
    }

    @MainActor
    static func stress(document: PDFDocument, url: URL) async {
        let owners = (0..<5).map { _ in UUID() }
        let scheduler = ReaderPDFRenderScheduler(limit: 6 << 20, concurrency: 3)
        let sessions = owners.map { scheduler.open(document, owner: $0) }
        let paper = CGRect(x: 0, y: 0, width: 1024, height: 512)
        func pair(_ index: Int) -> [ReaderPDFRaster] {
            [index, index + 1].map {
                ReaderPDFRaster(session: sessions[0], index: $0, box: Int(CGPDFBox.mediaBox.rawValue),
                                bounds: paper, rotation: 0, size: paper.size, region: paper, sample: paper,
                                tileSize: 0, bleed: 0)
            }
        }
        for iteration in 0..<100 {
            let pages = pair(iteration % 4 * 2)
            let others = pair((iteration + 1) % 4 * 2)
            let requests = owners.map { scheduler.reserve(pages, url: url, owner: $0)! }
            precondition(scheduler.reserve(others, url: url, owner: owners[0]) == nil)
            let last = iteration % owners.count
            for (i, id) in requests.enumerated() where i != last { scheduler.release(id) }
            if iteration.isMultiple(of: 4) { scheduler.trim() }
            let ready = await withCheckedContinuation { continuation in
                scheduler.whenReady(requests[last]) { continuation.resume(returning: $0) }
            }
            precondition(ready && scheduler.contains(pages))
            scheduler.release(requests[last])
        }
        for (index, owner) in owners.enumerated() { scheduler.close(sessions[index], owner: owner) }
        precondition(scheduler.draws == 200 && scheduler.used == 0 && scheduler.peak <= scheduler.limit)
        print("100 spreads across five subscribers completed with 200 draws and zero residual charges.")
        for iteration in 0..<20 {
            let owner = UUID()
            let session = scheduler.open(document, owner: owner)
            let key = ReaderPDFRaster(session: session, index: iteration % 8, box: Int(CGPDFBox.mediaBox.rawValue),
                                      bounds: paper, rotation: 0, size: paper.size, region: paper, sample: paper,
                                      tileSize: 0, bleed: 0)
            let ticket = scheduler.reserve([key], url: url, owner: owner)!
            if iteration.isMultiple(of: 2) {
                let completed = await withCheckedContinuation { continuation in
                    scheduler.whenReady(ticket) { continuation.resume(returning: $0) }
                }
                precondition(completed)
            }
            scheduler.close(session, owner: owner)
            let deadline = ContinuousClock.now + .seconds(5)
            while scheduler.used > 0 && ContinuousClock.now < deadline { await Task.yield() }
            precondition(scheduler.used == 0 && !scheduler.isActive(ticket) && scheduler.image(key) == nil)
        }
        print("20 session closes with ready or in-flight draws released all tickets and charges.")
    }

    #if PDF_RENDER_WINDOW || os(iOS)
    // Sample the presentation tree separately from timing runs. This catches
    // layer replacement and viewport shifts, but cannot attest scanout pixels.
    @MainActor
    static func checkStableSpread(_ view: PDFView, duration: Double = 0.5,
                                  groups: Int = 1, ink: () -> CGImage? = { nil }) async throws {
        let initialInk = ink()
        #if os(macOS)
        let scale = view.window?.backingScaleFactor ?? 1
        #else
        let scale = view.traitCollection.displayScale
        #endif
        let root = view.documentView?.layer
        let tracked = root?.sublayers?.filter { $0.name == "ReaderPDFMetalSpread" } ?? []
        guard tracked.count == groups, root?.sublayers?.contains(where: { $0.name == "ReaderPDFBufferedPage" }) != true
        else { throw CancellationError() }
        print("Confirmed Metal spread", tracked[0].frame)
        let clock = ReaderPDFDisplayClock()
        var start: Double?
        var baseline = [CGRect]()
        var maximum: CGFloat = 0
        var samples = 0
        var finished = false
        await clock.run(in: view.window) { time in
            guard ink() === initialInk,
                  !clock.stalled, view.window != nil, tracked.allSatisfy({ $0.superlayer === root }) else { return false }
            var rects = [CGRect]()
            for layer in tracked {
                guard let live = layer.presentation(), live.superlayer != nil,
                      !live.isHidden, live.opacity == 1 else { return false }
                rects.append(live.convert(live.bounds, to: nil))
            }
            if start == nil { baseline = rects; start = time }
            for (a, b) in zip(baseline, rects) {
                maximum = max(maximum, abs(a.minX-b.minX), abs(a.maxX-b.maxX),
                              abs(a.minY-b.minY), abs(a.maxY-b.maxY))
            }
            samples += 1
            finished = time - (start ?? time) >= duration
            return !finished
        }
        print("Presentation samples", samples, "max displacement px", maximum * scale)
        guard finished, samples >= 2, maximum * scale <= 1 else { throw CancellationError() }
    }

    /// Move the real scroll view on each display tick. Track the original
    /// Metal drawable or both fallback layers relative to the live document through rapid reversals.
    /// Screen capture is still required to check the text pixels themselves.
    @MainActor
    static func checkMovingSpread(_ view: PDFView, buffer: ReaderPDFPageBuffer) async throws {
        guard let document = view.document, let first = document.page(at: 0),
              let host = view.documentView, let window = view.window else { throw CancellationError() }
        #if os(macOS)
        guard let scroll = host.enclosingScrollView, let root = host.layer else { throw CancellationError() }
        let scale = window.backingScaleFactor
        let origin = scroll.contentView.bounds.origin
        func move(_ dy: CGFloat) {
            scroll.contentView.scroll(to: CGPoint(x: origin.x, y: origin.y + dy))
            scroll.reflectScrolledClipView(scroll.contentView)
        }
        #else
        var parent = host.superview
        while let current = parent, !(current is UIScrollView) { parent = current.superview }
        guard let scroll = parent as? UIScrollView else { throw CancellationError() }
        let root = host.layer
        let scale = view.traitCollection.displayScale
        let origin = scroll.contentOffset
        print("Motion viewport", scroll.bounds, "content", scroll.contentSize)
        func move(_ dy: CGFloat) {
            scroll.setContentOffset(CGPoint(x: origin.x, y: origin.y + dy), animated: false)
        }
        #endif
        defer { move(0) }
        let tracked = root.sublayers?.filter { $0.name == "ReaderPDFMetalSpread" } ?? []
        guard tracked.count == 1, buffer.mountedTiles.count == 2 else { throw CancellationError() }
        let clock = ReaderPDFDisplayClock()
        var samples = 0
        var previous: CGFloat?
        var travel: CGFloat = 0
        var maximum: CGFloat = 0
        let initial = tracked.map(\.frame)
        await clock.run(in: window) { _ in
            guard !clock.stalled,
                  root.sublayers?.contains(where: { $0.name == "ReaderPDFBufferedPage" }) != true else { return false }
            for (index, layer) in tracked.enumerated() {
                guard layer.superlayer === root, let live = layer.presentation(),
                      !live.isHidden, live.opacity == 1, let liveRoot = live.superlayer else { return false }
                let expected = liveRoot.convert(initial[index], to: nil)
                let actual = live.convert(live.bounds, to: nil)
                if index == 0 {
                    if let previous { travel += abs(actual.minY - previous) }
                    previous = actual.minY
                }
                maximum = max(maximum, abs(expected.minX - actual.minX), abs(expected.minY - actual.minY),
                              abs(expected.maxX - actual.maxX), abs(expected.maxY - actual.maxY))
            }
            samples += 1
            if samples == 121 { return false }
            move(32 * (1 - cos(CGFloat(samples) * .pi / 10)))
            buffer.refreshVisible(first, in: view)
            return true
        }
        print("Metal", "motion samples", samples, "travel px", travel * scale, "max relative drift px", maximum * scale)
        guard samples == 121, travel * scale > 100, maximum * scale <= 1 else { throw CancellationError() }
    }

    @MainActor
    private static func checkMutableInk(_ buffer: ReaderPDFPageBuffer, _ page: PDFPage, in view: PDFView) throws {
        #if os(macOS)
        typealias Path = NSBezierPath
        #else
        typealias Path = UIBezierPath
        #endif
        let bounds = CGRect(x: 10, y: 10, width: 120, height: 120)
        func check(_ annotation: PDFAnnotation, edit: () -> Void) throws {
            page.addAnnotation(annotation)
            defer { page.removeAnnotation(annotation) }
            func draw() throws -> CGImage {
                buffer.present(page, in: view, viewport: nil)
                guard let image = buffer.mountedTiles.first?.ink?.image else { throw CancellationError() }
                return image
            }
            let original = try draw()
            let paper = buffer.mountedTiles.first?.image
            edit()
            let changed = try draw()
            let repeated = try draw()
            try requireWindow(original !== changed && changed === repeated && paper === buffer.mountedTiles.first?.image)
            annotation.modificationDate = Date()
            let forced = try draw()
            guard let before = original.dataProvider?.data, let after = changed.dataProvider?.data,
                  let reference = forced.dataProvider?.data else { throw CancellationError() }
            try requireWindow(before as Data != after as Data && after as Data == reference as Data)
        }
        let square = PDFAnnotation(bounds: bounds, forType: .square, withProperties: nil)
        square.border = PDFBorder()
        try check(square) {
            let border = PDFBorder()
            border.lineWidth = square.border!.lineWidth
            border.style = .dashed
            border.dashPattern = [4, 3]
            square.border = border
        }
        let stroke = PDFAnnotation(bounds: bounds, forType: .ink, withProperties: nil)
        stroke.add(Path(rect: CGRect(x: 12, y: 12, width: 50, height: 50)))
        try check(stroke) {
            stroke.add(Path(rect: CGRect(x: 65, y: 65, width: 30, height: 30)))
        }
        let line = PDFAnnotation(bounds: bounds, forType: .line, withProperties: nil)
        line.startPoint = CGPoint(x: 20, y: 20)
        line.endPoint = CGPoint(x: 90, y: 90)
        try check(line) { line.endLineStyle = .closedArrow }
        let text = PDFAnnotation(bounds: bounds, forType: .freeText, withProperties: nil)
        text.contents = "Test"
        #if os(macOS)
        text.font = NSFont(name: "Helvetica", size: 12)
        #else
        text.font = UIFont(name: "Helvetica", size: 12)
        #endif
        text.alignment = .left
        try check(text) { text.alignment = .right }
        let note = PDFAnnotation(bounds: bounds, forType: .text, withProperties: nil)
        note.iconType = .comment
        try check(note) { note.iconType = .key }
        print("Border, ink, line, alignment and note icon edits match fresh renders and reuse paper.")
        try checkDenseMarkup(buffer, page, in: view)
    }

    @MainActor
    private static func checkDenseMarkup(_ buffer: ReaderPDFPageBuffer, _ page: PDFPage, in view: PDFView) throws {
        var marks = [PDFAnnotation]()
        defer {
            buffer.discardBack()
            for mark in marks { page.removeAnnotation(mark) }
        }
        for count in [512, 513, 1000] {
            for i in marks.count..<count {
                let rect = CGRect(x: 10 + (i % 20) * 6, y: 10 + (i / 20) * 3, width: 5, height: 2)
                let mark = PDFAnnotation(bounds: rect, forType: .highlight, withProperties: nil)
                page.addAnnotation(mark)
                marks.append(mark)
            }
            var times = [Double]()
            for i in 0..<55 {
                let start = CACurrentMediaTime()
                let staged = buffer.stage(page, in: view, viewport: nil)
                if i >= 5 { times.append((CACurrentMediaTime() - start) * 1000) }
                try requireWindow(staged)
            }
            try requireWindow(buffer.annotationIndexBytes > 0 && buffer.annotationIndexBytes <= buffer.annotationIndexLimit)
            print("Dense markup", count, "P50", times.sorted()[24], "P95", times.sorted()[47],
                  "index bytes", buffer.annotationIndexBytes)
        }
        guard let before = buffer.mountedTiles.suffix(2).first?.ink?.image else { throw CancellationError() }
        marks[512].color = .red
        try requireWindow(buffer.stage(page, in: view, viewport: nil))
        guard let after = buffer.mountedTiles.suffix(2).first?.ink?.image else { throw CancellationError() }
        try requireWindow(before !== after)
        try requireWindow(buffer.stage(page, in: view, viewport: nil))
        try requireWindow(buffer.mountedTiles.suffix(2).first?.ink?.image === after)

        // Oversized metadata must bypass the index without blocking painting.
        marks[0].contents = String(repeating: "x", count: buffer.annotationIndexLimit + 1)
        try requireWindow(buffer.stage(page, in: view, viewport: nil) && buffer.annotationIndexBytes == 0)
        marks[0].contents = nil
        try requireWindow(buffer.stage(page, in: view, viewport: nil) && buffer.annotationIndexBytes > 0)
        print("Oversized annotation index bypassed and recovered.")
    }

    @MainActor
    private static func benchmarkView(_ document: PDFDocument) throws -> (PDFView, CGFloat, @MainActor () -> Void) {
        #if os(macOS)
        _ = NSApplication.shared
        let full = CommandLine.arguments.contains("--fullscreen")
        let window = BenchmarkWindow(contentRect: CGRect(x: 0, y: 0, width: 1050, height: 740),
                                     styleMask: full ? .borderless : [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        try selectBenchmarkScreen(window)
        if full {
            guard let screen = window.screen, isBuiltin(screen) else { throw CancellationError() }
            NSApp.presentationOptions = [.autoHideDock, .autoHideMenuBar]
            window.hasShadow = false
            window.isOpaque = true
            window.setFrame(screen.frame, display: false)
        }
        let view = PDFView(frame: window.contentView!.bounds)
        if rootMetal {
            let host = MetalBenchmarkHost(frame: view.frame)
            host.wantsLayer = true
            window.contentView = host
            host.addSubview(view)
            view.alphaValue = 0
        } else {
            window.contentView = view
        }
        let close: @MainActor () -> Void = { window.close() }
        let scale = window.backingScaleFactor
        #else
        guard let scene = UIApplication.shared.connectedScenes.first?.delegate as? ReaderPDFTestScene,
              let host = scene.window?.rootViewController?.view else { throw CancellationError() }
        let view = PDFView(frame: host.bounds)
        host.addSubview(view)
        if rootMetal { view.alpha = 0 }
        let close: @MainActor () -> Void = { view.removeFromSuperview() }
        let scale = view.traitCollection.displayScale
        #endif
        view.document = document
        view.displayMode = .twoUpContinuous
        view.displaysAsBook = false
        view.autoScales = false
        guard let size = document.page(at: 0)?.bounds(for: .cropBox).size else { throw CocoaError(.fileReadCorruptFile) }
        view.scaleFactor = min((view.bounds.width - 50) / (2 * size.width), (view.bounds.height - 40) / size.height)
        #if os(macOS)
        if requiresForeground {
            NSApplication.shared.activate()
            window.makeKeyAndOrderFront(nil)
        } else {
            window.orderFrontRegardless()
        }
        view.layoutSubtreeIfNeeded()
        #else
        view.layoutIfNeeded()
        #endif
        return (view, scale, close)
    }

    @MainActor
    private static func position(_ page: PDFPage, in view: PDFView) throws {
        #if os(macOS)
        view.layoutSubtreeIfNeeded()
        guard let host = view.documentView, let scroll = host.enclosingScrollView else { throw CancellationError() }
        let clip = scroll.contentView
        let rect = clip.convert(view.convert(page.bounds(for: view.displayBox), from: page), from: view)
        var bounds = clip.bounds
        bounds.origin.y = rect.midY - bounds.height / 2
        clip.scroll(to: clip.constrainBoundsRect(bounds).origin)
        scroll.reflectScrolledClipView(clip)
        view.layoutSubtreeIfNeeded()
        #else
        // Match the reader's immediate offset change. PDFView.go can
        // keep scrolling after it reports a partially visible destination.
        view.layoutIfNeeded()
        var parent = view.documentView?.superview
        while let current = parent, !(current is UIScrollView) { parent = current.superview }
        guard let scroll = parent as? UIScrollView else { throw CancellationError() }
        let rect = view.convert(page.bounds(for: view.displayBox), from: page)
        let start = -scroll.adjustedContentInset.top
        let end = scroll.contentSize.height - scroll.bounds.height + scroll.adjustedContentInset.bottom
        let y = scroll.contentOffset.y + rect.minY - view.bounds.minY
        scroll.setContentOffset(CGPoint(x: scroll.contentOffset.x, y: max(start, min(end, y))), animated: false)
        view.layoutIfNeeded()
        #endif
    }

    #if PDF_DIRECT_TEST
    @MainActor
    static func scrollAudit(_ url: URL) async throws {
        guard let document = PDFDocument(url: url), document.pageCount >= 6 else { throw CancellationError() }
        let (view, scale, close) = try benchmarkView(document)
        let buffer = ReaderPDFPageBuffer()
        defer { buffer.reset(); close() }
        try await Task.sleep(for: .milliseconds(450))
        guard let window = view.window, let host = view.documentView else { throw CancellationError() }
        #if os(macOS)
        guard let scroll = host.enclosingScrollView, let root = host.layer,
              let screen = window.screen, isBuiltin(screen) else { throw CancellationError() }
        // The test executable starts as a command-line AppKit process.
        // Wait for activation before measuring instead of recording background ticks.
        if !window.isKeyWindow || !NSApp.isActive {
            window.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
        }
        let limit = ContinuousClock.now + .seconds(15)
        while (!NSApp.isActive || !window.isKeyWindow) && ContinuousClock.now < limit {
            try await Task.sleep(for: .milliseconds(100))
        }
        guard NSApp.isActive, window.isKeyWindow else { throw CancellationError() }
        let hz = screen.maximumFramesPerSecond
        let clip = scroll.contentView
        let span = host.bounds.height - clip.bounds.height
        func move(_ y: CGFloat) {
            var origin = clip.bounds.origin
            origin.y = host.isFlipped ? y : span - y
            clip.scroll(to: origin)
            scroll.reflectScrolledClipView(clip)
        }
        func active() -> Bool { window.occlusionState.contains(.visible) && window.isKeyWindow }
        #else
        var parent = host.superview
        while let item = parent, !(item is UIScrollView) { parent = item.superview }
        guard let scroll = parent as? UIScrollView, let screen = window.windowScene?.screen else {
            throw CancellationError()
        }
        let hz = screen.maximumFramesPerSecond
        let root = host.layer
        let span = scroll.contentSize.height - scroll.bounds.height
        func move(_ y: CGFloat) {
            scroll.setContentOffset(CGPoint(x: scroll.contentOffset.x, y: y), animated: false)
        }
        func active() -> Bool { window.windowScene?.activationState == .foregroundActive }
        #endif
        print("SCREEN", document.pageCount, hz, view.bounds, scale, span, ProcessInfo.processInfo.isLowPowerModeEnabled)
        guard span > 0, hz >= 120 else { throw CancellationError() }
        try await buffer.measureRasterPages(document, in: view, url: url)
        let capped = !CommandLine.arguments.contains("--uncapped")
        print("SCROLL_LIMIT", capped)
        for speed in [1, 6] {
            move(0)
            buffer.refreshVisible(document.page(at: 0)!, in: view)
            try await Task.sleep(for: .milliseconds(500))
            let clock = ReaderPDFDisplayClock()
            var start: Double?
            var previous: CGFloat?
            var lastChange = 0.0
            var samples = 0, covered = 0, foreground = 0, peak = 0
            var gaps = [Double]()
            var visited = Set<Int>()
            var elapsed = 0.0
            var distance: CGFloat = 0
            var limiter = ReaderPDFPageBuffer.ScrollLimiter()
            var travel = 0.0
            var lastTarget: Double?
            let callbacks = ReaderPDFMetalPresenter.callbacks
            let discarded = ReaderPDFMetalPresenter.discardedCallbacks
            buffer.resetScrollMeasurements()
            let entries = buffer.metrics.entries
            await clock.run(in: window, interactive: true) { target in
                if start == nil { start = target }
                elapsed = target - start!
                guard !clock.stalled, elapsed < 30 else { return false }
                samples += 1
                if active() { foreground += 1 }
                if let live = root.presentation() {
                    let y = live.convert(.zero as CGPoint, to: nil).y
                    if let previous, abs(y - previous) * scale >= 1 {
                        gaps.append((elapsed - lastChange) * 1000)
                        distance += abs(y - previous)
                        lastChange = elapsed
                    }
                    previous = y
                }
                let pages = view.visiblePages.filter {
                    !view.convert($0.bounds(for: view.displayBox), from: $0).intersection(view.bounds).isEmpty
                }.map { document.index(for: $0) }
                visited.formUnion(pages)
                if !pages.isEmpty && buffer.measuredPages.isSuperset(of: pages) { covered += 1 }
                peak = max(peak, ReaderPDFSurface.usage.live)
                let delta = (target - (lastTarget ?? target)) * Double(speed) * view.bounds.height
                lastTarget = target
                limiter.frame(at: target, peak: hz)
                travel += capped ? limiter.travel(delta, height: view.bounds.height,
                                                   speed: buffer.scrollSpeedLimit, at: target) : delta
                let phase = travel.truncatingRemainder(dividingBy: 2 * span)
                move(min(phase, 2 * span - phase))
                if let page = view.currentPage { buffer.refreshVisible(page, in: view) }
                return true
            }
            let changes = gaps.count
            gaps.append((elapsed - lastChange) * 1000)
            gaps.sort()
            print("PREDICT", document.pageCount, speed, buffer.predictedRows, buffer.readyRows, buffer.maximumDepth)
            print("METAL", document.pageCount, speed, ReaderPDFMetalPresenter.callbacks - callbacks,
                  ReaderPDFMetalPresenter.discardedCallbacks - discarded)
            print("SCROLL", document.pageCount, speed, elapsed, samples, foreground, changes,
                  Double(changes) / max(0.001, elapsed), gaps[(gaps.count * 95 - 1) / 100],
                  gaps.last!, covered, visited.count, buffer.metrics.entries - entries, peak, distance / view.bounds.height)
            fflush(nil)
            guard !clock.stalled, samples == foreground, elapsed >= 30, changes > 0 else { throw CancellationError() }
            #if os(macOS)
            let stopped = CACurrentMediaTime()
            while !buffer.fullResolutionVisible(in: view), CACurrentMediaTime() - stopped < 3 {
                try await Task.sleep(for: .milliseconds(8))
            }
            print("REFINE", document.pageCount, speed, buffer.previewSpreads, (CACurrentMediaTime() - stopped) * 1000)
            guard buffer.fullResolutionVisible(in: view) else { throw CancellationError() }
            #endif
        }
    }
    #endif

    // Read-only fixtures: plain book and a separate annotated excerpt.
    @MainActor
    static func auditMarkup(_ url: URL, annotated: Bool) async throws {
        guard let document = PDFDocument(url: url), let focus = document.page(at: 0),
              let device = ReaderPDFSurface.device else { throw CocoaError(.fileReadCorruptFile) }
        let marks = focus.annotations.filter { $0.shouldDisplay && $0.type != "Link" }
        try requireWindow(annotated == !marks.isEmpty)
        let (view, scale, close) = try benchmarkView(document)
        defer { close() }
        if CommandLine.arguments.contains("--hold-six") {
            try await comparePipeline(view, focus, document, observe: true)
            return
        }
        let buffer = ReaderPDFPageBuffer()
        defer { buffer.reset() }
        func go(_ page: PDFPage) async throws {
            #if os(macOS)
            view.go(to: page)
            view.layoutSubtreeIfNeeded()
            #else
            try position(page, in: view)
            #endif
            // PDFKit can publish the new target before updating visiblePages.
            // Do not measure a landing against the previous spread.
            let deadline = ContinuousClock.now + .seconds(2)
            func landed() -> Bool {
                let first = document.index(for: page)
                let count = view.displayMode == .twoUpContinuous ? 2 : 1
                guard let current = view.currentPage, document.index(for: current) / count == first / count else { return false }
                return (first..<(first + count)).allSatisfy { index in
                    guard let leaf = document.page(at: index), view.visiblePages.contains(leaf) else { return false }
                    let rect = view.convert(leaf.bounds(for: view.displayBox), from: leaf)
                    return !rect.intersection(view.bounds).isEmpty
                }
            }
            while !landed() && ContinuousClock.now < deadline { await Task.yield() }
            try requireWindow(landed(), "PDFKit did not reach target")
        }
        var turns: [Double] = []
        var peak = 0
        var bufferPeak = 0, poolPeak = 0, canvasPeak = 0
        var footprintPeak: UInt64 = 0
        func sample() {
            let memory = ReaderPDFMemory()
            bufferPeak = max(bufferPeak, memory.buffers)
            footprintPeak = max(footprintPeak, memory.footprint ?? 0)
            poolPeak = max(poolPeak, ReaderPDFMemory.poolCapacity)
            canvasPeak = max(canvasPeak, ReaderPDFMemory.canvases)
        }
        let hold = CommandLine.arguments.contains("--hold-first")
        let sequence = hold ? [2, 0] : [0, 2, 4, 2, 0, 2, 4, 2, 0, 4, 2, 0]
        for index in sequence {
            guard let page = document.page(at: index) else { throw CocoaError(.fileReadCorruptFile) }
            let returning = annotated && index == 0 && !turns.isEmpty
            // Prepare the paper and ink before the jump, then present on the
            // visible host. A fully offscreen drawable need not be presented.
            let start = CACurrentMediaTime()
            let ready = await buffer.prepare(page, in: view, viewport: nil)
            try requireWindow(ready == .ready && buffer.stage(page, in: view, viewport: nil))
            if returning {
                try requireWindow(buffer.mountedTiles.suffix(2).first?.ink?.image != nil,
                                  "Missing ink before first spread enters the viewport")
            }
            try await go(page)
            let shown = await buffer.presentOpening(page, in: view, viewport: nil)
            if !shown {
                print("Failed landing", turns.count, CACurrentMediaTime() - start, "peak", buffer.peakPublishing,
                      view.visiblePages.map { document.index(for: $0) }, view.scaleFactor)
            }
            try requireWindow(shown && buffer.mountedTiles.count == 2,
                              "Spread index \(index), shown \(shown), tiles \(buffer.mountedTiles.count), viewport \(view.bounds)")
            if index == 0 { try requireWindow((buffer.mountedTiles.first?.ink != nil) == annotated) }
            turns.append((CACurrentMediaTime() - start) * 1000)
            // After two fresh spreads we have a spare, before any reuse can
            // trigger a cooldown. Exercise pressure without another scroll.
            if !hold && turns.count == 2 {
                let scheduler = ReaderPDFRenderScheduler.shared
                let front = buffer.mountedTiles.map(\.image)
                let parked = ReaderPDFMemory.parked
                try requireWindow(parked > 0 && (!annotated || buffer.annotationIndexBytes > 0))
                scheduler.setMemoryPressure(true)
                try requireWindow(buffer.annotationIndexBytes == 0 && ReaderPDFMemory.parked == 0)
                try requireWindow(buffer.mountedTiles.map(\.image) == front)
                scheduler.setMemoryPressure(false)
                print("Pressure released", parked, "idle canvases and preserved front")
            }
            if returning {
                print("Tracking first spread ink", hold ? 60 : 0.5, "seconds")
                fflush(nil)
                try await checkStableSpread(view, duration: hold ? 60 : 0.5) {
                    buffer.mountedTiles.first?.ink?.image
                }
            } else if hold {
                try await checkStableSpread(view, duration: 2)
            }
            sample()
            peak = max(peak, device.currentAllocatedSize)
        }
        if hold { return }
        if annotated, let neighbor = document.page(at: 2) {
            // The last landing was on page one. Its transient ink should
            // survive as a prediction after the next spread takes over.
            let scheduler = ReaderPDFRenderScheduler.shared
            guard let image = buffer.mountedTiles.first?.ink?.image else { throw CancellationError() }
            try await go(neighbor)
            try requireWindow(await buffer.presentOpening(neighbor, in: view, viewport: nil))
            try requireWindow(await buffer.prepare(focus, in: view, viewport: nil) == .ready)
            try requireWindow(buffer.stage(focus, in: view, viewport: nil))
            try requireWindow(buffer.mountedTiles.suffix(2).first?.ink?.image === image,
                              "Returning to the predicted spread redrew unchanged ink")
            buffer.discardBack()
            // Simulate a change with no document notification or date bump.
            // Only this in-memory document is changed, never the fixture.
            let added = PDFAnnotation(bounds: CGRect(x: 20, y: 20, width: 60, height: 60),
                                      forType: .square, withProperties: nil)
            focus.addAnnotation(added)
            defer { focus.removeAnnotation(added) }
            let draws = scheduler.overlayDraws
            try requireWindow(await buffer.prepare(focus, in: view, viewport: nil) == .ready)
            try requireWindow(buffer.stage(focus, in: view, viewport: nil))
            guard let changed = buffer.mountedTiles.suffix(2).first?.ink?.image else { throw CancellationError() }
            try requireWindow(changed !== image && scheduler.overlayDraws > draws,
                              "Predicted ink survived a change to its annotation set")
            print("Predicted ink reuse and invalidation passed")
        }
        buffer.reset()
        view.displayMode = .singlePageContinuous
        view.scaleFactor = 2.2
        try await go(focus)
        let ready = await buffer.presentOpening(focus, in: view, viewport: nil)
        try requireWindow(ready)
        var refresh: [Double] = []
        for i in 0..<110 {
            let start = CACurrentMediaTime()
            buffer.refreshVisible(focus, in: view)
            if i >= 10 { refresh.append((CACurrentMediaTime() - start) * 1000) }
            sample()
            peak = max(peak, device.currentAllocatedSize)
            if i.isMultiple(of: 5) { try await Task.sleep(for: .milliseconds(10)) }
        }
        let ink = buffer.mountedTiles.filter { $0.ink != nil }
        let overlayBytes = buffer.mountedOverlays.reduce(0) { $0 + ($1.1?.bytes ?? 0) }
        try requireWindow(annotated == !ink.isEmpty)
        print("Markup audit", document.pageCount, "marks", marks.count, "display", scale,
              "tiles", buffer.mountedTiles.count, "ink", ink.count, "overlayBytes", overlayBytes, "turnP50ms", turns.sorted()[5],
              "refreshP50ms", refresh.sorted()[49], "refreshP95ms", refresh.sorted()[94],
              "sampledDevicePeakBytes", peak, "bufferPeak", bufferPeak, "footprintPeak", footprintPeak,
              "canvasPeak", canvasPeak, "poolCapacityPeak", poolPeak)
        if annotated { try compareMarkup(buffer, focus, marks) }
        try requireWindow(bufferPeak > 0 && footprintPeak > 0 && poolPeak > 0 && canvasPeak > 0)
        buffer.reset()
        try requireWindow(ReaderPDFMemory.canvases == 0 && ReaderPDFMemory.parked == 0 && ReaderPDFMemory.poolCapacity == 0)
        fflush(nil)
        try await comparePipeline(view, focus, document)
    }

    @MainActor
    private static func comparePipeline(_ view: PDFView, _ page: PDFPage, _ document: PDFDocument, observe: Bool = false) async throws {
        view.displayMode = .twoUpContinuous
        view.scaleFactor = view.bounds.height / (2.65 * page.bounds(for: .cropBox).height)
        view.go(to: page)
        #if os(macOS)
        view.layoutSubtreeIfNeeded()
        #else
        view.layoutIfNeeded()
        #endif
        let deadline = ContinuousClock.now + .seconds(5)
        func visibleIndices() -> Set<Int> {
            Set(view.visiblePages.compactMap { item in
                let frame = view.convert(item.bounds(for: view.displayBox), from: item)
                return frame.intersection(view.bounds).isEmpty ? nil : document.index(for: item)
            })
        }
        while visibleIndices() != Set(0..<6) && ContinuousClock.now < deadline { await Task.yield() }
        try requireWindow(visibleIndices() == Set(0..<6), "Pipeline pages \(visibleIndices())")
        let rows = 3
        if observe {
            let buffer = ReaderPDFPageBuffer()
            defer { buffer.reset() }
            buffer.refreshVisible(page, in: view)
            let limit = ContinuousClock.now + .seconds(5)
            while buffer.confirmedSpreadCount < rows && ContinuousClock.now < limit { await Task.yield() }
            try requireWindow(buffer.confirmedSpreadCount == rows && buffer.mountedTiles.count == 6 &&
                              buffer.mountedTiles.first?.ink?.image != nil)
            print("Tracking six pages for 60 seconds without resets")
            fflush(nil)
            try await checkStableSpread(view, duration: 60, groups: rows) { buffer.mountedTiles.first?.ink?.image }
            return
        }
        for width in [1, 2, 2, 1] {
            let buffer = ReaderPDFPageBuffer(submissionLimit: width)
            defer { buffer.reset() }
            var times = [Double]()
            for i in 0..<12 {
                buffer.suspend(keepingPaper: true)
                let start = CACurrentMediaTime()
                buffer.refreshVisible(page, in: view)
                while buffer.confirmedSpreadCount < rows && CACurrentMediaTime() - start < 5 {
                    try await Task.sleep(for: .milliseconds(1))
                }
                if buffer.confirmedSpreadCount != rows {
                    print("Incomplete", i, buffer.confirmedSpreadCount, buffer.mountedTiles.count, buffer.peakPublishing,
                          view.visiblePages.map { document.index(for: $0) })
                }
                try requireWindow(buffer.confirmedSpreadCount == rows && buffer.mountedTiles.count == 6, "Incomplete pipeline width \(width)")
                if i >= 2 { times.append((CACurrentMediaTime() - start) * 1000) }
            }
            try requireWindow(buffer.peakPublishing == width)
            print("Pipeline", document.pageCount, "groups", rows, "width", width, "P50", times.sorted()[4],
                  "P95", times.sorted()[9], "peakInputs", ReaderPDFMemory.peakInFlight,
                  "peakPool", ReaderPDFMemory.peakPoolCapacity, "peakBuffers", ReaderPDFSurface.usage.peak,
                  "sampledDevicePeak", ReaderPDFSurface.usage.sampledDevicePeak)
            fflush(nil)
        }
        // Under pressure, three competing rows must drain through one slot.
        let ledger = ReaderPDFRenderScheduler(limit: ReaderPDFRenderScheduler.shared.limit, concurrency: 2)
        ledger.setMemoryPressure(true)
        let pressure = ReaderPDFPageBuffer(scheduler: ledger)
        pressure.refreshVisible(page, in: view)
        let until = ContinuousClock.now + .seconds(5)
        while pressure.confirmedSpreadCount < 3 && ContinuousClock.now < until { try await Task.sleep(for: .milliseconds(1)) }
        try requireWindow(pressure.confirmedSpreadCount == 3 && pressure.peakPublishing == 1)
        pressure.reset()
        ledger.setMemoryPressure(false)
        let drain = ContinuousClock.now + .seconds(5)
        while (ReaderPDFMemory.inFlight > 0 || ledger.used > 0) && ContinuousClock.now < drain { await Task.yield() }
        try requireWindow(ledger.used == 0)
        // Interrupt two acquired rows with a third queued. The final refresh
        // must still publish all rows, even after prior callbacks arrive.
        for _ in 0..<10 {
            let interrupted = ReaderPDFPageBuffer(scheduler: ledger)
            #if PDF_RENDER_WINDOW && os(macOS)
            // Cold rows may finish serially. Hold both permits until the
            // third request is actually queued, then reset before release.
            let gate = AsyncStream<Void>.makeStream()
            let release = Task { for await _ in gate.stream {} }
            defer { gate.continuation.finish() }
            interrupted.admissionBarrier = { await release.value }
            #endif
            interrupted.refreshVisible(page, in: view)
            let limit = ContinuousClock.now + .seconds(5)
            #if PDF_RENDER_WINDOW && os(macOS)
            while interrupted.queuedSpreadCount == 0 && ContinuousClock.now < limit { await Task.yield() }
            try requireWindow(interrupted.queuedSpreadCount == 1, "Third spread never queued")
            #else
            while interrupted.peakPublishing < 2 && ContinuousClock.now < limit { await Task.yield() }
            #endif
            try requireWindow(interrupted.peakPublishing == 2)
            interrupted.reset()
        }
        let final = ReaderPDFPageBuffer(scheduler: ledger)
        final.refreshVisible(page, in: view)
        let landing = ContinuousClock.now + .seconds(5)
        while final.confirmedSpreadCount < rows && ContinuousClock.now < landing { try await Task.sleep(for: .milliseconds(1)) }
        try requireWindow(final.confirmedSpreadCount == rows && final.mountedTiles.count == 6)
        // Mutate only the in-memory fixture. The two unrelated rows must
        // retain their original tile objects throughout insertion and removal.
        let untouched = Array(final.mountedTiles.dropFirst(2))
        let mark = PDFAnnotation(bounds: CGRect(x: 20, y: 20, width: 42, height: 15),
                                 forType: .highlight, withProperties: nil)
        let originalInk = final.mountedTiles.first?.ink?.image
        for adding in [true, false] {
            if adding { page.addAnnotation(mark) } else { page.removeAnnotation(mark) }
            final.annotationsChanged(in: view)
            try requireWindow(final.confirmedSpreadCount >= 2 && final.mountedTiles.suffix(4).elementsEqual(untouched))
            let deadline = ContinuousClock.now + .seconds(5)
            while final.confirmedSpreadCount < rows && ContinuousClock.now < deadline { await Task.yield() }
            try requireWindow(final.confirmedSpreadCount == rows && final.mountedTiles.suffix(4).elementsEqual(untouched))
            if adding {
                try requireWindow(final.mountedTiles.first?.ink?.image != nil && final.mountedTiles.first?.ink?.image !== originalInk)
            } else {
                try requireWindow((final.mountedTiles.first?.ink?.image == nil) == (originalInk == nil))
            }
        }
        print("Annotation insertion and removal kept both neighboring spreads", document.pageCount)
        final.reset()
        let cleanup = ContinuousClock.now + .seconds(5)
        while (ReaderPDFMemory.inFlight > 0 || ledger.used > 0) && ContinuousClock.now < cleanup { await Task.yield() }
        try requireWindow(ledger.used == 0 && ledger.peak <= ledger.limit)
        print("Pipeline reset", document.pageCount, "interruptions", 10, "ledger", ledger.used, "inputs", ReaderPDFMemory.inFlight)
        try requireWindow(ReaderPDFMemory.inFlight == 0 && ReaderPDFMemory.canvases == 0)
    }

    // Independently record the entire page, then compare each visible tile
    // with its uncropped reference, including transparent areas and seams.
    @MainActor
    private static func compareMarkup(_ buffer: ReaderPDFPageBuffer, _ page: PDFPage,
                                      _ annotations: [PDFAnnotation]) throws {
        let data = NSMutableData()
        var bounds = page.bounds(for: .cropBox)
        guard let sink = CGDataConsumer(data: data), let context = CGContext(consumer: sink, mediaBox: &bounds, nil)
        else { throw CancellationError() }
        context.beginPDFPage(nil)
        for annotation in annotations {
            context.saveGState()
            annotation.draw(with: .cropBox, in: context)
            context.restoreGState()
        }
        context.endPDFPage()
        context.closePDF()
        guard let provider = CGDataProvider(data: data), let document = CGPDFDocument(provider),
              let reference = document.page(at: 1) else { throw CancellationError() }
        var total = 0, painted = 0, missing = 0, different = 0
        for (spec, key, image) in buffer.mountedOverlays {
            let full = ReaderPDFOverlayKey(paper: spec, crop: spec.sample, marks: [], transient: nil)
            guard let surface = full.bitmap({ $0.drawPDFPage(reference) }),
                  let expected = surface.image.dataProvider?.data else { throw CancellationError() }
            let crop = key?.crop ?? .zero
            let output = image?.dataProvider?.data
            let stride = image?.bytesPerRow ?? 0
            let actual = output.flatMap { CFDataGetBytePtr($0) }
            let bytes = CFDataGetBytePtr(expected)!
            defer { withExtendedLifetime((expected, output)) {} }
            for y in Int(spec.region.minY)..<Int(spec.region.maxY) {
                for x in Int(spec.region.minX)..<Int(spec.region.maxX) {
                    total += 1
                    let source = bytes + (y - Int(spec.sample.minY)) * full.stride + (x - Int(spec.sample.minX)) * 4
                    if source[3] > 8 { painted += 1 }
                    let offset = (y - Int(crop.minY)) * stride + (x - Int(crop.minX)) * 4
                    guard let actual, crop.contains(CGPoint(x: x, y: y)) else {
                        if source[3] > 8 { missing += 1 }
                        continue
                    }
                    if source[3] > 8 && actual[offset + 3] == 0 { missing += 1 }
                    for channel in 0..<4 where abs(Int(source[channel]) - Int(actual[offset + channel])) > 8 {
                        different += 1
                        break
                    }
                }
            }
        }
        print("Markup pixels", total, "painted", painted, "missing", missing, "different", different)
        try requireWindow(painted > 0 && missing == 0 && different == 0)
    }

    /// Measure request to transaction submission, independently of PDFKit's
    /// draw callbacks. Run one fixture per process for peak RSS comparisons.
    @MainActor
    static func benchmark(_ url: URL, paced: Bool) async throws {
        guard let document = PDFDocument(url: url), document.pageCount >= 6 else {
            print("The benchmark requires at least six readable pages")
            throw CocoaError(.fileReadCorruptFile)
        }
        let (view, scale, close) = try benchmarkView(document)
        defer { close() }
        #if !PDF_DIRECT_TEST
        guard !direct else { throw CancellationError() }
        #endif
        if CommandLine.arguments.contains("--fullscreen") {
            #if os(macOS)
            guard let window = view.window, let screen = window.screen, window.frame == screen.frame else { throw CancellationError() }
            #else
            guard let window = view.window, let scene = window.windowScene,
                  window.bounds.size == scene.screen.bounds.size else { throw CancellationError() }
            #endif
            print("Fullscreen", view.bounds, "scale", scale, "direct", direct, "root", rootMetal)
        }
        let renderer = ReaderPDFPageBuffer()
        let buffer = renderer
        defer { buffer.reset() }
        print("Metal", "PDF pages", document.pageCount, scale, view.scaleFactor, "paced", paced)
        let spreads = min(149, document.pageCount / 2)
        let takeover = CommandLine.arguments.contains("--takeover")
        #if os(macOS)
        if takeover {
            let deadline = ContinuousClock.now + .seconds(5)
            // Alternate across spreads 53–73 after PDFKit settles on the first pair.
            guard spreads >= 73, let page = document.page(at: 104) else { throw CocoaError(.fileReadCorruptFile) }
            repeat {
                try await Task.sleep(for: .milliseconds(20))
                try position(page, in: view)
                try requireWindow(ContinuousClock.now < deadline,
                                  "Takeover setup failed: key window=\(view.window?.isKeyWindow == true), page visible=\(view.visiblePages.contains(page))")
            } while view.window?.isKeyWindow != true || !view.visiblePages.contains(page)
        }
        #endif
        for mode in (paced || takeover ? ["sequential"] : ["sequential", "jump", "reverse"]) {
            buffer.reset()
            let previousReuses = buffer.reusedCanvases
            #if os(macOS)
            let previousMounted = buffer.mountedTurns
            let previousAttempts = buffer.mountedAttempts
            #endif
            var baseline = renderer.metrics
            var times: [Double] = []
            var confirmed: [Double] = []
            var displayHits: [Double] = []
            var displayMisses: [Double] = []
            var hitTimes: [Double] = []
            var missTimes: [Double] = []
            var hits = 0
            var complete = 0
            #if os(macOS)
            var foreground = 0
            var retriedTurns = 0
            var overBudget = 0
            var overBudgetWithRetry = 0
            var lastTarget = 0
            #endif
            for index in 0..<103 {
                if index == 3 { baseline = renderer.metrics }
                let step = switch mode {
                case "jump": spreads == 3 ? [0, 2, 1, 2, 0, 1][index % 6] : (index * 43 + 17) % 149
                case "reverse": 102 - index
                default: takeover ? 72 - abs(index % 40 - 20) : index
                }
                let spread = step % spreads
                guard let page = document.page(at: spread * 2) else { throw CocoaError(.fileReadCorruptFile) }
                let start = CACurrentMediaTime()
                #if os(macOS)
                lastTarget = spread * 2
                let retries = buffer.turnRetries
                #endif
                let prior = renderer.metrics
                var latency: Double?
                buffer.request(page, in: view, viewport: nil) {
                    CATransaction.begin()
                    CATransaction.setDisableActions(true)
                    do { try position(page, in: view) } catch { CATransaction.commit(); return }
                    buffer.present(page, in: view, viewport: nil)
                    CATransaction.commit()
                    latency = (CACurrentMediaTime() - start) * 1000
                }
                let hit = latency != nil
                while latency == nil && buffer.requestedPage != nil && CACurrentMediaTime() - start < 5 {
                    try await Task.sleep(for: .milliseconds(1))
                }
                guard let latency else {
                    print("No commit", mode, spread, renderer.metrics)
                    throw CancellationError()
                }
                while buffer.defersPosition && CACurrentMediaTime() - start < 5 { try await Task.sleep(for: .milliseconds(1)) }
                guard !buffer.defersPosition, view.visiblePages.contains(where: { $0 === page }),
                      view.visiblePages.contains(where: { $0 === document.page(at: spread * 2 + 1) }) else {
                    print("Incomplete target", mode, spread, view.visiblePages.map { document.index(for: $0) }, renderer.metrics)
                    throw CancellationError()
                }
                let elapsed = (CACurrentMediaTime() - start) * 1000
                if elapsed > 500 || index.isMultiple(of: 25) {
                    print("Turn", mode, index, "spread", spread, "submitted", latency, "confirmed", elapsed)
                    fflush(nil)
                }
                // Warm-up is excluded from percentiles, never from correctness.
                let layers = buffer.mountedTiles
                let result = renderer.metrics
                guard result.total == prior.total + 1, result.failures == prior.failures,
                      result.cancelled == prior.cancelled, layers.count == 2,
                      let time = buffer.presentedTime, time >= start else {
                    print("Incomplete Metal presentation", mode, index, spread, result,
                          "tiles", layers.count, "presented", buffer.presentedTime as Any)
                    #if os(macOS)
                    print("Window visibility", view.window?.occlusionState.contains(.visible) as Any)
                    #endif
                    throw CancellationError()
                }
                if direct {
                    let owner = rootMetal ? view.superview : view
                    guard let root = owner?.layer,
                          let layer = (rootMetal ? root : root.sublayers?.first(where: { $0.name == "ReaderPDFMetalSpread" })) as? CAMetalLayer,
                          layer.name == "ReaderPDFMetalSpread", layer.isOpaque, layer.bounds.size == root.bounds.size,
                          abs(layer.drawableSize.width - root.bounds.width * scale) <= 1,
                          abs(layer.drawableSize.height - root.bounds.height * scale) <= 1 else {
                        print("Incomplete full-frame layer", view.bounds, scale)
                        throw CancellationError()
                    }
                }
                if index >= 3 {
                    #if os(macOS)
                    if CommandLine.arguments.contains("--builtin"),
                       view.window?.screen.map({ isBuiltin($0) }) != true { throw CancellationError() }
                    let inForeground = NSApplication.shared.isActive && view.window?.isKeyWindow == true &&
                        view.window?.occlusionState.contains(.visible) == true
                    if inForeground { foreground += 1 }
                    #endif
                    times.append(latency)
                    confirmed.append(elapsed)
                    let duration = (time - start) * 1000
                    #if os(macOS)
                    let retried = buffer.turnRetries != retries
                    #if PDF_FRAME_TRACE
                    print("START", start, time, "foreground", inForeground, "retry", retried, "hit", result.hits > prior.hits)
                    fflush(nil)
                    #endif
                    if retried { retriedTurns += 1 }
                    if duration > 2000.0 / Double(view.window?.screen?.maximumFramesPerSecond ?? 60) {
                        overBudget += 1
                        if retried { overBudgetWithRetry += 1 }
                    }
                    #endif
                    if result.hits > prior.hits {
                        hitTimes.append(latency)
                        displayHits.append(duration)
                    } else if result.mandatory == prior.mandatory {
                        missTimes.append(latency)
                        displayMisses.append(duration)
                    }
                    if paced && !hit { print("miss spread", spread, "ms", latency) }
                    complete += 1
                    if hit { hits += 1 }
                }
                if paced || takeover {
                    try await Task.sleep(for: .seconds(max(0, start + (paced ? 1 : 0.2) - CACurrentMediaTime())))
                } else {
                    try await Task.sleep(for: mode == "jump" ? .milliseconds(8) : .milliseconds(120))
                }
            }
            times.sort()
            print(mode, "P50", times[49], "P95", times[94], "P99", times[98],
                  "sync", hits, "complete", complete)
            guard complete == times.count else { throw CancellationError() }
            if paced && (spreads >= 103 || document.pageCount == 6) {
                try requireWindow(displayHits.count >= 90, "Insufficient confirmed paced hits")
            }
            for (label, samples) in [("confirmation", confirmed), ("hit submission", hitTimes),
                                     ("miss submission", missTimes), ("hit display", displayHits),
                                     ("miss display", displayMisses)] where !samples.isEmpty {
                let sorted = samples.sorted()
                func percentile(_ p: Int) -> Double { sorted[(sorted.count * p - 1) / 100] }
                print(label, samples.count, "P50", percentile(50), "P95", percentile(95), "P99", percentile(99))
            }
            let result = renderer.metrics
            #if os(macOS)
            print("Foreground presentations", foreground, "of", times.count)
            if takeover || CommandLine.arguments.contains("--fullscreen") {
                try requireWindow(foreground == times.count, "Presentation samples lost focus")
            }
            print("Retried turns", retriedTurns, "over two frames at maximum Hz", overBudget,
                  "over with retry", overBudgetWithRetry)
            print("Mounted turns", buffer.mountedTurns - previousMounted,
                  "of", buffer.mountedAttempts - previousAttempts)
            if paced && !direct && buffer.mountedTurns > previousMounted {
                try checkViewportScroll(buffer, in: view, target: lastTarget)
            }
            #endif
            print("reuses", buffer.reusedCanvases - previousReuses, "peakPool", ReaderPDFMemory.peakPoolCapacity)
            print("N", result.total - baseline.total, "M", result.mandatory - baseline.mandatory,
                  "R", result.resident - baseline.resident, "H", result.hits - baseline.hits,
                  "cancelled", result.cancelled - baseline.cancelled,
                  "failures", result.failures - baseline.failures, "pending", result.current == nil ? 0 : 1)
            fflush(nil)
        }
    }

    #endif

    #if PDF_RENDER_WINDOW && os(macOS)
    @MainActor
    private static func checkViewportScroll(_ buffer: ReaderPDFPageBuffer, in view: PDFView, target: Int) throws {
        guard let host = view.documentView, let root = host.layer,
              let clip = host.enclosingScrollView?.contentView, let container = clip.layer,
              let page = view.document?.page(at: target),
              let canvas = container.sublayers?.first(where: { $0.name == "ReaderPDFMetalSpread" }) as? CAMetalLayer
        else { throw CancellationError() }
        let shown = buffer.presentedTime
        let viewport = root.convert(canvas.frame, from: container)
        guard let tile = buffer.mountedTiles.first else { throw CancellationError() }
        let offset = tile.frame.minY - viewport.minY
        try requireWindow(canvas.drawableSize.width > 0 && canvas.frame.insetBy(dx: -0.001, dy: -0.001).contains(container.bounds))
        buffer.refreshVisible(page, in: view)
        try requireWindow(canvas.superlayer === container && buffer.presentedTime == shown,
                          "Idle layout detached the resident layer")
        var bounds = clip.bounds
        bounds.origin.y += bounds.minY > 8 ? -6 : 6
        clip.scroll(to: clip.constrainBoundsRect(bounds).origin)
        view.layoutSubtreeIfNeeded()
        buffer.refreshVisible(page, in: view)
        // The sheet snaps to backing pixels after scrolling. The canvas
        // must move by exactly the same amount as its original tile.
        try requireWindow(canvas.superlayer === root && abs(tile.frame.minY - canvas.frame.minY - offset) < 0.001,
                          "Scrolled canvas left its document position")
        print("Viewport retained across idle layout and rejoined the scrolling document")
    }

    @MainActor
    static func windowCompetition(_ document: PDFDocument, url: URL) async throws {
        let ledger = ReaderPDFRenderScheduler(limit: 96 << 20, concurrency: 2)
        var windows: [NSWindow] = []
        var buffers: [ReaderPDFPageBuffer] = []
        var openings: [Task<Bool, Never>] = []
        for i in 0..<5 {
            let window = NSWindow(contentRect: CGRect(x: 50 * i, y: 50 * i, width: 680, height: 440),
                                  styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            let view = PDFView(frame: window.contentView!.bounds)
            window.contentView = view
            view.document = i < 3 ? document : PDFDocument(url: url)!
            view.displayMode = .twoUp
            view.displaysAsBook = false
            view.autoScales = false
            view.scaleFactor = 0.5
            window.orderFrontRegardless()
            view.layoutSubtreeIfNeeded()
            let buffer = ReaderPDFPageBuffer(scheduler: ledger)
            buffers.append(buffer)
            windows.append(window)
            openings.append(Task { @MainActor in
                let page = view.document!.page(at: 0)!
                let opened = await buffer.presentOpening(page, in: view, viewport: nil)
                let layers = buffer.mountedTiles
                return opened && layers.count == 2
            })
        }
        for opening in openings {
            let confirmed = await opening.value
            try requireWindow(confirmed)
        }
        try requireWindow(ledger.used > 0 && ledger.peak <= ledger.limit)
        let memory = ReaderPDFMemory()
        try requireWindow(ReaderPDFMemory.canvases == buffers.count && memory.buffers > 0)
        print("Five windows", "poolCapacity", ReaderPDFMemory.poolCapacity, "imageBuffers", memory.buffers,
              "device", memory.device, "footprint", memory.footprint ?? 0)
        for (buffer, window) in zip(buffers, windows) {
            buffer.reset()
            window.close()
        }
        try requireWindow(ReaderPDFMemory.canvases == 0 && ReaderPDFMemory.poolCapacity == 0)
        let limit = ContinuousClock.now + .seconds(5)
        while ledger.used > 0 && ContinuousClock.now < limit { await Task.yield() }
        try requireWindow(ledger.used == 0)
        print("Five PDF windows opened across three sessions and drained a 96 MiB ledger. Peak bytes", ledger.peak)
    }

    private final class PartialSpreadView: PDFView {
        var omitPartner = false
        override var visiblePages: [PDFPage] {
            omitPartner ? Array(super.visiblePages.prefix(1)) : super.visiblePages
        }
    }

    @MainActor
    static func windowCheck(_ document: PDFDocument) async throws {
        _ = NSApplication.shared
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 820, height: 680),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        try selectBenchmarkScreen(window)
        let view = PartialSpreadView(frame: window.contentView!.bounds)
        window.contentView = view
        view.document = document
        view.displayMode = .twoUpContinuous
        view.displaysAsBook = false
        view.autoScales = false
        view.scaleFactor = 0.35
        let builtin = CommandLine.arguments.contains("--builtin")
        if builtin {
            window.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            let limit = ContinuousClock.now + .seconds(2)
            while (!window.isKeyWindow || !window.occlusionState.contains(.visible)), ContinuousClock.now < limit {
                try await Task.sleep(for: .milliseconds(20))
            }
            try requireWindow(window.isKeyWindow && window.occlusionState.contains(.visible),
                              "Built-in test window is not in the foreground")
        } else {
            window.orderFrontRegardless()
        }
        view.layoutSubtreeIfNeeded()
        let buffer = ReaderPDFPageBuffer()
        defer { buffer.reset(); window.close() }
        func layers() -> [ReaderPDFPageBuffer.Tile] { buffer.mountedTiles }
        let first = document.page(at: 0)!
        let tiny = ReaderPDFPageBuffer(scheduler: .init(limit: 1, concurrency: 1))
        var landings = 0
        tiny.request(first, in: view, viewport: nil) {
            landings += 1
            tiny.cancelRequest() // readerDidNavigate clears the previous jump
            view.go(to: first)
            tiny.present(first, in: view, viewport: nil)
        }
        try requireWindow(!tiny.defersPosition && layers().isEmpty)
        try requireWindow(landings == 0 && tiny.metrics.failures == 1 && tiny.metrics.mandatory == 0)
        let denied = await tiny.prepare(first, in: view, viewport: nil)
        try requireWindow(denied == .failed)
        // Suppress the actual scroll. Neither backend may acknowledge an offscreen group.
        window.setContentSize(CGSize(width: 820, height: 310))
        view.go(to: first)
        view.layoutSubtreeIfNeeded()
        let hidden = document.page(at: 6)!
        try requireWindow(!view.visiblePages.contains(hidden))
        for target in [tiny, ReaderPDFPageBuffer()] {
            let prior = target.metrics
            target.request(hidden, in: view, viewport: nil) {
                target.present(hidden, in: view, viewport: nil)
            }
            let deadline = ContinuousClock.now + .seconds(5)
            while target.defersPosition && ContinuousClock.now < deadline { await Task.yield() }
            try requireWindow(!target.defersPosition && target.metrics.failures == prior.failures + 1)
            try requireWindow(target.metrics.mandatory == prior.mandatory)
            try requireWindow(target.metrics.hits == prior.hits)
        }
        tiny.reset()
        let cancelled = Task { @MainActor in await buffer.presentOpening(first, in: view, viewport: nil) }
        cancelled.cancel()
        let staleOpening = await cancelled.value
        try requireWindow(!staleOpening && layers().isEmpty)
        let opening = await buffer.presentOpening(first, in: view, viewport: nil)
        try requireWindow(opening)
        let front = layers()
        try requireWindow(front.count == 2)
        if CommandLine.arguments.contains("--stability") { try await checkStableSpread(view) }
        let widget = PDFAnnotation(bounds: CGRect(x: 10, y: 10, width: 35, height: 18), forType: .widget, withProperties: nil)
        // A native-only target outside the viewport must not evict the last front.
        try requireWindow(!view.visiblePages.contains(hidden))
        hidden.addAnnotation(widget)
        let rejected = await buffer.presentOpening(hidden, in: view, viewport: nil)
        try requireWindow(!rejected && layers() == front)
        hidden.removeAnnotation(widget)
        window.setContentSize(CGSize(width: 820, height: 680))
        window.center()
        view.layoutSubtreeIfNeeded()
        let rightPage = document.page(at: 1)!
        rightPage.addAnnotation(widget)
        // Cancel after the native transaction was submitted but before its
        // main-actor confirmation. The previous front must remain mounted.
        let pending = Task { @MainActor in
            await buffer.presentOpening(first, in: view, viewport: nil)
        }
        let cancellation = Task { @MainActor in pending.cancel() }
        await cancellation.value
        let stale = await pending.value
        guard !stale, layers() == front else {
            print("Cancelled landing changed the front")
            throw CancellationError()
        }
        view.omitPartner = true
        let incomplete = await buffer.presentOpening(first, in: view, viewport: nil)
        view.omitPartner = false
        guard !incomplete, layers() == front else { throw CancellationError() }
        print("Cancelled and incomplete native spreads preserved the front.")
        try requireWindow(!buffer.stage(first, in: view, viewport: nil) && layers() == front)
        buffer.present(first, in: view, viewport: nil)
        try requireWindow(layers().isEmpty, "A native form must own both halves")
        rightPage.removeAnnotation(widget)
        let note = PDFAnnotation(bounds: CGRect(x: 20, y: 20, width: 60, height: 30), forType: .square, withProperties: nil)
        rightPage.addAnnotation(note)
        buffer.present(first, in: view, viewport: nil)
        try requireWindow(layers().count == 2 && layers()[1].ink?.image != nil)
        rightPage.removeAnnotation(note)
        try checkMutableInk(buffer, first, in: view)
        let mark = PDFAnnotation(bounds: CGRect(x: 30, y: 100, width: 110, height: 14),
                                 forType: .highlight, withProperties: nil)
        mark.color = .yellow
        rightPage.addAnnotation(mark)
        buffer.present(first, in: view, viewport: nil)
        let originalPaper = layers()[1].image!
        let highlighted = layers()[1].ink!.image!
        try requireWindow(highlighted.width < originalPaper.width && highlighted.height < originalPaper.height)
        buffer.present(first, in: view, viewport: nil)
        try requireWindow((layers()[1].ink!.image!) === highlighted)
        buffer.reset()
        let beforeReplay = ReaderPDFRenderScheduler.shared.backgroundOverlayDraws
        await buffer.prepare(first, in: view, viewport: nil)
        buffer.present(first, in: view, viewport: nil)
        let paper = layers()[1].image!
        let replay = layers()[1].ink!.image!
        try requireWindow(ReaderPDFRenderScheduler.shared.backgroundOverlayDraws > beforeReplay)
        let referenceBytes = highlighted.dataProvider!.data! as Data
        let actual = replay.dataProvider!.data! as Data
        try requireWindow(replay.width == highlighted.width && replay.height == highlighted.height)
        try requireWindow(referenceBytes == actual && actual.contains(where: { $0 != 0 }))
        buffer.suspend(keepingPaper: true)
        try requireWindow(layers().isEmpty)
        mark.color = .green
        await buffer.prepare(first, in: view, viewport: nil)
        buffer.present(first, in: view, viewport: nil)
        try requireWindow((layers()[1].image!) === paper)
        try requireWindow((layers()[1].ink!.image!) !== replay)
        rightPage.removeAnnotation(mark)
        buffer.present(first, in: view, viewport: nil)
        try requireWindow(layers()[1].ink == nil)
        buffer.suspend()
        let last = document.page(at: 6)!
        var commits = [Int]()
        buffer.request(document.page(at: 4)!, in: view, viewport: nil) { commits.append(4) }
        buffer.request(last, in: view, viewport: nil) {
            commits.append(6)
            view.go(to: last)
            buffer.present(last, in: view, viewport: nil)
        }
        let deadline = ContinuousClock.now + .seconds(5)
        while buffer.requestedPage != nil && ContinuousClock.now < deadline { await Task.yield() }
        try requireWindow(commits == [6] && layers().count == 2 && front.allSatisfy { $0.host == nil })
        try requireWindow(buffer.defersPosition)
        CATransaction.flush()
        let takeoverDeadline = ContinuousClock.now + .seconds(5)
        while buffer.defersPosition && ContinuousClock.now < takeoverDeadline { await Task.yield() }
        try requireWindow(!buffer.defersPosition && buffer.metrics.total == 1 && buffer.metrics.cancelled == 1 && buffer.metrics.failures == 0)
        // Supersede an already submitted hit within one outer transaction.
        // Both callbacks run after commit. Only the last may publish a position.
        let prior = buffer.metrics
        CATransaction.begin()
        for _ in 0..<2 {
            buffer.request(last, in: view, viewport: nil) {
                buffer.present(last, in: view, viewport: nil)
            }
            try requireWindow(buffer.defersPosition && buffer.requestedPage == nil)
        }
        CATransaction.commit()
        CATransaction.flush()
        let finalDeadline = ContinuousClock.now + .seconds(5)
        while buffer.defersPosition && ContinuousClock.now < finalDeadline { await Task.yield() }
        try requireWindow(buffer.metrics.cancelled == prior.cancelled + 1 && buffer.metrics.total == prior.total + 1)
        try requireWindow(buffer.metrics.hits == prior.hits + 1 && buffer.metrics.failures == 0)
        // Fault injection between submission and confirmation must restore
        // both original layers, including their leases, without a takeover.
        let original = layers()
        let beforeFault = buffer.metrics
        CATransaction.begin()
        buffer.request(last, in: view, viewport: nil) {
            buffer.present(last, in: view, viewport: nil)
        }
        try requireWindow(layers() != original)
        layers().last?.host = nil
        CATransaction.commit()
        CATransaction.flush()
        let failureDeadline = ContinuousClock.now + .seconds(5)
        while buffer.defersPosition && ContinuousClock.now < failureDeadline { await Task.yield() }
        try requireWindow(!buffer.defersPosition && layers() == original && original.count == 2)
        try requireWindow(buffer.metrics.failures == beforeFault.failures + 1 && buffer.metrics.hits == beforeFault.hits)
        // A widget added between admission and staging forces native handoff.
        let beforeWidget = buffer.metrics
        CATransaction.begin()
        buffer.request(last, in: view, viewport: nil) {
            last.addAnnotation(widget)
            view.go(to: last)
            buffer.present(last, in: view, viewport: nil)
        }
        try requireWindow(buffer.defersPosition && buffer.metrics.total == beforeWidget.total)
        CATransaction.commit()
        CATransaction.flush()
        let widgetDeadline = ContinuousClock.now + .seconds(5)
        while buffer.defersPosition && ContinuousClock.now < widgetDeadline { await Task.yield() }
        try requireWindow(!buffer.defersPosition && buffer.metrics.mandatory == beforeWidget.mandatory + 1)
        try requireWindow(buffer.metrics.failures == beforeWidget.failures && buffer.metrics.hits == beforeWidget.hits)
        last.removeAnnotation(widget)
        // A submitted B is not the rollback target until Metal confirms it.
        let middle = document.page(at: 2)!
        let distant = document.page(at: 4)!
        // A burst can straddle both raster preparation and Metal takeover.
        // Repeated key-downs must not displace taps or continue after key-up.
        buffer.reset()
        view.go(to: first)
        let keyOpening = await buffer.presentOpening(first, in: view, viewport: nil)
        try requireWindow(keyOpening)
        var index = 0
        var landed: [Int] = []
        func step(_ forward: Bool) {
            let next = index + (forward ? 2 : -2)
            guard next >= 0, next < document.pageCount, let page = document.page(at: next) else { return }
            buffer.request(page, in: view, viewport: nil) {
                buffer.cancelRequest() // readerDidNavigate during commit
                view.go(to: page)
                buffer.present(page, in: view, viewport: nil)
                landed.append(next)
                index = next
            }
        }
        func settleKey() async throws {
            CATransaction.flush()
            let limit = ContinuousClock.now + .seconds(5)
            while buffer.defersPosition && ContinuousClock.now < limit { await Task.yield() }
            try requireWindow(!buffer.defersPosition && buffer.metrics.current == nil)
        }
        let beforeKeys = buffer.metrics
        for direction in [true, true, false] {
            buffer.pageKey(direction, repeating: false, turn: step)
            buffer.pageKey(true, repeating: true, turn: step)
        }
        for _ in 0..<3 {
            try await settleKey()
            buffer.resumePageKeys(enabled: true, turn: step)
        }
        try requireWindow(landed == [2, 4, 2] && !buffer.defersPosition)
        buffer.pageKey(true, repeating: true, turn: step)
        try await settleKey()
        try requireWindow(landed == [2, 4, 2, 4] && buffer.metrics.total == beforeKeys.total + 4)
        try requireWindow(buffer.metrics.cancelled == beforeKeys.cancelled && buffer.metrics.failures == beforeKeys.failures)
        buffer.pageKey(false, repeating: false, turn: step)
        buffer.pageKey(true, repeating: false, turn: step)
        buffer.cancelRequest()
        try await settleKey()
        buffer.resumePageKeys(enabled: true) { _ in preconditionFailure("Cancelled taps leaked into the next turn") }
        var limiter = ReaderPDFPageBuffer.ScrollLimiter()
        guard let wheel = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 2,
                                  wheel1: -120, wheel2: 3, wheel3: 0) else { throw CancellationError() }
        wheel.setIntegerValueField(.scrollWheelEventMomentumPhase, value: 2)
        guard let momentum = NSEvent(cgEvent: wheel),
              let limited = limiter.limitedWheel(momentum, height: 600, speed: 2) else { throw CancellationError() }
        try requireWindow(momentum.scrollingDeltaY == -120 && limited.scrollingDeltaY == -10)
        try requireWindow(limited.scrollingDeltaX == momentum.scrollingDeltaX && limited.momentumPhase == .changed)
        try requireWindow(buffer.ignoresScrollMomentum(momentum))
        wheel.setIntegerValueField(.scrollWheelEventMomentumPhase, value: 0)
        wheel.setIntegerValueField(.scrollWheelEventScrollPhase, value: 1)
        guard let fresh = NSEvent(cgEvent: wheel) else { throw CancellationError() }
        try requireWindow(!buffer.ignoresScrollMomentum(fresh) && !buffer.ignoresScrollMomentum(momentum))
        print("PDF keyboard burst, reversal, held repeat, cancellation and wheel momentum passed.")
        // Separate taps on a settled viewport must each advance exactly
        // one spread. Cross the display-link idle cutoff in both directions.
        buffer.reset()
        view.go(to: first)
        let reopened = await buffer.presentOpening(first, in: view, viewport: nil)
        try requireWindow(reopened)
        index = 0
        let paced = buffer.metrics
        for target in [2, 4, 6, 4, 2, 0] {
            try await Task.sleep(for: .milliseconds(target == 6 || target == 0 ? 1450 : 800))
            try requireWindow(!builtin || (window.isKeyWindow && window.occlusionState.contains(.visible)),
                              "Lost the foreground during isolated page keys")
            buffer.pageKey(target > index, repeating: false, turn: step)
            try await settleKey()
            try requireWindow(index == target && view.visiblePages.contains { document.index(for: $0) == target })
        }
        try requireWindow(buffer.metrics.total == paced.total + 6 && buffer.metrics.failures == paced.failures
                          && buffer.metrics.cancelled == paced.cancelled)
        print("Six isolated Mac page keys confirmed across idle gaps.")
        // Probe two spreads back directly so the first reverse step cannot
        // mask a cache eviction by scheduling the missing spread again.
        for _ in 0..<2 {
            step(true)
            try await settleKey()
        }
        try requireWindow(index == 4)
        buffer.prefetch(around: distant, in: view, viewport: nil)
        let hitsBeforeReturn = buffer.metrics.hits
        buffer.request(first, in: view, viewport: nil) {
            view.go(to: first)
            buffer.present(first, in: view, viewport: nil)
        }
        try await settleKey()
        try requireWindow(buffer.metrics.hits == hitsBeforeReturn + 1, "Second trailing spread was evicted")
        for fault in ["cancel", "widget", "detach", "overlay", "modified"] {
            buffer.reset()
            view.go(to: first)
            rightPage.addAnnotation(note)
            let background = ReaderPDFRenderScheduler.shared.backgroundOverlayDraws
            let opened = await buffer.presentOpening(first, in: view, viewport: nil)
            try requireWindow(ReaderPDFRenderScheduler.shared.backgroundOverlayDraws > background)
            let stableFront = layers()
            try requireWindow(opened && stableFront.count == 2)
            buffer.refreshVisible(first, in: view)
            try requireWindow(stableFront.allSatisfy { $0.host != nil })
            if fault == "overlay" { middle.addAnnotation(mark) }
            await buffer.prepare(middle, in: view, viewport: nil)
            let before = buffer.metrics
            let attempts = buffer.mountedAttempts
            let accepted = buffer.mountedTurns
            CATransaction.begin()
            buffer.request(middle, in: view, viewport: nil) {
                view.go(to: middle)
                buffer.present(middle, in: view, viewport: nil)
            }
            try requireWindow(buffer.defersPosition && layers() != stableFront)
            if fault == "cancel" {
                try requireWindow(buffer.mountedAttempts == attempts + 1, "Expected mounted navigation")
                buffer.request(distant, in: view, viewport: nil) {
                    view.go(to: distant)
                    buffer.present(distant, in: view, viewport: nil)
                }
                buffer.cancelRequest()
            } else if fault == "widget" {
                middle.addAnnotation(widget)
            } else if fault == "overlay" {
                let tile = layers().first { $0.ink != nil }
                try requireWindow(tile != nil)
                tile?.ink = nil
            } else {
                if fault == "modified" { note.color = .purple }
                layers().last?.host = nil
            }
            CATransaction.commit()
            CATransaction.flush()
            let limit = ContinuousClock.now + .seconds(5)
            while buffer.defersPosition && ContinuousClock.now < limit { await Task.yield() }
            try requireWindow(!buffer.defersPosition && view.currentPage === first)
            try requireWindow(buffer.mountedTurns == accepted, "Rejected draw cannot count as a swap")
            if fault == "modified" {
                try requireWindow(layers().count == 2 && layers() != stableFront)
                let recovered = view.documentView?.layer?.sublayers?.filter { $0.name == "ReaderPDFMetalSpread" }
                try requireWindow(recovered?.count == 1 && recovered?.first?.isHidden == false)
            } else {
                try requireWindow(layers() == stableFront)
            }
            if fault == "overlay" { middle.removeAnnotation(mark) }
            try requireWindow(buffer.metrics.hits == before.hits && buffer.metrics.mandatory == before.mandatory)
            try requireWindow(buffer.metrics.failures == before.failures + (fault == "cancel" ? 0 : 1))
            if fault == "widget" { middle.removeAnnotation(widget) }
            // Adjacent groups may finish first. Look up the right page by
            // geometry rather than assuming the order of async insertions.
            let frame = layers()[1].frame
            func ink() -> AnyObject? {
                layers().first { $0.frame == frame }?.ink?.image as AnyObject?
            }
            let oldInk = ink()
            try requireWindow(oldInk != nil)
            note.color = note.color == .blue ? .red : .blue
            buffer.refreshVisible(first, in: view)
            let editedDeadline = ContinuousClock.now + .seconds(5)
            while (ink() == nil || ink() === oldInk) && ContinuousClock.now < editedDeadline {
                await Task.yield()
            }
            try requireWindow(ink() != nil && ink() !== oldInk)
            rightPage.removeAnnotation(note)
        }
        buffer.reset()
        // A jump has retired the first spread. Prepare it again before testing zoom.
        await buffer.prepare(first, in: view, viewport: nil)
        view.go(to: first)
        buffer.present(first, in: view, viewport: nil)
        view.scaleFactor = 2
        view.layoutSubtreeIfNeeded()
        buffer.scaleChanged(in: view)
        let previous = layers().first!.frame.origin
        await buffer.prepare(first, in: view, viewport: nil)
        buffer.present(first, in: view, viewport: nil)
        // Synthetic 1024 x 512 page at 200%. Move a highlight across
        // tile boundaries without invalidating an unrelated overlay.
        let edge = 512 / (view.scaleFactor * window.backingScaleFactor)
        let a = PDFAnnotation(bounds: CGRect(x: 30, y: 468, width: 40, height: 10),
                              forType: .highlight, withProperties: nil)
        let b = PDFAnnotation(bounds: CGRect(x: 2 * edge + 30, y: 468, width: 40, height: 10),
                              forType: .highlight, withProperties: nil)
        first.addAnnotation(a)
        first.addAnnotation(b)
        buffer.present(first, in: view, viewport: nil)
        let initial = buffer.mountedOverlays.compactMap { $0.2 }
        try requireWindow(initial.count == 2)
        a.bounds.origin.x += edge
        buffer.present(first, in: view, viewport: nil)
        let moved = buffer.mountedOverlays.compactMap { $0.2 }
        try requireWindow(buffer.mountedOverlays.filter { $0.2 != nil }.map { $0.0.region.minX } == [512, 1024])
        try requireWindow(moved.count == 2 && moved.contains { $0 === initial[1] } &&
                          !moved.contains { $0 === initial[0] })
        first.removeAnnotation(a)
        buffer.present(first, in: view, viewport: nil)
        let remaining = buffer.mountedOverlays.compactMap { $0.2 }
        try requireWindow(remaining.count == 1 && remaining.first === initial[1])
        first.removeAnnotation(b)
        buffer.present(first, in: view, viewport: nil)
        try requireWindow(buffer.mountedOverlays.allSatisfy { $0.2 == nil })
        let tiles = layers()
        try requireWindow(tiles.count > 2 && tiles.allSatisfy { $0.image != nil })
        try requireWindow(tiles[0].frame.origin == previous)
        try requireWindow(tiles[0].frame.maxX == tiles[1].frame.minX)
        func checkPixelGrid(_ layers: [ReaderPDFPageBuffer.Tile]) throws {
            guard let host = view.documentView, !layers.isEmpty else { throw CancellationError() }
            for layer in layers {
                let frame = host.convertToBacking(layer.frame)
                guard let bitmap = layer.image,
                      abs(frame.minX - frame.minX.rounded()) < 0.001,
                      abs(frame.minY - frame.minY.rounded()) < 0.001,
                      frame.width <= CGFloat(bitmap.width) + 0.001, frame.height <= CGFloat(bitmap.height) + 0.001,
                      CGFloat(bitmap.width) - frame.width <= 4.001, CGFloat(bitmap.height) - frame.height <= 4.001 else {
                    print("Buffered tile off pixel grid", frame)
                    throw CancellationError()
                }
            }
        }
        try checkPixelGrid(tiles)
        // Pan within the first page. Some tiles leave, others must keep
        // their existing layers while the newly exposed strip is rendered.
        let clip = view.documentView!.enclosingScrollView!.contentView
        let origin = tiles[0].frame.origin
        clip.scroll(to: CGPoint(x: origin.x + clip.bounds.width * 0.6, y: origin.y))
        buffer.refreshVisible(first, in: view)
        let panDeadline = ContinuousClock.now + .seconds(5)
        while layers() == tiles && ContinuousClock.now < panDeadline { await Task.yield() }
        let panned = layers()
        try checkPixelGrid(panned)
        try requireWindow(tiles.contains { $0.host == nil })
        try requireWindow(panned.contains { layer in tiles.contains { $0 === layer } })
        try requireWindow(panned.contains { layer in !tiles.contains { $0 === layer } })
        buffer.reset()
        await Task.yield()
        try requireWindow(layers().isEmpty)
        // Several spreads can be visible at the same time. A widget in the
        // second spread must not remove or delay the surrounding cached groups.
        view.scaleFactor = 0.25
        view.go(to: first)
        view.layoutSubtreeIfNeeded()
        // Wait for PDFKit to discard the previous zoom's visible-page list.
        // At this scale all eight pages fit in the test window.
        let layoutDeadline = ContinuousClock.now + .seconds(5)
        while view.visiblePages.count != document.pageCount && ContinuousClock.now < layoutDeadline {
            await Task.yield()
        }
        let groups = Set(view.visiblePages.map { document.index(for: $0) / 2 })
        try requireWindow(groups == Set(0..<4))
        let formPage = document.page(at: 2)!
        formPage.addAnnotation(widget)
        buffer.refreshVisible(first, in: view)
        let expected = (groups.count - 1) * 2
        let scrollDeadline = ContinuousClock.now + .seconds(5)
        while layers().count < expected && ContinuousClock.now < scrollDeadline { await Task.yield() }
        let stable = Set(layers().map(ObjectIdentifier.init))
        let batches = buffer.metrics.entries
        try requireWindow(stable.count == expected)
        buffer.refreshVisible(formPage, in: view)
        try requireWindow(Set(layers().map(ObjectIdentifier.init)) == stable && buffer.metrics.entries == batches)
        formPage.removeAnnotation(widget)
        buffer.refreshVisible(first, in: view)
        let returnDeadline = ContinuousClock.now + .seconds(5)
        while layers().count < expected + 2 && ContinuousClock.now < returnDeadline { await Task.yield() }
        try requireWindow(layers().count == expected + 2 && stable.isSubset(of: Set(layers().map(ObjectIdentifier.init))))
        formPage.addAnnotation(widget)
        buffer.refreshVisible(formPage, in: view)
        try requireWindow(Set(layers().map(ObjectIdentifier.init)) == stable)
        let native = await buffer.prepare(formPage, in: view, viewport: nil)
        try requireWindow(native == .native)
        formPage.removeAnnotation(widget)
        rightPage.addAnnotation(mark)
        buffer.refreshVisible(first, in: view)
        let markDeadline = ContinuousClock.now + .seconds(5)
        while !layers().contains(where: { $0.ink?.image != nil }) && ContinuousClock.now < markDeadline {
            await Task.yield()
        }
        try requireWindow(layers().filter { $0.ink?.image != nil }.count == 1)
        rightPage.removeAnnotation(mark)
        buffer.refreshVisible(first, in: view)
        try requireWindow(layers().allSatisfy { $0.ink == nil })
        // Replacing two rows while other rows wait must not starve them.
        func canvasCount() -> Int {
            view.documentView?.layer?.sublayers?.filter { $0.name == "ReaderPDFMetalSpread" }.count ?? 0
        }
        let drain = ContinuousClock.now + .seconds(5)
        while canvasCount() != groups.count && ContinuousClock.now < drain {
            try await Task.sleep(for: .milliseconds(5))
        }
        try requireWindow(canvasCount() == groups.count, "Missing Metal canvas after rapid row replacement")
        buffer.suspend()
        try requireWindow(canvasCount() == 0, "Detached viewport retained a canvas")
        try requireWindow(layers().isEmpty)
        buffer.refreshVisible(first, in: view)
        buffer.setEnabled(false)
        await Task.yield()
        try requireWindow(layers().isEmpty)
        if CommandLine.arguments.contains("--motion") {
            buffer.setEnabled(true)
            view.scaleFactor = 0.35
            view.go(to: first)
            view.layoutSubtreeIfNeeded()
            guard await buffer.presentOpening(first, in: view, viewport: nil) else { throw CancellationError() }
            try await checkMovingSpread(view, buffer: buffer)
        }
        print("Native window spread, superseded navigation, tiled zoom and native interaction passed.")
    }
    #endif
}

#if os(iOS)
@main
final class ReaderPDFTestApp: UIResponder, UIApplicationDelegate {
    func application(_ application: UIApplication, configurationForConnecting session: UISceneSession,
                     options: UIScene.ConnectionOptions) -> UISceneConfiguration {
        let configuration = UISceneConfiguration(name: nil, sessionRole: session.role)
        configuration.delegateClass = ReaderPDFTestScene.self
        return configuration
    }
}

private final class MetalBenchmarkHost: UIView {
    override class var layerClass: AnyClass { CAMetalLayer.self }
}

final class ReaderPDFTestScene: UIResponder, UIWindowSceneDelegate {
    var window: UIWindow?
    func scene(_ scene: UIScene, willConnectTo session: UISceneSession, options: UIScene.ConnectionOptions) {
        guard let scene = scene as? UIWindowScene else { return }
        let window = UIWindow(windowScene: scene)
        let controller = UIViewController()
        if ReaderPDFRenderingTests.rootMetal { controller.view = MetalBenchmarkHost() }
        window.rootViewController = controller
        self.window = window
        window.makeKeyAndVisible()
    }

    private var started = false

    func sceneDidBecomeActive(_ scene: UIScene) {
        guard !started else { return }
        started = true
        Task { @MainActor in
            do {
                UIApplication.shared.isIdleTimerDisabled = true
                defer { UIApplication.shared.isIdleTimerDisabled = false }
                try await ReaderPDFRenderingTests.main()
                print("PDF_DEVICE_TESTS_PASS")
            } catch {
                print("PDF_DEVICE_TESTS_FAIL", error)
            }
            fflush(nil)
        }
    }
}

extension ReaderPDFRenderingTests {
    @MainActor
    static func deviceCheck(_ document: PDFDocument) async throws {
        guard let app = UIApplication.shared.connectedScenes.first?.delegate as? ReaderPDFTestScene,
              let host = app.window?.rootViewController?.view else { preconditionFailure("Missing test window") }
        var frame = host.bounds
        if CommandLine.arguments.contains("--motion") {
            // Keep scroll travel even on a portrait iPad where all rows fit.
            frame.size.height = min(frame.height, frame.width * 0.45)
        }
        let view = PDFView(frame: frame)
        host.addSubview(view)
        view.displayMode = .twoUpContinuous
        view.displaysAsBook = false
        view.autoScales = false
        view.document = document
        view.scaleFactor = min(view.bounds.width / 2100, view.bounds.height / 540)
        view.layoutIfNeeded()
        let buffer = ReaderPDFPageBuffer()
        defer { buffer.reset() }
        func count() -> Int {
            buffer.mountedTiles.filter { $0.image != nil }.count
        }
        let confirmed = await buffer.presentOpening(document.page(at: 0)!, in: view, viewport: nil)
        try requireWindow(confirmed && count() == 2)
        if CommandLine.arguments.contains("--stability") { try await checkStableSpread(view) }
        if CommandLine.arguments.contains("--motion") {
            try await checkMovingSpread(view, buffer: buffer)
            buffer.suspend()
        }
        for i in [0, 2, 4, 2, 6, 0] {
            let page = document.page(at: i)!
            await buffer.prepare(page, in: view, viewport: nil)
            guard view.window != nil else { throw CancellationError() }
            view.go(to: page)
            view.layoutIfNeeded()
            let shown = await buffer.presentOpening(page, in: view, viewport: nil)
            try requireWindow(shown && count() == 2)
            await Task.yield()
        }
        print("iPad canvas reuses", buffer.reusedCanvases)
        try requireWindow(buffer.reusedCanvases > 0)
        buffer.suspend()
        try requireWindow(count() == 0)
        buffer.refreshVisible(document.page(at: 0)!, in: view)
        let deadline = ContinuousClock.now + .seconds(5)
        while count() < 2 && ContinuousClock.now < deadline { await Task.yield() }
        try requireWindow(count() >= 2 && count().isMultiple(of: 2))
        buffer.reset()
        let first = document.page(at: 0)!
        let mark = PDFAnnotation(bounds: CGRect(x: 30, y: 100, width: 110, height: 14),
                                 forType: .highlight, withProperties: nil)
        mark.color = .yellow
        first.addAnnotation(mark)
        let prior = ReaderPDFRenderScheduler.shared.backgroundOverlayDraws
        await buffer.prepare(first, in: view, viewport: nil)
        buffer.present(first, in: view, viewport: nil)
        try requireWindow(count() == 2 && ReaderPDFRenderScheduler.shared.backgroundOverlayDraws > prior)
        try requireWindow(buffer.mountedTiles.contains { $0.ink?.image != nil })
        first.removeAnnotation(mark)
        buffer.reset()
        await buffer.prepare(first, in: view, viewport: nil)
        try checkMutableInk(buffer, first, in: view)
        buffer.reset()
        let native = ReaderPDFPageBuffer()
        first.addAnnotation(PDFAnnotation(bounds: CGRect(x: 10, y: 10, width: 35, height: 18),
                                          forType: .widget, withProperties: nil))
        var callbacks = 0
        native.request(first, in: view, viewport: nil) {
            callbacks += 1
            native.present(first, in: view, viewport: nil)
        }
        let nativeDeadline = ContinuousClock.now + .seconds(5)
        while native.defersPosition && ContinuousClock.now < nativeDeadline { await Task.yield() }
        try requireWindow(callbacks == 1 && native.metrics.mandatory == 1 && count() == 0)
        print("iPad background markup and form interaction routing passed.")
        print("iPad native PDFView complete spread and continuous scroll passed.")
    }
}
#endif
