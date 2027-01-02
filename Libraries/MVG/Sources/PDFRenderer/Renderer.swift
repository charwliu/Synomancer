import CoreGraphics
import Foundation
import Metal
import os
@_spi(Rendering) import GraphicsCore
@_spi(PDFReplay) @_spi(PDFImage) import MVG
@_exported import PDFCore
@_spi(PDFRendering) import PDFCore

/// One immutable document revision per renderer. Page numbers start at one.
public actor PDFMetalDocument {
    // Device discovery is serialized on a background worker, never under
    // the handoff lock. A failed discovery can be retried by a later open.
    private static let device = OSAllocatedUnfairLock(initialState: nil as (any MTLDevice)?)
    private static let standby = OSAllocatedUnfairLock(initialState: nil as Task<MVGRenderer, Error>?)

    private static func renderingDevice() throws -> any MTLDevice {
        try device.withLock { cached -> any MTLDevice in
            if let cached { return cached }
            #if os(macOS)
            // Avoid default-device policy discovery only when there is
            // exactly one choice. Respect system policy on multi-GPU Macs.
            let devices = MTLCopyAllDevices()
            if devices.count == 1, !devices[0].isHeadless, !devices[0].isRemovable {
                cached = devices[0]
                return devices[0]
            }
            #endif
            guard let found = MTLCreateSystemDefaultDevice() else { throw MVGError.deviceMismatch }
            cached = found
            return found
        }
    }

    // The launcher only warms immutable states, never a queue or a page.
    // A failed speculative load is retried by the normal throwing draw path.
    @_spi(Startup) public static func prewarmPipelines() {
        Task.detached(priority: .utility) {
            try? MVGRenderer.preparePDFTextPipelines(device: renderingDevice())
        }
    }

    private static func makeDriver() -> Task<MVGRenderer, Error> {
        Task.detached(priority: .userInitiated) {
            let metal = try renderingDevice()
            try Task.checkCancellation()
            #if os(macOS)
            let supportsLargePages = true
            #elseif os(iOS)
            // A full transparency pass can cost less than reinterpreting
            // several smaller regions after a budget failure.
            let supportsLargePages = ProcessInfo.processInfo.physicalMemory >= (8 << 30)
                && metal.recommendedMaxWorkingSetSize >= (1 << 30)
            #else
            let supportsLargePages = false
            #endif
            let driver: MVGRenderer
            if supportsLargePages {
                let budget = try MVGBudget(cpuBytes: 256 << 20, gpuBytes: 1 << 30, inFlight: 3)
                driver = try MVGRenderer(device: metal, budget: budget)
            } else {
                driver = try MVGRenderer(device: metal)
            }
            driver.startPDFQueue()
            return driver
        }
    }

    /// Start before opening the PDF in the reader. Only one
    /// unclaimed renderer may be retained. It has no document or page data.
    public static func prewarm() {
        standby.withLock { if $0 == nil { $0 = makeDriver() } }
    }

    package static func waitForPrewarm() async throws {
        prewarm()
        let task = standby.withLock { $0 }
        if let task { try await task.value.waitForPDFPipelines() }
    }

    let document: PDFDocumentRef
    private var startup: Task<MVGRenderer, Error>?
    var startedMetal: Bool { startup != nil }

    private var driverTask: Task<MVGRenderer, Error> {
        if let startup { return startup }
        let task = Self.acquireDriver()
        startup = task
        return task
    }
    private let fonts = PageFontCache()
    private let imageSource: PageImageSource
    private struct Key: Equatable {
        let page: Int
        let box: Int
        let angle: Int32
        let pixels: CGSize
        let annotations: AnnotationMode
        let displayZoom: Double?
        let excluding: Int?
    }
    private struct Window {
        let key: Key
        let scene: CompiledScene?
        let coverage: CGRect
        let sceneBytes: Int?
        let work: PreparedScene
        var compactFullPage: Bool {
            scene == nil && coverage == CGRect(origin: .zero, size: key.pixels)
        }
        var bytes: Int? { sceneBytes.map { $0 + work.pdfWindowBytes } }
    }

    // One working window plus recent neighbours. Keep separate regions of
    // a page for backtracking, but do not pin obsolete zooms or revisions.
    private var windows = [Window]()
    private var windowLimit = 32 << 20

    // When switching to strips, save at most the last fitted text spread.
    // Direct text owns only the prepared atlas data, no images or recording.
    // Never keep an output texture or displace a scrolling window for it.
    private var fittedSpread = [Window]()
    private func saveFittedSpread() {
        guard windows.last?.compactFullPage == true else { return }
        fittedSpread.removeAll(keepingCapacity: true)
        for item in windows.reversed().prefix(2) {
            guard item.compactFullPage, item.work.isDirectPDFText,
                  item.work.pdfWindowBytes <= 5 << 19,
                  let bytes = item.bytes, bytes <= windowLimit else { break }
            fittedSpread.append(item)
        }
        windows.removeLast(fittedSpread.count)
    }

    private func trimSpread() {
        guard !fittedSpread.isEmpty else { return }
        var remaining = windowLimit
        for item in windows { remaining -= item.bytes ?? windowLimit }
        for (i, item) in fittedSpread.enumerated() {
            remaining -= item.work.pdfWindowBytes
            if remaining < 0 {
                fittedSpread.removeSubrange(i...)
                break
            }
        }
    }

    // Only keys survive eviction. A short reversal can justify one or
    // two extra fitted pages, while a scan of new pages stays at two.
    private var recentFits = [Key]()
    @discardableResult
    private func touchFit(_ key: Key) -> Int {
        let limit: Int
        if let index = recentFits.firstIndex(of: key) {
            limit = min(4, max(2, recentFits.count - index))
            recentFits.remove(at: index)
        } else {
            limit = 2
            if recentFits.count == 16 { recentFits.removeFirst() }
        }
        recentFits.append(key)
        return limit
    }

    private func remember(_ item: Window) {
        defer { trimSpread() }
        fittedSpread.removeAll { $0.key.page == item.key.page && $0.key != item.key }
        windows.removeAll {
            $0.bytes == nil || ($0.key.page == item.key.page &&
                ($0.key != item.key || $0.work.request.region == item.work.request.region))
        }
        guard let bytes = item.bytes, bytes <= windowLimit else {
            // The active request still benefits from exact repeats.
            fittedSpread.removeAll()
            windows = [item]
            return
        }
        if item.compactFullPage {
            let limit = touchFit(item.key)
            // Apply the extra prepared-work budget only above one spread.
            // The full recording estimate below remains authoritative.
            var count = 1
            var cost = item.work.pdfWindowBytes
            for i in windows.indices.reversed() where windows[i].compactFullPage {
                cost += windows[i].work.pdfWindowBytes
                count += 1
                if count > limit || (count > 2 && cost > 10 << 20) {
                    windows.remove(at: i)
                }
            }
        }
        while windows.count >= 4 || windows.reduce(bytes, { $0 + ($1.bytes ?? 0) }) > windowLimit {
            windows.removeFirst()
        }
        windows.append(item)
    }

    private var generation: UInt64 = 0

    // Actor isolation ends at each await. Bound the number of live screen
    // snapshots so a thumbnail grid cannot exhaust the Metal resource pool.
    private var availableSnapshots = 2
    private var snapshotWaiters: [CheckedContinuation<Void, Never>] = []
    private let displayQueue = DisplayQueue()

    // A cached frame must be able to present while this document actor is
    // interpreting the replacement at a higher resolution.
    @MainActor fileprivate final class DisplayQueue {
        private var available = 2
        private var waiting = [CheckedContinuation<Void, Never>]()

        nonisolated init() {}

        func acquire() async {
            if available > 0 { available -= 1 }
            else { await withCheckedContinuation { waiting.append($0) } }
        }

        func release() {
            if waiting.isEmpty { available += 1 }
            else { waiting.removeFirst().resume() }
        }
    }

    private func acquireSnapshot() async {
        if availableSnapshots > 0 {
            availableSnapshots -= 1
        } else {
            await withCheckedContinuation { snapshotWaiters.append($0) }
        }
    }

    private func releaseSnapshot() {
        if snapshotWaiters.isEmpty { availableSnapshots += 1 }
        else { snapshotWaiters.removeFirst().resume() }
    }

    /// Document errors are synchronous. Metal initialization overlaps the first
    /// page recording and reports device or queue errors through render.
    public init(data: Data, password: String? = nil) throws {
        document = try openReadingSource(data, password: password)
        imageSource = PageImageSource(document: document, data: data)
        startup = Self.acquireDriver()
    }

    package init(screen: PDFPage.ScreenRevision) {
        document = screen.makeRendererDocument()
        imageSource = PageImageSource(document: document, data: screen.bytes)
    }

    package init(viewerData: Data, password: String?, windowLimit: Int = 32 << 20) throws {
        self.windowLimit = max(0, windowLimit)
        document = try openReadingSource(viewerData, password: password)
        imageSource = PageImageSource(document: document, data: viewerData)
    }

    // Retained patches from earlier revisions use the same device, queue
    // and resource budget. Each revision still has its own PDF and scene cache.
    package func shareDisplayDriver(with previous: PDFMetalDocument) async {
        guard startup == nil, let driver = try? await previous.driverTask.value, startup == nil else { return }
        startup = Task { driver }
    }

    private static func acquireDriver() -> Task<MVGRenderer, Error> {
        standby.withLock { slot in
            defer { slot = nil }
            return slot ?? Self.makeDriver()
        }
    }

    deinit { startup?.cancel() }

    public func usage() async -> MVGUsage {
        guard let startup, let driver = try? await startup.value else { return .unavailable }
        return await driver.usage()
    }

    /// A read-only page image for previews. Width is in physical pixels.
    public func pageImage(page number: Int, width: CGFloat) async throws -> CGImage {
        guard number > 0, number <= document.numberOfPages, let page = document.page(at: number) else {
            throw PDFUnsupported("page index")
        }
        return try await pageImage(page: number, width: width, size: PageGeometry(page).size, annotations: .screen)
    }

    /// Read a preview directly into top-down, premultiplied sRGB pixels.
    @_spi(PDFRendering) public func pageRaster(page number: Int, width: Double) async throws -> RasterPixels {
        guard number > 0, number <= document.numberOfPages, let page = document.page(at: number) else {
            throw PDFUnsupported("page index")
        }
        return try await readPage(page: number, width: width, size: PageGeometry(page).size,
                                  annotations: .screen, displayScale: nil, using: Self.rasterPixels)
    }

    public func render(
        page number: Int, box: PDFDisplayBox = .cropBox, rotation: Int32? = nil,
        pixels: CGSize, region: CGRect? = nil, includeAnnotations: Bool = true
    ) async throws -> RenderedTile {
        try await render(page: number, box: box, rotation: rotation, pixels: pixels, region: region,
                         annotations: includeAnnotations ? .screen : .omitted)
    }

    func render(page number: Int, box: PDFDisplayBox = .cropBox, rotation: Int32? = nil,
                pixels: CGSize, region: CGRect? = nil, annotations: AnnotationMode,
                displayZoom: Double? = nil) async throws -> RenderedTile {
        try await renderPageRegion(page: number, box: box, rotation: rotation, pixels: pixels,
            region: region ?? CGRect(origin: .zero, size: pixels), annotations: annotations, displayZoom: displayZoom)
    }

    func preparePage(page number: Int, box: PDFDisplayBox = .cropBox, rotation: Int32? = nil,
                             pixels: CGSize, region: CGRect? = nil, annotations: AnnotationMode,
                             displayZoom: Double?, excluding: Int? = nil, coverage: CGRect? = nil,
                             exactCoverage: Bool = false) async throws -> PreparedScene {
        try Task.checkCancellation()
        guard annotations != .print || document.allowsPrinting else { throw PDFUnsupported("printing denied") }
        guard number > 0, number <= document.numberOfPages, let page = document.page(at: number) else {
            throw PDFUnsupported("page index")
        }
        let geometry = try PageGeometry(page, box: box, rotation: rotation)
        // Identical output pixels can represent different viewport scales.
        // A fixed-size appearance changes even when the page grid is unchanged.
        // Standalone snapshots have a pixel density but no viewer zoom.
        // Keep fixed-size notes at their nominal size in page points.
        let zoom = annotations == .screen ? (displayZoom ?? 1) : displayZoom
        let key = Key(page: number, box: box.rawValue, angle: rotation ?? page.rotationAngle,
                      pixels: pixels, annotations: annotations, displayZoom: zoom, excluding: excluding)
        let bounds = CGRect(origin: .zero, size: pixels)
        let rect = region ?? bounds
        guard pixels.width > 0, pixels.height > 0, max(pixels.width, pixels.height) < 1e7,
            bounds.contains(rect), rect == rect.integral, rect.width * rect.height <= 16_000_000
        else { throw PDFUnsupported("pixel region") }
        let request = try RenderRequest.pdfPage(
            pageToPixels: PDFGeometry.transform(
                CGAffineTransform(scaleX: pixels.width / geometry.size.width, y: pixels.height / geometry.size.height)),
            region: PixelRegion(x: Int(rect.minX), y: Int(rect.minY), width: Int(rect.width), height: Int(rect.height)),
            antialias: PDFPageDrawing.shouldAntiAlias)
        generation &+= 1
        let current = generation
        var window = coverage ?? rect
        guard bounds.contains(window), window.contains(rect) else { throw PDFUnsupported("viewport coverage") }
        if let i = windows.lastIndex(where: { $0.key == key && $0.work.request.region == request.region }) {
            let hit = windows.remove(at: i)
            if hit.compactFullPage { touchFit(hit.key) }
            windows.append(hit)
            return hit.work
        }

        if rect == bounds {
            if let index = fittedSpread.firstIndex(where: { $0.key == key }) {
                let hit = fittedSpread.remove(at: index)
                remember(hit)
                return hit.work
            }
            fittedSpread.removeAll()
        } else if coverage == rect {
            saveFittedSpread()
        }

        let scene: CompiledScene
        let sceneBytes: Int?
        if let hit = windows.last(where: {
            $0.key == key && $0.scene != nil && (exactCoverage ? $0.coverage == window : $0.coverage.contains(window))
        }),
           let cached = hit.scene {
            scene = cached
            sceneBytes = hit.sceneBytes
            window = hit.coverage
        } else {
            windows.removeAll { $0.bytes == nil || ($0.bytes ?? 0) > windowLimit ||
                ($0.key.page == key.page && $0.key != key) }
            // Drop the least recent slot before allocating a fifth scene.
            if windows.count == 4 { windows.removeFirst() }
            let list = try autoreleasepool {
                let program = try PageProgram(page: page, geometry: geometry, cache: fonts, pixels: pixels,
                                              annotations: annotations, displayZoom: zoom, excludingAnnotation: excluding,
                                              imageSource: imageSource, visiblePixels: window == bounds ? nil : window)
                if !program.isWindowed { window = bounds }
                return try Self.record(program, pixels: pixels)
            }
            try Task.checkCancellation()
            do {
                scene = try await driverTask.value.compilePDFWindow(list)
            } catch MVGError.busy {
                try await discardWindows()
                scene = try await driverTask.value.compilePDFWindow(list)
            }
            try Task.checkCancellation()
            sceneBytes = scene.pdfWindowBytes
        }
        let work: PreparedScene
        do {
            work = try await driverTask.value.prepare(scene, request: request)
        } catch MVGError.busy {
            try await discardWindows()
            work = try await driverTask.value.prepare(scene, request: request)
        }
        try Task.checkCancellation()
        if generation == current {
            // A single-tile viewport already owns the prepared drawing for the
            // entire requested window. Keep the index for sibling grid tiles
            // and explicit region renders. Charge the full estimate even when
            // dropping the plan, as prepared work can still share its storage.
            let compact = coverage == rect && window == rect && (sceneBytes ?? 0) >= 1 << 20
                && work.pdfWindowBytes >= 512 << 10
            remember(Window(key: key, scene: compact ? nil : scene, coverage: window,
                            sceneBytes: sceneBytes, work: work))
        }
        return work
    }

    private func discardWindows() async throws {
        try Task.checkCancellation()
        windows.removeAll()
        recentFits.removeAll()
        fittedSpread.removeAll()
        try await driverTask.value.releasePageResources()
    }

    func submit(_ work: PreparedScene) async throws -> PDFReplayTile {
        // Reuse the encoded work, never the previous caller's rendered texture.
        let ticket = try await driverTask.value.submit(work)
        let output = try await withTaskCancellationHandler {
            try await ticket.result()
        } onCancel: {
            ticket.cancel()
        }
        try Task.checkCancellation()
        MVGFrameTrace.current?.ticketReturned()
        return output
    }

    func submitPage(_ work: PreparedScene, page: Int, box: PDFDisplayBox, rotation: Int32?,
                    pixels: CGSize, annotations: AnnotationMode, displayZoom: Double? = nil) async throws -> PDFReplayTile {
        let bounds = work.request.region
        return try await renderPageRegion(page: page, box: box, rotation: rotation, pixels: pixels,
            region: CGRect(x: bounds.x, y: bounds.y, width: bounds.width, height: bounds.height),
            annotations: annotations, displayZoom: displayZoom, prepared: work)
    }

    // A dense transparent page can require hundreds of intermediate Metal
    // textures. Replay two smaller regions on the same page grid, then join
    // their pixels without resampling or changing transparency.
    private func renderPageRegion(page: Int, box: PDFDisplayBox, rotation: Int32?, pixels: CGSize,
                                  region: CGRect, annotations: AnnotationMode, displayZoom: Double?,
                                  prepared: PreparedScene? = nil, exactCoverage: Bool = false) async throws -> PDFReplayTile {
        do {
            if let prepared { return try await submit(prepared) }
            let work = try await preparePage(page: page, box: box, rotation: rotation, pixels: pixels,
                region: region, annotations: annotations, displayZoom: displayZoom, exactCoverage: exactCoverage)
            return try await submit(work)
        }
        catch MVGError.capacityExceeded {
            guard annotations != .print, region.width * region.height > 4_096 else {
                throw MVGError.capacityExceeded
            }
            let bounds = try PixelRegion(x: Int(region.minX), y: Int(region.minY),
                width: Int(region.width), height: Int(region.height))
            let axis: CGRectEdge = bounds.height >= bounds.width ? .minYEdge : .minXEdge
            let dimension = axis == .minYEdge ? bounds.height : bounds.width
            let (first, rest) = region.divided(atDistance: CGFloat(dimension / 2), from: axis)
            var parts = [(tile: PDFReplayTile, source: PixelRegion, x: Int, y: Int)]()
            for region in [first, rest] {
                let tile = try await renderPageRegion(page: page, box: box, rotation: rotation, pixels: pixels,
                    region: region, annotations: annotations, displayZoom: displayZoom, exactCoverage: true)
                let source = try PixelRegion(x: 0, y: 0, width: tile.region.width, height: tile.region.height)
                parts.append((tile, source, Int(region.minX) - bounds.x, Int(region.minY) - bounds.y))
            }
            guard let result = try await driverTask.value.stitch(region: bounds, parts: parts) else {
                throw MVGError.capacityExceeded
            }
            return result
        }
    }

    // Adjacent antialiased image edges leave a line of paper visible. Only snap
    // complete image mosaics, preserving fractional placement in mixed artwork.
    private static func mosaicGrid(_ program: PageProgram, pixels: CGSize) throws -> CGSize? {
        let size = program.geometry.size
        let scale = CGSize(width: pixels.width / size.width, height: pixels.height / size.height)
        guard var tiles = program.omittedImageTiles,
              tiles.allSatisfy({ $0.width * scale.width >= 1 && $0.height * scale.height >= 1 })
        else { return nil }
        for command in program.commands {
            switch command {
            case .save, .restore: continue
            case .image(_, let transform, _):
                let t = try PDFGeometry.transform(transform)
                guard t.b == 0, t.c == 0, t.a > 0, t.d > 0,
                      t.a * scale.width >= 1, t.d * scale.height >= 1 else { return nil }
                tiles.append(CGRect(x: t.tx, y: t.ty, width: t.a, height: t.d))
            default: return nil
            }
        }
        guard tiles.count > 1 else { return nil }
        tiles.sort { $0.minY == $1.minY ? $0.minX < $1.minX : $0.minY < $1.minY }
        // Allow only rounding in the PDF writer's decimal coordinates.
        let epsilon: CGFloat = 0.001
        var left: CGFloat = 0, top: CGFloat = 0, bottom: CGFloat = 0
        for tile in tiles {
            if left == 0 { bottom = tile.maxY }
            guard abs(tile.minX - left) < epsilon, abs(tile.minY - top) < epsilon,
                  abs(tile.maxY - bottom) < epsilon else { return nil }
            left = tile.maxX
            if abs(left - size.width) < epsilon {
                left = 0
                top = bottom
            }
        }
        return left == 0 && abs(top - size.height) < epsilon ? scale : nil
    }

    // An MVG clip has its own transparent intermediate surface. Keep the
    // backdrop outside that surface when a PDF blend needs to see it.
    private static func orderedClips(_ input: [PageCommand]) throws -> [PageCommand] {
        guard input.contains(where: {
            if case .beginTransparency(_, let mode) = $0 { return mode != .normal }
            return false
        }) else { return input }
        var result = [PageCommand]()
        var clips = [PageCommand]()
        var stack = [Int]()
        var applied = false
        var budget = 1_500_000
        func closeClips() {
            if applied { result.append(.restore); applied = false }
        }
        for item in input {
            switch item {
            case .save: stack.append(clips.count)
            case .beginTransparency, .beginSoftMask:
                closeClips()
                stack.append(clips.count)
                result.append(item)
            case .restore, .endTransparency, .endSoftMask:
                guard let count = stack.popLast(), count <= clips.count else { throw PDFUnsupported("clip stack") }
                if count != clips.count {
                    closeClips()
                    clips.removeSubrange(count...)
                }
                if case .restore = item { continue }
                closeClips()
                result.append(item)
            case .clip:
                closeClips()
                clips.append(item)
            case .path, .text, .image, .transformedStroke:
                if !applied, !clips.isEmpty {
                    result.append(.save)
                    for clip in clips {
                        if case .clip(let path, _) = clip { budget -= 1 + path.count }
                        guard budget >= 0 else { throw PDFUnsupported("blend clip budget") }
                        result.append(clip)
                    }
                    applied = true
                }
                result.append(item)
            }
        }
        closeClips()
        guard stack.isEmpty else { throw PDFUnsupported("unbalanced blend clips") }
        return result
    }

    private static func record(_ program: PageProgram, pixels: CGSize, opaque: Bool = true) throws -> DisplayList {
        let rect = CGRect(origin: .zero, size: program.geometry.size)
        let recorder = try MVGRecorder(bounds: PDFGeometry.rect(rect), resources: program.resources)
        let outline = PathBuffer2D()
        outline.rectangle(try PDFGeometry.rect(rect))
        let paper = outline.elements
        try recorder.clip(paper, rule: .nonZero)
        if opaque { try recorder.draw(path: paper, paint: Paint(fill: .solid(SRGBA(1, 1, 1)))) }
        // A single mask list can be invoked repeatedly by another mask.
        // Bound the expanded work before allocating any effect surfaces.
        var costs = [Int]()
        func cost(_ commands: [PageCommand]) throws -> Int {
            var total = commands.count
            for case .beginSoftMask(let id) in commands {
                guard costs.indices.contains(id) else { throw PDFUnsupported("soft mask reference") }
                total += costs[id]
                guard total <= 1_500_000 else { throw PDFUnsupported("soft mask replay budget") }
            }
            return total
        }
        for mask in program.masks { costs.append(try cost(mask.commands)) }
        if !costs.isEmpty { _ = try cost(program.commands) }
        var masks = [DisplayList]()
        for mask in program.masks {
            let child = try MVGRecorder(bounds: PDFGeometry.rect(rect), resources: program.resources)
            let raw = try replay(mask.commands, program, pixels, child, masks, grid: nil)
            guard let transfer = mask.transfer else {
                masks.append(raw)
                continue
            }
            // Extract coverage first. TR acts on the final scalar mask, not
            // on unpremultiplied RGB or on each individual object.
            let white = try MVGRecorder(bounds: PDFGeometry.rect(rect), resources: program.resources)
            try white.draw(path: paper, paint: Paint(fill: .solid(SRGBA(1, 1, 1))))
            let coverage = try MVGRecorder(bounds: PDFGeometry.rect(rect), resources: program.resources)
            try coverage.composite(white.finish(), filters: [], clip: nil, mask: raw,
                                   mode: mask.luminosity ? .pdfLuminosity : .alpha, opacity: 1)
            // The PDF sRGB coverage surface is UNorm8. Evaluate every
            // representable input, without interpolating across stitch jumps.
            let function = LayerChannelFunction.table(transfer.coverageTable, discrete: true)
            let mapped = try MVGRecorder(bounds: PDFGeometry.rect(rect), resources: program.resources)
            let filter = LayerFilter.componentTransfer([.identity, .identity, .identity, function], linear: false)
            try mapped.composite(coverage.finish(), filters: [filter], clip: nil, mask: nil, mode: .alpha, opacity: 1)
            masks.append(try mapped.finish())
        }
        return try replay(program.commands, program, pixels, recorder, masks,
                          grid: mosaicGrid(program, pixels: pixels))
    }

    private static func replay(_ commands: [PageCommand], _ program: PageProgram, _ pixels: CGSize,
                        _ root: MVGRecorder, _ masks: [DisplayList], grid: CGSize?) throws -> DisplayList {
        let rect = CGRect(origin: .zero, size: program.geometry.size)
        var recorder = root
        var stack = [(MVGRecorder, Int)]()
        func draw(_ path: [PathElement2D], _ paint: GraphicsCore.Paint, _ space: PDFStrokeSpace?) throws {
            guard let space else { return try recorder.draw(path: path, paint: paint) }
            let toUser = try space.userToPage.inverted()
            guard space.hairline || space.adjust else {
                return try recorder.draw(path: path, paint: paint, userToPen: toUser)
            }
            guard let style = paint.style else { throw PDFUnsupported("missing stroke style") }
            let scale = CGSize(width: pixels.width / rect.width, height: pixels.height / rect.height)
            let device = Affine2D(scaleX: scale.width, y: scale.height)
            if !space.adjust && style.dash.isEmpty {
                return try recorder.draw(path: path, paint: paint, userToPen: device)
            }
            // Fill and dash spacing belong to the original geometry.
            if let fill = paint.fill {
                try recorder.draw(path: path, paint: Paint(fill: fill, rule: paint.rule))
            }
            let t = space.userToPage
            var center = path
            if !style.dash.isEmpty {
                center = try style.dashedPath(path.transformed(by: toUser)).transformed(by: t)
            }
            guard !center.isEmpty else { return }
            let resolved = try space.devicePen(center, width: style.width, scale: scale)
            let solid = try GraphicsCore.StrokeStyle(width: style.width, join: style.join, startCap: style.startCap,
                                        endCap: style.endCap, miterLimit: style.miterLimit)
            try recorder.draw(path: resolved.center, paint: Paint(fill: nil, stroke: paint.stroke, style: solid),
                              userToPen: resolved.pageToPen)
        }
        for item in try orderedClips(commands) {
            let (command, space) = item.drawing
            switch command {
            case .transformedStroke: throw PDFUnsupported("nested stroke space")
            case .beginSoftMask(let id):
                guard masks.indices.contains(id) else { throw PDFUnsupported("soft mask reference") }
                stack.append((recorder, id))
                recorder = try MVGRecorder(bounds: PDFGeometry.rect(rect), resources: program.resources)
            case .endSoftMask:
                guard let (parent, id) = stack.popLast() else { throw PDFUnsupported("soft mask stack") }
                try parent.composite(recorder.finish(), filters: [], clip: nil, mask: masks[id],
                                     samplePaintedContent: true,
                                     mode: program.masks[id].luminosity && program.masks[id].transfer == nil ? .pdfLuminosity : .alpha, opacity: 1)
                recorder = parent
            case .beginTransparency(let opacity, let blend):
                let mode: MVG.Blend = switch blend {
                case .normal: .normal
                case .multiply: .multiply
                case .screen: .screen
                case .overlay: .overlay
                case .darken: .darken
                case .lighten: .lighten
                case .colorDodge: .colorDodge
                case .colorBurn: .colorBurn
                case .hardLight: .hardLight
                case .softLight: .softLight
                case .difference: .difference
                case .exclusion: .exclusion
                case .hue: .hue
                case .saturation: .saturation
                case .color: .color
                case .luminosity: .luminosity
                }
                // Match the 8-bit alpha used by MVG for solid PDF paints.
                let alpha = (opacity * 255).rounded() / 255
                try recorder.beginLayer(MVGLayer(bounds: PDFGeometry.rect(rect), opacity: alpha), blend: mode)
            case .endTransparency: try recorder.endLayer()
            case .save: try recorder.save()
            case .restore: try recorder.restore()
            case .clip(let path, let rule): try recorder.clip(path, rule: rule)
            case .path(let path, let paint): try draw(path, paint, space)
            case .text(let run, let paint):
                guard let fonts = program.resources.fonts else { throw PDFUnsupported("page fonts") }
                // A magnified glyph may exceed the 1024-pixel atlas slot.
                // Retain vector replay for extreme zoom and oversized artwork.
                let sx = pixels.width / program.geometry.size.width
                let sy = pixels.height / program.geometry.size.height
                // Stroke widths are in transformed page space, independent of
                // the font size and horizontal text scale.
                if paint.stroke != nil || run.glyphs.contains(where: { g in
                    guard let t = g.transform else { return false }
                    return max((abs(t.a) + abs(t.c)) * sx, (abs(t.b) + abs(t.d)) * sy) > 256
                }) {
                    var path = CGMutablePath()
                    func flush() throws {
                        guard !path.isEmpty else { return }
                        try draw(PDFGeometry.path(path), paint, space)
                        path = CGMutablePath()
                    }
                    for glyph in run.glyphs {
                        guard let t = glyph.transform else { throw PDFUnsupported("glyph transform") }
                        guard let outline = try fonts.outline(glyph.id, in: run.font) else {
                            // Color strikes have no path. Keep their order between oversized vector glyphs.
                            try flush()
                            let strike = try GlyphRun(font: run.font, fontSize: run.fontSize, glyphs: [glyph],
                                                      orientation: run.orientation, runToUser: run.runToUser)
                            try recorder.draw(text: TextBlob(drawingOnly: [strike], fonts: fonts), paint: paint)
                            continue
                        }
                        let matrix = CGAffineTransform(
                            a: t.a, b: t.b, c: t.c, d: t.d, tx: glyph.position.x, ty: glyph.position.y)
                        path.addPath(try PDFGeometry.path(outline), transform: matrix)
                    }
                    try flush()
                } else {
                    try recorder.draw(text: TextBlob(drawingOnly: [run], fonts: fonts), paint: paint)
                }
            case .image(let id, let t, let nearest):
                try recorder.save()
                if let grid {
                    let m = try PDFGeometry.transform(t)
                    let x = (m.tx * grid.width).rounded(), y = (m.ty * grid.height).rounded()
                    let w = ((m.tx + m.a) * grid.width).rounded() - x
                    let h = ((m.ty + m.d) * grid.height).rounded() - y
                    try recorder.concat(PDFGeometry.transform(CGAffineTransform(
                        a: w / grid.width, b: 0, c: 0, d: h / grid.height, tx: x / grid.width, ty: y / grid.height)))
                } else {
                    try recorder.concat(t)
                }
                try recorder.draw(
                    image: id, in: PDFGeometry.rect(CGRect(x: 0, y: 0, width: 1, height: 1)), interpolate: !nearest)
                try recorder.restore()
            }
        }
        guard stack.isEmpty else { throw PDFUnsupported("unbalanced soft mask") }
        return try recorder.finish()
    }
}

public typealias PDFReplayTile = RenderedTile

extension PDFMetalDocument {
    private static let bitmapDriver = Result { try MVGRenderer() }

    /// Fit the rotated crop box into a bottom-left bitmap destination.
    public static func bodyTransform(_ page: PDFPageRef, fitting rect: CGRect) throws -> CGAffineTransform {
        let geometry = try PageGeometry(page)
        let scale = min(rect.width / geometry.size.width, rect.height / geometry.size.height)
        guard scale.isFinite, scale > 0 else { throw PDFUnsupported("page destination") }
        return geometry.userToPage.concatenating(CGAffineTransform(
            a: scale, b: 0, c: 0, d: -scale,
            tx: rect.midX - geometry.size.width * scale / 2,
            ty: rect.midY + geometry.size.height * scale / 2))
    }

    // Register the drivers once, even when cover jobs start concurrently.
    private static let pageDrawingInstallation: Void = {
        PDFColorConversion.installCMYK(PDFCMYKColorConverter.make)
        PDFPageRaster.install(renderRaster)
        PDFPageDrawing.installCompatibilityDrawing { page, box, annotations, context in
            try drawBitmap(page, box: box, annotations: annotations, in: context, opaque: false)
        }
    }()

    /// Bind synchronous PDFPage drawing and thumbnails to Metal. Device and
    /// pipeline creation stay lazy, including when the app opens an EPUB.
    public static func installPageDrawing() {
        _ = pageDrawingInstallation
    }

    // AppKit's CTM can omit the backing scale and flip. Size the Metal raster
    // and place it back using the same device transform, including for clips.
    static func bitmapViewport(_ bounds: CGRect, in context: CGContext) throws
        -> (transform: CGAffineTransform, frame: CGRect) {
        let transform = context.userSpaceToDeviceSpaceTransform
        guard transform.a * transform.d != transform.b * transform.c else { throw PDFUnsupported("page transform") }
        return (transform, bounds.applying(transform).integral)
    }

    // Scoped to the native view paint. Exports, OCR and thumbnails never use
    // screen pixels. Keep the immutable source alive for identity comparisons.
    @TaskLocal package static var viewportCache: ViewportCache?

    package final class ViewportCache: Sendable {
        package init() {}

        fileprivate struct Key: Equatable {
            let page: Int
            let box: PDFDisplayBox
            let mode: AnnotationMode
            let local: CGAffineTransform
            let antialias = PDFPageDrawing.shouldAntiAlias
            let threshold = PDFPageDrawing.greekingThreshold
            let quality = PDFPageDrawing.imageQuality
        }

        fileprivate struct Entry {
            let key: Key
            let area: CGRect
            let image: CGImage
        }

        fileprivate struct State {
            var document: PDFDocumentRef?
            var fonts = PageFontCache()
            var entries = [Entry]()

            mutating func store(_ entry: Entry) {
                // Drop obsolete scales for this page during a pinch.
                entries.removeAll { $0.key.page == entry.key.page }
                entries.insert(entry, at: 0)
                var bytes = 0
                for (index, item) in entries.enumerated() {
                    bytes += item.image.bytesPerRow * item.image.height
                    if index >= 4 || bytes > 48 << 20 {
                        entries.removeSubrange(index...)
                        break
                    }
                }
            }
        }

        fileprivate let state = OSAllocatedUnfairLock(uncheckedState: State())
    }

    fileprivate static func renderRaster(_ page: PDFPageRef, _ grid: PDFPageRaster) throws -> RasterPixels {
        try rasterArtwork(rasterList(page, grid), pageToPixels: grid.pageToPixels, width: grid.width, height: grid.height)
    }

    private static func rasterList(_ page: PDFPageRef, _ grid: PDFPageRaster) throws -> DisplayList {
        let size = CGSize(width: grid.fullSize.width, height: grid.fullSize.height)
        let program = try PageProgram(page: page, geometry: grid.geometry, cache: PageFontCache(), pixels: size,
                                      annotations: grid.annotations, displayZoom: grid.annotations == .screen ? 1 : nil)
        return try record(program, pixels: size, opaque: grid.opaque)
    }

    /// A transparent annotation preview can share the PDF bitmap renderer without blocking a thread.
    @concurrent @_spi(PDFRendering) public static func annotationRaster(_ annotation: PDFSnapshotAnnotation,
                                                            width: Int, height: Int, rotation: Int = 0) async throws -> RasterPixels {
        try Task.checkCancellation()
        let list: DisplayList
        let transform: Affine2D
        do {
            let page = try annotation.standalonePage()
            let geometry = try PageGeometry(page, box: .mediaBox, rotation: Int32(rotation % 360))
            let grid = try PDFPageRaster.snapshotGrid(geometry: geometry, annotations: .single(0),
                                                      width: width, height: height, opaque: false)
            list = try rasterList(page, grid)
            transform = grid.pageToPixels
        }
        let request = try RenderRequest.pdfPage(pageToPixels: transform,
            region: PixelRegion(x: 0, y: 0, width: width, height: height))
        let tile = try await bitmapDriver.get().renderBitmapTile(list, request: request, scratchBytes: 128 << 20)
        return try rasterPixels(tile, width: width, height: height)
    }

    /// Rasterize a bounded display list through the same Metal path as PDF pages.
    @_spi(PDFRendering) public static func rasterArtwork(_ list: DisplayList, pageToPixels: Affine2D,
                                                          width w: Int, height h: Int) throws -> RasterPixels {
        guard (1...8192).contains(w), (1...8192).contains(h), w * h <= 16 << 20 else {
            throw PDFUnsupported("artwork raster dimensions")
        }
        let request = try RenderRequest.pdfPage(pageToPixels: pageToPixels,
            region: PixelRegion(x: 0, y: 0, width: w, height: h), antialias: true)
        let tile = try bitmapDriver.get().bitmapTile(list, request: request, scratchBytes: 128 << 20)
        return try rasterPixels(tile, width: w, height: h)
    }

    package static func drawBody(_ page: PDFPageRef, in context: CGContext, opaque: Bool = true) throws {
        try drawBitmap(page, box: .cropBox, annotations: .omitted, in: context, opaque: opaque)
    }

    private static func drawBitmap(_ page: PDFPageRef, box: PDFDisplayBox, annotations: AnnotationMode,
                                   in context: CGContext, opaque: Bool) throws {
        try Task.checkCancellation()
        let geometry = try PageGeometry(page, box: box)
        let (transform, frame) = try bitmapViewport(geometry.userBounds, in: context)
        context.saveGState()
        defer { context.restoreGState() }
        context.concatenate(transform.inverted())
        let target = frame.intersection(context.boundingBoxOfClipPath.integral)
        guard !target.isEmpty else { return }
        guard let w = Int(exactly: target.width), let h = Int(exactly: target.height),
              w > 0, h > 0, w <= 8192, h <= 8192, w * h <= 16 << 20,
              max(frame.width, frame.height) < 1e7 else { throw PDFUnsupported("bitmap dimensions") }
        context.interpolationQuality = .none
        guard !opaque, annotations == .screen || annotations == .omitted,
              let cache = viewportCache else {
            let image = try raster(page, geometry, transform, frame, target, annotations, opaque, PageFontCache())
            context.draw(image, in: target)
            return
        }

        // Only integer device translations can reuse a raster. Preserve the
        // exact subpixel phase, rotation, scale and drawing options in the key.
        let local = transform.concatenating(CGAffineTransform(translationX: -frame.minX, y: -frame.minY))
        let key = ViewportCache.Key(page: page.pageNumber, box: box, mode: annotations, local: local)
        let visible = target.offsetBy(dx: -frame.minX, dy: -frame.minY)
        let entry = try cache.state.withLockUnchecked { state -> ViewportCache.Entry in
            let document = page.document
            if state.document !== document { state = .init(document: document) }
            var area = visible
            if let hit = state.entries.first(where: { $0.key == key }) {
                if hit.area.contains(visible) { return hit }
                // On a scroll miss extend along the moving axis. A new zoom
                // renders only the requested clip, with no speculative pixels.
                let extendX = hit.area.minX > visible.minX || hit.area.maxX < visible.maxX
                let extendY = hit.area.minY > visible.minY || hit.area.maxY < visible.maxY
                let extra = visible.insetBy(dx: extendX ? -384 : 0, dy: extendY ? -384 : 0)
                    .intersection(CGRect(origin: .zero, size: frame.size))
                if extra.width <= 8192, extra.height <= 8192, extra.width * extra.height <= 12 * 1024 * 1024 {
                    area = extra
                }
            }
            let region = area.offsetBy(dx: frame.minX, dy: frame.minY)
            let image = try raster(page, geometry, transform, frame, region, annotations, false, state.fonts)
            let result = ViewportCache.Entry(key: key, area: area, image: image)
            state.store(result)
            return result
        }
        context.draw(entry.image, in: entry.area.offsetBy(dx: frame.minX, dy: frame.minY))
    }

    private static func raster(_ page: PDFPageRef, _ geometry: PageGeometry, _ transform: CGAffineTransform,
                               _ frame: CGRect, _ target: CGRect, _ annotations: AnnotationMode,
                               _ opaque: Bool, _ fonts: PageFontCache) throws -> CGImage {
        try raster(geometry, transform, frame, target, opaque) {
            try PageProgram(page: page, geometry: geometry, cache: fonts, pixels: frame.size, annotations: annotations,
                            displayZoom: annotations == .screen ? 1 : nil)
        }
    }

    private static func raster(_ geometry: PageGeometry, _ transform: CGAffineTransform, _ frame: CGRect,
                               _ target: CGRect, _ opaque: Bool, build: () throws -> PageProgram) throws -> CGImage {
        let w = Int(target.width), h = Int(target.height)
        let flip = CGAffineTransform(a: 1, b: 0, c: 0, d: -1, tx: -target.minX, ty: target.maxY)
        let matrix = geometry.userToPage.inverted().concatenating(transform).concatenating(flip)
        let request = try RenderRequest.pdfPage(pageToPixels: PDFGeometry.transform(matrix),
            region: PixelRegion(x: 0, y: 0, width: w, height: h), antialias: PDFPageDrawing.shouldAntiAlias)
        let program = try build()
        let list = try record(program, pixels: frame.size, opaque: opaque)
        let tile = try bitmapDriver.get().bitmapTile(list, request: request, scratchBytes: 128 << 20)
        try Task.checkCancellation()
        return try snapshot(tile, width: w, height: h)
    }

    /// Prepare the scene before acquiring a scarce layer drawable.
    package struct DisplayFrame: Sendable {
        package let id = UUID()
        package let pixels: CGSize
        fileprivate let queue: DisplayQueue
        fileprivate let driver: MVGRenderer
        fileprivate let work: PreparedScene
        package var device: any MTLDevice { driver.displayDevice }

        @MainActor package func draw(into target: any MTLTexture) async throws {
            // All visible patches may request a drawable in the same run loop.
            // Bound submission through completion, not just scene preparation.
            await queue.acquire()
            defer { queue.release() }
            try Task.checkCancellation()
            let ticket = try await driver.submit(work, target: target)
            _ = try await withTaskCancellationHandler {
                try await ticket.result()
            } onCancel: {
                ticket.cancel()
            }
            try Task.checkCancellation()
        }
    }

    package func displayFrame(page number: Int, width: CGFloat, size: CGSize,
                              displayScale: CGFloat) async throws -> DisplayFrame {
        guard size.width > 0, size.height > 0, displayScale.isFinite, displayScale > 0 else {
            throw PDFUnsupported("display dimensions")
        }
        let pixels = try pagePixels(width: width, size: size, annotations: .screen)
        await acquireSnapshot()
        defer { releaseSnapshot() }
        let work = try await preparePage(page: number, pixels: pixels, annotations: .omitted,
                                         displayZoom: width / displayScale / size.width)
        return try await DisplayFrame(pixels: pixels, queue: displayQueue, driver: driverTask.value, work: work)
    }

    /// Sparse, non-overlapping windows. Empty cells do not allocate a drawable.
    package struct AnnotationLayer: Sendable {
        package struct Patch: Identifiable, Sendable {
            package let id: Int
            package let region: CGRect
            package let frame: DisplayFrame
        }

        package let pixels: CGSize
        package let patches: [Patch]
        fileprivate let bounds: [Int: CGRect]
        fileprivate let backdrop: Bool
    }

    package func annotationLayer(page number: Int, width: CGFloat, size: CGSize, displayScale: CGFloat,
                                 previous: AnnotationLayer?, changedSlots: Set<Int>, excluding: Int? = nil,
                                 lifting: Int? = nil) async throws -> AnnotationLayer {
        guard let page = document.page(at: number), size.width > 0, size.height > 0,
              displayScale.isFinite, displayScale > 0 else { throw PDFUnsupported("annotation viewport") }
        let pixels = try pagePixels(width: width, size: size, annotations: .screen)
        let geometry = try PageGeometry(page)
        let zoom = Double(width / displayScale / size.width)
        let scale = CGAffineTransform(scaleX: pixels.width / size.width, y: pixels.height / size.height)
        let viewport = CGRect(origin: .zero, size: pixels)
        await acquireSnapshot()
        defer { releaseSnapshot() }
        try Task.checkCancellation()
        let program = try PageProgram(page: page, geometry: geometry, cache: fonts, pixels: pixels,
                                      annotations: .screen, displayZoom: zoom, appearancesOnly: true,
                                      excludingAnnotation: excluding, onlyAnnotation: lifting, imageSource: imageSource)
        // Multiply and other PDF blend modes must see the original backdrop.
        // Replay that composite only in the occupied windows, never into the body surface.
        // A lifted appearance travels over the live page. Never bake the source text into it.
        let backdrop = lifting == nil && program.commands.contains {
            if case .beginTransparency(_, let mode) = $0 { return mode != .normal }
            return false
        }
        var bounds = [Int: CGRect]()
        for (slot, rect) in program.appearanceBounds {
            let clipped = rect.applying(scale).insetBy(dx: -2, dy: -2).integral.intersection(viewport)
            if !clipped.isEmpty { bounds[slot] = clipped }
        }
        if bounds.isEmpty { return AnnotationLayer(pixels: pixels, patches: [], bounds: [:], backdrop: false) }

        let prior = previous?.pixels == pixels && previous?.backdrop == backdrop ? previous : nil
        let retained = Dictionary(uniqueKeysWithValues: (prior?.patches ?? []).map { ($0.id, $0) })
        // Compare footprints as a multiset: deletion renumbers following Annots
        // slots but does not invalidate their appearance or stacking order.
        struct Footprint: Hashable {
            let rect: CGRect
            func hash(into hasher: inout Hasher) {
                hasher.combine(rect.minX)
                hasher.combine(rect.minY)
                hasher.combine(rect.width)
                hasher.combine(rect.height)
            }
        }
        var counts = [Footprint: Int]()
        var dirty = [CGRect]()
        for (slot, rect) in prior?.bounds ?? [:] {
            counts[Footprint(rect: rect), default: 0] -= 1
            if changedSlots.contains(slot) { dirty.append(rect) }
        }
        for (slot, rect) in bounds {
            counts[Footprint(rect: rect), default: 0] += 1
            if changedSlots.contains(slot) { dirty.append(rect) }
        }
        for (key, count) in counts where count != 0 { dirty.append(key.rect) }

        let driver = try await driverTask.value
        var scene: CompiledScene?
        var patches = [AnnotationLayer.Patch]()
        // A dense page can otherwise replay its text and images dozens of
        // times for blended annotations. Keep a single stable surface across
        // zoom levels when the occupied cells cover most of the page.
        let side: Int
        if bounds.count >= 8 {
            let grid = CGSize(width: pixels.width / 4, height: pixels.height / 4)
            var occupied = 0
            for row in 0..<4 {
                for column in 0..<4 {
                    let cell = CGRect(x: CGFloat(column) * grid.width, y: CGFloat(row) * grid.height,
                                      width: grid.width, height: grid.height)
                    if bounds.values.contains(where: { $0.intersects(cell) }) { occupied += 1 }
                }
            }
            side = occupied >= 12 ? Int(max(pixels.width, pixels.height)) : 512
        } else { side = 512 }
        let columns = (Int(pixels.width) + side - 1) / side
        for y in stride(from: 0, to: Int(pixels.height), by: side) {
            for x in stride(from: 0, to: Int(pixels.width), by: side) {
                try Task.checkCancellation()
                let cell = CGRect(x: x, y: y, width: side, height: side)
                var region = CGRect.null
                for rect in bounds.values where rect.intersects(cell) {
                    region = region.union(rect.intersection(cell))
                }
                guard !region.isEmpty else { continue }
                let id = (y / side) * columns + x / side
                if let patch = retained[id], patch.region == region,
                   !dirty.contains(where: { $0.intersects(region) }) {
                    patches.append(patch)
                    continue
                }

                let work: PreparedScene
                if backdrop {
                    work = try await preparePage(page: number, pixels: pixels, region: region,
                                                 annotations: .screen, displayZoom: zoom, excluding: excluding)
                } else {
                    if scene == nil {
                        let list = try Self.record(program, pixels: pixels, opaque: false)
                        scene = try await driver.compilePDF(list)
                    }
                    guard let scene else { throw PDFUnsupported("annotation scene") }
                    let request = try RenderRequest.pdfPage(pageToPixels: PDFGeometry.transform(scale),
                        region: PixelRegion(x: Int(region.minX), y: Int(region.minY),
                                            width: Int(region.width), height: Int(region.height)))
                    work = try await driver.prepare(scene, request: request)
                }
                let frame = DisplayFrame(pixels: region.size, queue: displayQueue, driver: driver, work: work)
                patches.append(.init(id: id, region: region, frame: frame))
            }
        }
        return AnnotationLayer(pixels: pixels, patches: patches, bounds: bounds, backdrop: backdrop)
    }

    private func pagePixels(width: CGFloat, size: CGSize, annotations: AnnotationMode) throws -> CGSize {
        try Task.checkCancellation()
        guard width.isFinite, width > 0 else { throw PDFUnsupported("image width") }
        let scale = min(
            width / size.width, sqrt(12_000_000 / (size.width * size.height)), 8192 / max(size.width, size.height))
        let rounding: FloatingPointRoundingRule = annotations == .print ? .down : .up
        let w = max(1, Int((size.width * scale).rounded(rounding)))
        let h = max(1, Int((size.height * scale).rounded(rounding)))
        return CGSize(width: w, height: h)
    }

    package func pageImage(page number: Int, width: CGFloat, size: CGSize, annotations: AnnotationMode,
                           displayScale: CGFloat? = nil) async throws -> CGImage {
        try await readPage(page: number, width: width, size: size, annotations: annotations,
                           displayScale: displayScale, using: Self.snapshot)
    }

    private func readPage<Result>(page number: Int, width: CGFloat, size: CGSize, annotations: AnnotationMode,
                                  displayScale: CGFloat?,
                                  using read: (RenderedTile, Int, Int) throws -> Result) async throws -> Result {
        let pixels = try pagePixels(width: width, size: size, annotations: annotations)
        let screen = annotations == .screen
        if screen { await acquireSnapshot() }
        defer { if screen { releaseSnapshot() } }
        let tile = try await pageRegionTile(page: number, size: size, pixels: pixels,
            region: CGRect(origin: .zero, size: pixels), annotations: annotations,
            displayZoom: displayScale.map { width / $0 / size.width })
        return try read(tile, Int(pixels.width), Int(pixels.height))
    }

    package func pageRegion(page number: Int, size: CGSize, pixels full: CGSize, region: CGRect,
                            annotations: AnnotationMode, displayZoom: Double? = nil) async throws -> CGImage {
        let tile = try await pageRegionTile(page: number, size: size, pixels: full, region: region,
                                            annotations: annotations, displayZoom: displayZoom)
        return try Self.snapshot(tile, width: Int(region.width), height: Int(region.height))
    }

    private func pageRegionTile(page number: Int, size: CGSize, pixels full: CGSize, region: CGRect,
                                annotations: AnnotationMode, displayZoom: Double?) async throws -> RenderedTile {
        try Task.checkCancellation()
        guard full.width > 0, full.height > 0, max(full.width, full.height) < 1e7,
              size.width > 0, size.height > 0, !region.isEmpty, region == region.integral,
              CGRect(origin: .zero, size: full).contains(region), region.width * region.height <= 16_000_000,
              region.width <= 8192, region.height <= 8192 else { throw PDFUnsupported("preview pixel region") }
        let tile = try await render(page: number, pixels: full, region: region, annotations: annotations,
                                    displayZoom: displayZoom)
        try Task.checkCancellation()
        return tile
    }

    private static func rasterPixels(_ tile: RenderedTile, width w: Int, height h: Int) throws -> RasterPixels {
        var pixels = try snapshotBytes(tile, width: w, height: h)
        if tile.texture.pixelFormat == .bgra8Unorm {
            try pixels.withUnsafeMutableBytes { (bytes: UnsafeMutableRawBufferPointer) in
                for y in 0..<h {
                    try Task.checkCancellation()
                    for i in stride(from: y * w * 4, to: (y + 1) * w * 4, by: 4) { bytes.swapAt(i, i + 2) }
                }
            }
        }
        guard let raster = RasterPixels(width: w, height: h, bytesPerRow: w * 4, bytes: pixels)
        else { throw PDFUnsupported("display pixels") }
        return raster
    }

    private static func snapshot(_ tile: RenderedTile, width w: Int, height h: Int) throws -> CGImage {
        // Prepared page targets use BGRA. The bitmap path can return RGBA
        // directly when the scene does not need a text pass.
        let format: CGBitmapInfo
        switch tile.texture.pixelFormat {
        case .bgra8Unorm:
            format = [.byteOrder32Little, CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedFirst.rawValue)]
        case .rgba8Unorm:
            format = [.byteOrder32Big, CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue)]
        default:
            throw PDFUnsupported("display pixel format")
        }
        let pixels = try snapshotBytes(tile, width: w, height: h)
        guard let provider = CGDataProvider(data: pixels as CFData), let rgb = CGColorSpace(name: CGColorSpace.sRGB),
            let image = CGImage(
                width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: w * 4,
                space: rgb,
                bitmapInfo: format,
                provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
        else {
            throw PDFUnsupported("display pixels")
        }
        return image
    }

    private static func snapshotBytes(_ tile: RenderedTile, width w: Int, height h: Int) throws -> Data {
        try Task.checkCancellation()
        let texture = tile.texture
        guard texture.pixelFormat == .bgra8Unorm || texture.pixelFormat == .rgba8Unorm
        else { throw PDFUnsupported("display pixel format") }
        var pixels = Data(count: w * h * 4)
        pixels.withUnsafeMutableBytes { raw in
            texture.getBytes(raw.baseAddress!, bytesPerRow: w * 4, from: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0)
        }
        return pixels
    }

}

extension PDFRedactedCopy {
    /// Native copies keep vector content. Explicit DPI copies render each tile through Metal.
    public init(source: Data, pageCount: Int, regions: [Int: [CGRect]], style: Style,
                resolution: Resolution) throws {
        try self.init(source: source, pageCount: pageCount, regions: regions, style: style,
                      resolution: resolution, renderBody: PDFMetalDocument.renderRaster)
    }
}
