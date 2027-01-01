@_spi(Reader) import MVGPresentation
import MetalKit
import MVG
@_spi(PDFRendering) import PDFCore
@_spi(PDFReplay) import PDFRenderer

struct ScreenLinkRegion: Equatable, Sendable {
    let rect: CGRect
    let title: String?
    let density: CGFloat
    var selection: Selection = .none
    var annotationIndex: Int?

    enum Selection: Equatable, Sendable { case none, outline, resize }

    static func resizeHandles(in rect: CGRect, density: CGFloat) -> [(horizontal: Int, vertical: Int, center: CGPoint)] {
        let padding = min(3 * density, rect.width / 4, rect.height / 4)
        let frame = rect.insetBy(dx: padding, dy: padding)
        let columns = [frame.minX, frame.midX, frame.maxX]
        let rows = [frame.minY, frame.midY, frame.maxY]
        return rows.enumerated().flatMap { row, y in
            columns.enumerated().compactMap { column, x in
                guard row != 1 || column != 1 else { return nil }
                return (column - 1, row - 1, CGPoint(x: x, y: y))
            }
        }
    }

    var selectionTints: [MVGFrameTint] {
        guard selection != .none else { return [] }
        let blue = SIMD4<Float>(0, 0.53, 1, 1)
        let width = min(max(1, density), rect.width / 2, rect.height / 2)
        let sides = [
            CGRect(x: rect.minX, y: rect.minY, width: rect.width, height: width),
            CGRect(x: rect.minX, y: rect.maxY - width, width: rect.width, height: width),
            CGRect(x: rect.minX, y: rect.minY + width, width: width, height: rect.height - 2 * width),
            CGRect(x: rect.maxX - width, y: rect.minY + width, width: width, height: rect.height - 2 * width)
        ]
        var tints = sides.map { MVGFrameTint(rect: $0, color: blue) }
        if selection == .resize {
            let radius = 4.5 * density
            for (_, _, center) in Self.resizeHandles(in: rect, density: density) {
                let outer = CGRect(x: center.x - radius, y: center.y - radius, width: 2 * radius, height: 2 * radius)
                tints.append(MVGFrameTint(rect: outer, color: blue, isEllipse: true))
                tints.append(MVGFrameTint(rect: outer.insetBy(dx: 1.4 * density, dy: 1.4 * density),
                                          color: SIMD4(repeating: 1), isEllipse: true))
            }
        }
        return tints
    }
}

struct ScreenLinkOverlays: Equatable, Sendable {
    struct Replacement: Equatable, Sendable {
        let page: Int
        let annotationIndex: Int
        let rect: CGRect
    }

    struct Draft: Equatable, Sendable {
        let page: Int
        let region: ScreenLinkRegion
    }

    var replacement: Replacement?
    var drafts: [Draft] = []
}

/// Integral top-left device pixels relative to the current viewport.
struct ScreenPage: Equatable, Sendable {
    let number: Int
    let box: PDFDisplayBox
    let rotation: Int32
    let frame: CGRect
    let visible: CGRect
    var revision: PDFPage.ScreenRevision?
    var mode: AnnotationMode = .screen
    /// Coordinates are normalized to the page, independent of the current raster resolution.
    var linkRegions: [ScreenLinkRegion] = []
}

extension ScreenPage {
    static func density(_ native: CGFloat, for size: CGSize) -> CGFloat {
        min(native, 8192 / max(size.width, size.height), sqrt(16_000_000 / (size.width * size.height)))
    }

    @MainActor init?(page: PDFPage, number: Int, box: PDFDisplayBox, frame: CGRect,
                     viewport: CGRect, density: CGFloat, snapshot: PDFPage.ScreenRevision? = nil) {
        let rect = CGRect(x: ((frame.minX - viewport.minX) * density).rounded(),
                          y: ((frame.minY - viewport.minY) * density).rounded(),
                          width: (frame.width * density).rounded(), height: (frame.height * density).rounded())
        let clip = rect.intersection(CGRect(x: 0, y: 0, width: (viewport.width * density).rounded(),
                                             height: (viewport.height * density).rounded()))
        guard !clip.isEmpty else { return nil }
        let snapshot = snapshot ?? (try? page.screenRevision())
        self.init(number: number, box: box, rotation: Int32(page.rotation), frame: rect,
                  visible: clip.offsetBy(dx: -rect.minX, dy: -rect.minY),
                  revision: snapshot?.document === page.screenBase?.document ? nil : snapshot,
                  mode: snapshot?.mode ?? .omitted)
    }
}

struct ScreenFrame: Sendable {
    typealias Window = PDFMetalDocument.Viewport
    let size: CGSize
    let pages: [ScreenPage]
    let windows: [Int: Window]
    var isPreview = false
    var presentation: MVGPresentationFrame?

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
        isPreview && coversVisible(requested)
    }

    func coversVisible(_ requested: [ScreenPage]) -> Bool {
        guard !pages.isEmpty, pages == requested else { return false }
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
        var budget = MVGTextureBudget()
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
                if !budget.admit(result.tiles.lazy.map { $0.texture }, limit: limit) {
                    windows.removeValue(forKey: page.number)
                }
            }
        }
        for page in pages where windows[page.number] == nil {
            try Task.checkCancellation()
            let renderer: PDFMetalDocument
            if let revision = page.revision {
                if let prior = previous?.pages.first(where: { $0.number == page.number }),
                   prior.revision == revision, let window = previous?.windows[page.number] {
                    renderer = window.owner
                } else {
                    renderer = PDFMetalDocument(screen: revision)
                    await renderer.shareDisplayDriver(with: document)
                }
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
                    ? scrollRegion(page, previous: previous, remaining: limit - budget.bytes) : page.visible
                let visible = region.applying(CGAffineTransform(
                    scaleX: pixels.width / page.frame.width, y: pixels.height / page.frame.height))
                    .integral.intersection(CGRect(origin: .zero, size: pixels))
                let area = edge == nil ? PDFMetalDocument.viewportCoverage(pixels: pixels, visible: visible) : visible
                guard area.width * area.height * 4 <= CGFloat(limit - budget.bytes) else { continue }
                do {
                    let start = probe == nil ? 0 : CACurrentMediaTime()
                    func render(_ mode: AnnotationMode) async throws -> Window {
                        try await renderer.screenViewport(page: page.number, box: page.box,
                            rotation: page.rotation, pixels: pixels, visible: visible,
                            previous: previous?.windows[page.number], mode: mode, tileLimit: edge,
                            extendTrimmed: extendTrimmed) {
                            probe?(page.number, .prepared, start, CACurrentMediaTime())
                        }
                    }
                    let result: Window
                    do {
                        result = try await render(page.mode)
                    } catch is PDFUnsupported where page.mode != .omitted {
                        try Task.checkCancellation()
                        // A bad Form in an annotation must not clear the page.
                        // The body uses the same Metal renderer and pixel grid.
                        result = try await render(.omitted)
                    }
                    probe?(page.number, .completed, start, CACurrentMediaTime())
                    guard budget.admit(result.tiles.lazy.map { $0.texture }, limit: limit) else { continue }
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

typealias ScreenCompositor = MVGMetalCompositor

extension ScreenFrame: MVGTextureFrame {
    private func forEachTile(_ visit: (ScreenPage, RenderedTile, CGRect) throws -> Void) rethrows {
        for page in pages {
            guard let window = windows[page.number] else { continue }
            let sx = page.frame.width / window.pageSize.width
            let sy = page.frame.height / window.pageSize.height
            for tile in window.tiles {
                let r = tile.region
                // Compute each shared edge from the same page coordinate.
                let left = page.frame.minX + CGFloat(r.x) * sx
                let top = page.frame.minY + CGFloat(r.y) * sy
                let right = page.frame.minX + CGFloat(r.x + r.width) * sx
                let bottom = page.frame.minY + CGFloat(r.y + r.height) * sy
                try visit(page, tile, CGRect(x: left, y: top, width: right - left, height: bottom - top))
            }
        }
    }

    func forEachTexture(_ visit: (any MTLTexture, CGRect) throws -> Void) throws {
        try forEachTile { _, tile, projection in try visit(tile.texture, projection) }
    }

    func linkRegions(overlays: ScreenLinkOverlays) -> [ScreenLinkRegion] {
        pages.flatMap { page -> [ScreenLinkRegion] in
            guard windows[page.number] != nil else { return [] }
            let map = CGAffineTransform(a: page.frame.width, b: 0, c: 0, d: page.frame.height,
                                        tx: page.frame.minX, ty: page.frame.minY)
            let replacement = overlays.replacement.flatMap { $0.page == page.number ? $0 : nil }
            let regions = page.linkRegions + overlays.drafts.filter { $0.page == page.number }.map(\.region)
            return regions.map { region in
                let rect = replacement.flatMap { $0.annotationIndex == region.annotationIndex ? $0.rect : nil }
                    ?? region.rect
                return ScreenLinkRegion(rect: rect.applying(map), title: region.title, density: region.density,
                                        selection: region.selection)
            }
        }
    }

    func presenting(_ request: MVGViewport) throws -> MVGPresentationFrame {
        let ids = Dictionary(request.placements.map { ($0.page.leaf, $0.page) },
                             uniquingKeysWith: { first, _ in first })
        var placements = [MVGPlacement]()
        var tiles = [RenderedTile]()
        try forEachTile { page, tile, projection in
            guard let id = ids[UInt64(page.number)] else { throw MVGError.invalidGeometry }
            // The exact projection preserves samples at fractional zoom seams.
            let left = ceil(projection.minX - 0.5)
            let top = ceil(projection.minY - 0.5)
            let bounds = CGRect(x: left, y: top, width: ceil(projection.maxX - 0.5) - left,
                                height: ceil(projection.maxY - 0.5) - top)
            let clip = bounds.intersection(request.bounds.rect)
            guard !clip.isEmpty else { return }
            let region = tile.region
            placements.append(try MVGPlacement(page: id, raster: region, source: region,
                                               destination: PixelRegion(clip), operation: .replace,
                                               projection: projection))
            tiles.append(tile)
        }
        let viewport = try request.replacingPlacements(placements)
        let quality: MVGFrameQuality = isPreview || windows.count != pages.count ? .preview : .final
        return try MVGTilePageSource(tiles: tiles).prepare(viewport, quality: quality)
    }
}

/// Owns PDF replay and speculative page work for a single screen window.
@MainActor
final class PDFMetalWindow {
    private var pressure: MVGCachePressure?
    private let cache = MVGTextureCache<Int, (frame: ScreenFrame, isRefill: Bool)>(
        limit: (96 << 20) + ScreenFrame.neighborAllocationLimit, capacity: 2
    ) { entry, budget in
        for window in entry.frame.windows.values {
            for tile in window.tiles { budget.include(tile.texture) }
        }
    }
    // Slot zero is the displayed spread. Positive keys are PDF page numbers.
    var cached: ScreenFrame? {
        get { cache.peek(0)?.frame }
        set {
            if let newValue { cache.store((newValue, false), for: 0) }
            else { cache.remove(0) }
        }
    }

    init() {
        pressure = MVGCachePressure { [weak self] in self?.trimCache() }
    }

    func trimCache() {
        dropNeighbor()
        cached = nil
    }
    private var documentID = UUID()
    private var viewports = MVGViewportState()
    private var revision: UInt64 = 0
    private var leaves: [Int: (id: MVGPageID, page: ScreenPage)] = [:]

    func request(_ pages: [ScreenPage], size: CGSize) throws -> MVGViewport {
        var current = [Int: (id: MVGPageID, page: ScreenPage)]()
        let placements = try pages.map { page in
            let id: MVGPageID
            if let old = leaves[page.number], old.page.box == page.box, old.page.rotation == page.rotation,
               old.page.mode == page.mode, old.page.revision == page.revision {
                id = old.id
            } else {
                if let old = leaves[page.number] {
                    viewports.invalidate(page: old.id, region: try PixelRegion(old.page.visible))
                }
                revision &+= 1
                id = MVGPageID(document: documentID, layout: 0, leaf: UInt64(page.number), revision: revision)
            }
            current[page.number] = (id, page)
            return try MVGPlacement(page: id, raster: PixelRegion(CGRect(origin: .zero, size: page.frame.size)),
                                    source: PixelRegion(page.visible),
                                    destination: PixelRegion(page.visible.offsetBy(dx: page.frame.minX, dy: page.frame.minY)),
                                    operation: .replace)
        }
        let viewport = try viewports.request(size: size, placements: placements)
        leaves = current
        return viewport
    }

    func accepts(_ frame: MVGPresentationFrame) -> Bool { viewports.accepts(frame) }

    func submitted(_ frame: MVGPresentationFrame) { viewports.submitted(frame) }

    struct RasterSource: MVGPageSource {
        struct Result: MVGPreparedFrame {
            let frame: ScreenFrame
            let presentation: MVGPresentationFrame
        }

        let document: PDFMetalDocument
        let pages: [ScreenPage]
        let previous: ScreenFrame?
        let serial: Bool
        let trimOverscan: Bool
        let extendTrimmed: Bool
        let scrolling: Bool
        let probe: ScreenFrame.PageProbe?

        func prepare(_ viewport: MVGViewport, quality: MVGFrameQuality) async throws -> Result {
            let frame = try await ScreenFrame.render(pages, size: viewport.bounds.rect.size, document: document,
                                                     previous: previous, serial: serial, trimOverscan: trimOverscan,
                                                     extendTrimmed: extendTrimmed, scrolling: scrolling, probe: probe)
            return Result(frame: frame, presentation: try frame.presenting(viewport))
        }
    }

    private var setup: Task<(PDFMetalDocument, ScreenCompositor), Error>?
    private(set) var document: PDFDocumentRef?
    private var neighborWork: Task<Void, Never>?
    private var neighborFrame: (frame: ScreenFrame, isRefill: Bool)? {
        neighborNumber.flatMap { cache.peek($0) }
    }
    private(set) var neighborNumber: Int?

    func preview(from requested: [ScreenPage], to pages: [ScreenPage], size: CGSize,
                 vertical: Bool, continuousColumn: Bool, probe: ((String, Int, Double) -> Void)?)
        -> (ScreenFrame?, Int?, ScreenPage?) {
        let neighbor = vertical ? ScreenFrame.neighbor(from: requested, to: pages) : nil
        var preview = cached?.preview(pages, size: size)
        let refill = continuousColumn && vertical ? preview?.refill(from: requested, to: pages) : nil
        if let number = neighborNumber,
           number != (refill?.number ?? neighbor) || (refill != nil && neighborFrame != nil) {
            if vertical, let neighborFrame, let hit = cached?.addingNeighbor(neighborFrame.frame, for: pages) {
                preview = hit
                // The old margin may already be exhausted by the time this result is used.
                probe?(neighborFrame.isRefill ? "refillHit" : "hit", number, CACurrentMediaTime())
            }
            dropNeighbor()
        }
        return (preview, neighbor, refill)
    }

    private func dropNeighbor() {
        neighborWork?.cancel()
        neighborWork = nil
        if let neighborNumber { cache.remove(neighborNumber) }
        neighborNumber = nil
    }

    func prepareNeighbor(_ number: Int, size: CGSize, previous: ScreenFrame.Window? = nil,
                         probe: ((String, Int, Double) -> Void)?, lookup: (Int) -> ScreenPage?) {
        guard number > 0, cache.canPrefetch(number, pending: neighborNumber), let setup else { return }
        dropNeighbor()
        guard let page = lookup(number), page.revision == nil,
              page.frame.width <= size.width,
              page.frame.width * page.frame.height * 4 <= CGFloat(ScreenFrame.neighborLimit),
              page.visible == CGRect(origin: .zero, size: page.frame.size) else { return }
        // Deferred viewport replay has no page lookup. Leave the slot free
        // so the next live scroll sample can start the same request.
        neighborNumber = number
        probe?(previous == nil ? "prefetch" : "refill", number, CACurrentMediaTime())
        neighborWork = Task { [weak self] in
            defer {
                if !Task.isCancelled, let self, self.neighborNumber == number {
                    self.neighborWork = nil
                    if self.neighborFrame == nil { self.neighborNumber = nil }
                }
            }
            guard let (doc, _) = try? await setup.value, !Task.isCancelled,
                  let window = try? await doc.screenViewport(page: number, box: page.box,
                      rotation: page.rotation, pixels: page.frame.size, visible: page.visible,
                      previous: previous, mode: page.mode, finishFitted: previous != nil), !Task.isCancelled,
                  let self, self.neighborNumber == number else { return }
            var budget = MVGTextureBudget()
            for tile in window.tiles { budget.include(tile.texture) }
            let cost = budget.bytes
            probe?(previous == nil ? "bytes" : "refillBytes", number, Double(cost))
            guard cost <= ScreenFrame.neighborAllocationLimit else { return }
            let frame = ScreenFrame(size: size, pages: [page], windows: [number: window])
            guard self.cache.store((frame, previous != nil), for: number, prefetch: true) else { return }
            probe?(previous == nil ? "prefetched" : "refilled", number, CACurrentMediaTime())
        }
    }

    func reset(for document: PDFDocumentRef? = nil) {
        invalidateRenderer()
        self.document = document
        documentID = UUID()
        revision = 0
    }

    // A failed renderer cannot supply resources for the next replay.
    func invalidateRenderer() {
        viewports.detach()
        leaves.removeAll()
        trimCache()
        setup?.cancel()
        setup = nil
    }

    func renderer(for base: PDFPage.ScreenRevision, reusing pipeline: ScreenCompositor?)
        -> Task<(PDFMetalDocument, ScreenCompositor), Error> {
        if let setup { return setup }
        let task = Task.detached(priority: .userInitiated) {
            try Task.checkCancellation()
            guard let device = MTLCreateSystemDefaultDevice() else { throw ScreenCompositor.MVGSurfaceError.unavailable }
            #if os(macOS)
            PDFMetalDocument.prewarm()
            #endif
            return try (PDFMetalDocument(screen: base), pipeline ?? ScreenCompositor(device: device))
        }
        setup = task
        return task
    }
}
