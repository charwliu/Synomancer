import PDFKit
#if os(iOS)
import UIKit
#endif

/// See docs/PDFRenderingImplementation.md for the standalone test commands.
#if !os(iOS)
@main
#endif
struct ReaderPDFRenderingTests {
    @MainActor
    static func main() async throws {
        #if PDF_RENDER_WINDOW && os(macOS)
        if CommandLine.arguments.dropFirst().first == "--benchmark" {
            precondition(CommandLine.arguments.count == 3, "Expected --benchmark fixture.pdf")
            try await benchmark(URL(fileURLWithPath: CommandLine.arguments[2]))
            return
        }
        #endif
        let suite = "PDFRenderingTests." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defaults.set(false, forKey: "ReaderPDFNativeOnly")
        defaults.set(false, forKey: "ReaderPDFRenderingV1")
        precondition(ReaderPDFPageBuffer.make(defaults: defaults) is ReaderPDFLegacyPageBuffer)
        defaults.set(true, forKey: "ReaderPDFRenderingV1")
        precondition(ReaderPDFPageBuffer.make(defaults: defaults) is ReaderPDFPageBuffer)
        defaults.removePersistentDomain(forName: suite)
        checkMetrics()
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
        try await ReaderPDFMetalTests.run([scheduler.image(left)!, scheduler.image(right)!])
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
        #if PDF_RENDER_WINDOW && os(macOS)
        await windowCheck(document)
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
        precondition(stats.hitRate == nil && stats.fallbackRate == nil && stats.readyRate == nil && stats.overallRate == 0)
        for i in 0..<80 {
            let id = stats.begin(mandatory: false, ready: i < 76)
            stats.finish(id, (72..<76).contains(i) ? .native : .buffered)
            stats.finish(id, .failed)
        }
        let obsolete = stats.begin(mandatory: false, ready: true)
        let latest = stats.begin(mandatory: false, ready: true)
        stats.finish(obsolete, .buffered)
        stats.finish(latest, .cancelled)
        precondition(stats.total == 100 && stats.cancelled == 2 && stats.residentFallbacks == 4)
        precondition(stats.readyRate == 0.95 && stats.hitRate == 0.9 && stats.overallRate == 0.72 && stats.fallbackRate == 0.05)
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
        precondition(completed == [0, 5, 4] && scheduler.draws == 3 && expirations == 1)
        scheduler.holdUntilRemoved(first)
        scheduler.close(session, owner: owner)
        precondition(scheduler.used == page(0).bytes && scheduler.isActive(first))
        scheduler.release(first)
        scheduler.release(first)
        precondition(scheduler.used == 0 && scheduler.peak <= scheduler.limit)
        print("Shared ticket replacement, cancellation, deadline order and background resumption passed.")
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

    #if PDF_RENDER_WINDOW && os(macOS)
    /// Measure request to transaction submission, independently of PDFKit's
    /// draw callbacks. Run one fixture per process for peak RSS comparisons.
    @MainActor
    static func benchmark(_ url: URL) async throws {
        _ = NSApplication.shared
        guard let document = PDFDocument(url: url), document.pageCount >= 298 else {
            preconditionFailure("Expected the text-300 or scan-500 fixture")
        }
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 1050, height: 740),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let view = PDFView(frame: window.contentView!.bounds)
        window.contentView = view
        view.document = document
        view.displayMode = .twoUpContinuous
        view.displaysAsBook = false
        view.autoScales = false
        let size = document.page(at: 0)!.bounds(for: .cropBox).size
        view.scaleFactor = min(500 / size.width, 700 / size.height)
        window.orderFrontRegardless()
        view.layoutSubtreeIfNeeded()
        let buffer = ReaderPDFPageBuffer()
        defer { buffer.reset(); window.close() }
        print(url.lastPathComponent, document.pageCount, window.backingScaleFactor, view.scaleFactor)
        for mode in ["sequential", "jump", "reverse"] {
            buffer.reset()
            var baseline = buffer.metrics
            var times: [Double] = []
            var hits = 0
            var complete = 0
            for index in 0..<103 {
                if index == 3 { baseline = buffer.metrics }
                let spread = switch mode {
                case "jump": (index * 43 + 17) % 149
                case "reverse": 102 - index
                default: index
                }
                let page = document.page(at: spread * 2)!
                let start = CACurrentMediaTime()
                var synchronous = true
                let (latency, hit): (Double, Bool) = await withCheckedContinuation { continuation in
                    buffer.request(page, in: view, viewport: nil) {
                        CATransaction.begin()
                        CATransaction.setDisableActions(true)
                        view.go(to: page)
                        buffer.present(page, in: view, viewport: nil)
                        CATransaction.commit()
                        continuation.resume(returning: ((CACurrentMediaTime() - start) * 1000, synchronous))
                    }
                    synchronous = false
                }
                let layers = view.documentView?.layer?.sublayers?.filter {
                    $0.name == "ReaderPDFBufferedPage" && $0.contents != nil
                }
                if index >= 3 {
                    times.append(latency)
                    if layers?.count == 2 {
                        complete += 1
                        if hit { hits += 1 }
                    }
                }
                try await Task.sleep(for: mode == "jump" ? .milliseconds(8) : .milliseconds(120))
            }
            times.sort()
            print(mode, "P50", times[49], "P95", times[94], "P99", times[98],
                  "sync", hits, "complete", complete)
            let result = buffer.metrics
            print("N", result.total - baseline.total, "M", result.mandatory - baseline.mandatory,
                  "R", result.resident - baseline.resident, "H", result.hits - baseline.hits,
                  "F", result.fallbacks - baseline.fallbacks, "cancelled", result.cancelled - baseline.cancelled,
                  "pending", result.current == nil ? 0 : 1)
            precondition(complete == times.count, "Incomplete buffered spread")
        }
    }

    @MainActor
    static func windowCheck(_ document: PDFDocument) async {
        _ = NSApplication.shared
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 820, height: 680),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let view = PDFView(frame: window.contentView!.bounds)
        window.contentView = view
        view.document = document
        view.displayMode = .twoUpContinuous
        view.displaysAsBook = false
        view.autoScales = false
        view.scaleFactor = 0.35
        window.orderFrontRegardless()
        view.layoutSubtreeIfNeeded()
        let buffer = ReaderPDFPageBuffer()
        defer { buffer.reset(); window.close() }
        func layers() -> [CALayer] {
            view.documentView?.layer?.sublayers?.filter { $0.name == "ReaderPDFBufferedPage" } ?? []
        }
        let first = document.page(at: 0)!
        // The shipping renderer has no live-tile refresh. A scale notification
        // must drop its old layers and request a fresh prefetch exactly once.
        let legacy: any ReaderPDFPageBuffering = ReaderPDFLegacyPageBuffer()
        await legacy.prepare(first, in: view, viewport: nil)
        legacy.present(first, in: view, viewport: nil)
        precondition(layers().count == 2)
        var prefetches = 0
        legacy.scaleChanged(in: view) {
            precondition(layers().isEmpty)
            prefetches += 1
        }
        precondition(prefetches == 1)
        legacy.reset()
        let cancelled = Task { @MainActor in await buffer.presentOpening(first, in: view, viewport: nil) }
        cancelled.cancel()
        let staleOpening = await cancelled.value
        precondition(!staleOpening && layers().isEmpty)
        let opening = await buffer.presentOpening(first, in: view, viewport: nil)
        precondition(opening)
        let front = layers()
        precondition(front.count == 2)
        let widget = PDFAnnotation(bounds: CGRect(x: 10, y: 10, width: 35, height: 18), forType: .widget, withProperties: nil)
        let rightPage = document.page(at: 1)!
        rightPage.addAnnotation(widget)
        buffer.present(first, in: view, viewport: nil)
        precondition(layers().isEmpty, "A native form must own both halves")
        rightPage.removeAnnotation(widget)
        let note = PDFAnnotation(bounds: CGRect(x: 20, y: 20, width: 60, height: 30), forType: .square, withProperties: nil)
        rightPage.addAnnotation(note)
        buffer.present(first, in: view, viewport: nil)
        precondition(layers().count == 2 && layers()[1].sublayers?.first?.contents != nil)
        rightPage.removeAnnotation(note)
        let mark = PDFAnnotation(bounds: CGRect(x: 30, y: 100, width: 110, height: 14),
                                 forType: .highlight, withProperties: nil)
        mark.color = .yellow
        rightPage.addAnnotation(mark)
        buffer.present(first, in: view, viewport: nil)
        let originalPaper = layers()[1].contents as! CGImage
        let highlighted = layers()[1].sublayers!.first!.contents as! CGImage
        precondition(highlighted.width < originalPaper.width && highlighted.height < originalPaper.height)
        buffer.present(first, in: view, viewport: nil)
        precondition((layers()[1].sublayers!.first!.contents as! CGImage) === highlighted)
        buffer.reset()
        let beforeReplay = ReaderPDFRenderScheduler.shared.backgroundOverlayDraws
        await buffer.prepare(first, in: view, viewport: nil)
        buffer.present(first, in: view, viewport: nil)
        let paper = layers()[1].contents as! CGImage
        let replay = layers()[1].sublayers!.first!.contents as! CGImage
        precondition(ReaderPDFRenderScheduler.shared.backgroundOverlayDraws > beforeReplay)
        let referenceBytes = highlighted.dataProvider!.data! as Data
        let actual = replay.dataProvider!.data! as Data
        precondition(replay.width == highlighted.width && replay.height == highlighted.height)
        precondition(referenceBytes == actual && actual.contains(where: { $0 != 0 }))
        buffer.suspend(keepingPaper: true)
        precondition(layers().isEmpty)
        mark.color = .green
        await buffer.prepare(first, in: view, viewport: nil)
        buffer.present(first, in: view, viewport: nil)
        precondition((layers()[1].contents as! CGImage) === paper)
        precondition((layers()[1].sublayers!.first!.contents as! CGImage) !== replay)
        rightPage.removeAnnotation(mark)
        buffer.present(first, in: view, viewport: nil)
        precondition(layers()[1].sublayers?.isEmpty != false)
        buffer.suspend()
        let last = document.page(at: 6)!
        var commits = [Int]()
        buffer.request(document.page(at: 4)!, in: view, viewport: nil) { commits.append(4) }
        buffer.request(last, in: view, viewport: nil) {
            commits.append(6)
            buffer.present(last, in: view, viewport: nil)
        }
        let deadline = ContinuousClock.now + .seconds(5)
        while buffer.requestedPage != nil && ContinuousClock.now < deadline { await Task.yield() }
        precondition(commits == [6] && layers().count == 2 && front.allSatisfy { $0.superlayer == nil })
        precondition(buffer.defersPosition)
        CATransaction.flush()
        let takeoverDeadline = ContinuousClock.now + .seconds(5)
        while buffer.defersPosition && ContinuousClock.now < takeoverDeadline { await Task.yield() }
        precondition(!buffer.defersPosition && buffer.metrics.total == 1 && buffer.metrics.cancelled == 1 && buffer.metrics.failures == 0)
        // Supersede an already submitted hit within one outer transaction.
        // Both callbacks run after commit. Only the last may publish a position.
        let prior = buffer.metrics
        CATransaction.begin()
        for _ in 0..<2 {
            buffer.request(last, in: view, viewport: nil) {
                buffer.present(last, in: view, viewport: nil)
            }
            precondition(buffer.defersPosition && buffer.requestedPage == nil)
        }
        CATransaction.commit()
        CATransaction.flush()
        let finalDeadline = ContinuousClock.now + .seconds(5)
        while buffer.defersPosition && ContinuousClock.now < finalDeadline { await Task.yield() }
        precondition(buffer.metrics.cancelled == prior.cancelled + 1 && buffer.metrics.total == prior.total + 1)
        precondition(buffer.metrics.hits == prior.hits + 1 && buffer.metrics.failures == 0)
        // Fault injection between submission and confirmation must restore
        // both original layers, including their leases, without a takeover.
        let original = layers()
        let beforeFault = buffer.metrics
        CATransaction.begin()
        buffer.request(last, in: view, viewport: nil) {
            buffer.present(last, in: view, viewport: nil)
        }
        precondition(layers() != original)
        layers().last?.removeFromSuperlayer()
        CATransaction.commit()
        CATransaction.flush()
        let failureDeadline = ContinuousClock.now + .seconds(5)
        while buffer.defersPosition && ContinuousClock.now < failureDeadline { await Task.yield() }
        precondition(!buffer.defersPosition && layers() == original && original.count == 2)
        precondition(buffer.metrics.failures == beforeFault.failures + 1 && buffer.metrics.hits == beforeFault.hits)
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
        let tiles = layers()
        precondition(tiles.count > 2 && tiles.allSatisfy { $0.contents != nil })
        precondition(tiles[0].frame.origin == previous)
        precondition(tiles[0].frame.maxX == tiles[1].frame.minX)
        // Pan within the first page. Some tiles leave, others must keep
        // their existing layers while the newly exposed strip is rendered.
        let clip = view.documentView!.enclosingScrollView!.contentView
        let origin = tiles[0].frame.origin
        clip.scroll(to: CGPoint(x: origin.x + clip.bounds.width * 0.6, y: origin.y))
        buffer.refreshVisible(first, in: view)
        let panDeadline = ContinuousClock.now + .seconds(5)
        while layers() == tiles && ContinuousClock.now < panDeadline { await Task.yield() }
        let panned = layers()
        precondition(tiles.contains { $0.superlayer == nil })
        precondition(panned.contains { layer in tiles.contains { $0 === layer } })
        precondition(panned.contains { layer in !tiles.contains { $0 === layer } })
        buffer.reset()
        await Task.yield()
        precondition(layers().isEmpty)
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
        precondition(groups == Set(0..<4))
        let formPage = document.page(at: 2)!
        formPage.addAnnotation(widget)
        buffer.refreshVisible(first, in: view)
        let expected = (groups.count - 1) * 2
        let scrollDeadline = ContinuousClock.now + .seconds(5)
        while layers().count < expected && ContinuousClock.now < scrollDeadline { await Task.yield() }
        let stable = Set(layers().map(ObjectIdentifier.init))
        let batches = buffer.metrics.entries
        precondition(stable.count == expected)
        buffer.refreshVisible(formPage, in: view)
        precondition(Set(layers().map(ObjectIdentifier.init)) == stable && buffer.metrics.entries == batches)
        formPage.removeAnnotation(widget)
        buffer.refreshVisible(first, in: view)
        let returnDeadline = ContinuousClock.now + .seconds(5)
        while layers().count < expected + 2 && ContinuousClock.now < returnDeadline { await Task.yield() }
        precondition(layers().count == expected + 2 && stable.isSubset(of: Set(layers().map(ObjectIdentifier.init))))
        formPage.addAnnotation(widget)
        buffer.refreshVisible(formPage, in: view)
        precondition(Set(layers().map(ObjectIdentifier.init)) == stable)
        let native = await buffer.prepare(formPage, in: view, viewport: nil)
        precondition(native == .native)
        formPage.removeAnnotation(widget)
        rightPage.addAnnotation(mark)
        buffer.refreshVisible(first, in: view)
        let markDeadline = ContinuousClock.now + .seconds(5)
        while !layers().contains(where: { $0.sublayers?.first?.contents != nil }) && ContinuousClock.now < markDeadline {
            await Task.yield()
        }
        precondition(layers().filter { $0.sublayers?.first?.contents != nil }.count == 1)
        rightPage.removeAnnotation(mark)
        buffer.refreshVisible(first, in: view)
        precondition(layers().allSatisfy { $0.sublayers?.isEmpty != false })
        buffer.suspend()
        precondition(layers().isEmpty)
        buffer.refreshVisible(first, in: view)
        buffer.setEnabled(false)
        await Task.yield()
        precondition(layers().isEmpty)
        print("Native window spread, superseded navigation, tiled zoom and native fallback passed.")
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

final class ReaderPDFTestScene: UIResponder, UIWindowSceneDelegate {
    var window: UIWindow?
    func scene(_ scene: UIScene, willConnectTo session: UISceneSession, options: UIScene.ConnectionOptions) {
        guard let scene = scene as? UIWindowScene else { return }
        let window = UIWindow(windowScene: scene)
        window.rootViewController = UIViewController()
        self.window = window
        window.makeKeyAndVisible()
        Task { @MainActor in
            do {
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
        let view = PDFView(frame: host.bounds)
        host.addSubview(view)
        view.displayMode = .twoUpContinuous
        view.displaysAsBook = false
        view.autoScales = false
        view.document = document
        view.scaleFactor = min(host.bounds.width / 2100, host.bounds.height / 540)
        view.layoutIfNeeded()
        let buffer = ReaderPDFPageBuffer()
        defer { buffer.reset() }
        func count() -> Int {
            view.documentView?.layer.sublayers?.filter { $0.name == "ReaderPDFBufferedPage" && $0.contents != nil }.count ?? 0
        }
        let confirmed = await buffer.presentOpening(document.page(at: 0)!, in: view, viewport: nil)
        precondition(confirmed && count() == 2)
        for i in [0, 2, 4, 2, 6, 0] {
            let page = document.page(at: i)!
            await buffer.prepare(page, in: view, viewport: nil)
            guard view.window != nil else { throw CancellationError() }
            view.go(to: page)
            view.layoutIfNeeded()
            buffer.present(page, in: view, viewport: nil)
            precondition(count() == 2)
            await Task.yield()
        }
        buffer.suspend()
        precondition(count() == 0)
        buffer.refreshVisible(document.page(at: 0)!, in: view)
        let deadline = ContinuousClock.now + .seconds(5)
        while count() < 2 && ContinuousClock.now < deadline { await Task.yield() }
        precondition(count() >= 2 && count().isMultiple(of: 2))
        buffer.reset()
        let first = document.page(at: 0)!
        let mark = PDFAnnotation(bounds: CGRect(x: 30, y: 100, width: 110, height: 14),
                                 forType: .highlight, withProperties: nil)
        mark.color = .yellow
        first.addAnnotation(mark)
        defer { first.removeAnnotation(mark) }
        let prior = ReaderPDFRenderScheduler.shared.backgroundOverlayDraws
        await buffer.prepare(first, in: view, viewport: nil)
        buffer.present(first, in: view, viewport: nil)
        precondition(count() == 2 && ReaderPDFRenderScheduler.shared.backgroundOverlayDraws > prior)
        precondition(view.documentView?.layer.sublayers?.contains {
            $0.name == "ReaderPDFBufferedPage" && $0.sublayers?.first?.contents != nil
        } == true)
        buffer.reset()
        let native = ReaderPDFPageBuffer(nativeOnly: true)
        var callbacks = 0
        native.request(first, in: view, viewport: nil) {
            callbacks += 1
            native.present(first, in: view, viewport: nil)
        }
        precondition(callbacks == 1 && native.metrics.mandatory == 1 && count() == 0)
        print("iPad background markup and native-only routing passed.")
        print("iPad native PDFView complete spread and continuous scroll passed.")
    }
}
#endif
