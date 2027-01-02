import CoreGraphics
import Foundation
@_spi(PDFReplay) import MVG
@_spi(PDFRendering) import PDFCore

extension PDFMetalDocument {
    /// Coordinates are integral pixels on the rotated page, with a top-left origin.
    @_spi(PDFReplay) public struct Viewport: Sendable {
        package let owner: PDFMetalDocument
        fileprivate let page: Int
        fileprivate let box: PDFDisplayBox
        fileprivate let rotation: Int32
        fileprivate let pixels: CGSize
        fileprivate var mode: AnnotationMode = .screen
        public let coverage: CGRect
        package var pageSize: CGSize { pixels }
        fileprivate var trimmed = false
        public let tiles: [PDFReplayTile]

        // Use the same intersections for the screen blit and CPU readback tests.
        public func copies(in visible: CGRect, origin: CGPoint,
                           _ copy: (PDFReplayTile, CGRect, CGPoint) -> Void) {
            for tile in tiles {
                let r = tile.region
                let bounds = CGRect(x: r.x, y: r.y, width: r.width, height: r.height)
                let hit = bounds.intersection(visible)
                guard !hit.isEmpty else { continue }
                copy(tile, hit.offsetBy(dx: -bounds.minX, dy: -bounds.minY),
                     CGPoint(x: origin.x + (hit.minX - visible.minX),
                             y: origin.y + (hit.minY - visible.minY)))
            }
        }
    }

    private static func gridStep(_ length: CGFloat) -> Int {
        length >= 1_536 ? 1_024 : 512
    }

    @_spi(PDFReplay) public nonisolated static func usesViewportGrid(pixels: CGSize, visible: CGRect) -> Bool {
        let total = pixels.width * pixels.height
        // Small pages and nearly fitted pages benefit from a single submission.
        return total > 16_000_000 || (total > 4_194_304 && visible.width * visible.height < total / 2)
    }

    @_spi(PDFReplay) public nonisolated static func viewportCoverage(pixels: CGSize, visible: CGRect) -> CGRect {
        let page = CGRect(origin: .zero, size: pixels)
        if !usesViewportGrid(pixels: pixels, visible: visible) {
            return visible.insetBy(dx: -128, dy: -256).intersection(page)
        }
        let dx = CGFloat(gridStep(visible.width)), dy = CGFloat(gridStep(visible.height))
        let left = floor(visible.minX / dx) * dx
        let top = floor(visible.minY / dy) * dy
        return CGRect(x: left, y: top, width: ceil(visible.maxX / dx) * dx - left,
                      height: ceil(visible.maxY / dy) * dy - top).intersection(page)
    }

    // When a large zoom-out replaces every texture, keep a small pan margin
    // around each visible fragment without rasterizing the full scroll buffer.
    package nonisolated static func smallCoverage(pixels: CGSize, visible: CGRect, shrinking: Bool) -> CGRect {
        let normal = viewportCoverage(pixels: pixels, visible: visible)
        guard shrinking else { return normal }
        let tight = visible.insetBy(dx: -8, dy: -8).intersection(normal)
        return tight.width * tight.height <= normal.width * normal.height * 0.8 ? tight : normal
    }

    // Prepare serially on the document actor, then let the next page start
    // while this single tile is submitted. The caller bounds outstanding work.
    package func prepareSmallViewport(page: Int, box: PDFDisplayBox, rotation: Int32, pixels: CGSize,
                                      visible: CGRect, shrinking: Bool = false) async throws -> @Sendable () async throws -> Viewport {
        let bounds = CGRect(origin: .zero, size: pixels)
        guard bounds.integral == bounds, bounds.contains(visible), !visible.isEmpty,
              visible.integral == visible, pixels.width * pixels.height <= 1_048_576 else {
            throw PDFUnsupported("small viewport dimensions")
        }
        let area = Self.smallCoverage(pixels: pixels, visible: visible, shrinking: shrinking)
        let work = try await preparePage(page: page, box: box, rotation: rotation,
                                         pixels: pixels, region: area, annotations: .screen,
                                         displayZoom: nil, coverage: area)
        return {
            try Task.checkCancellation()
            let tile = try await self.submitPage(work, page: page, box: box, rotation: rotation,
                                                 pixels: pixels, annotations: .screen)
            MVGFrameTrace.current?.viewportReady()
            return Viewport(owner: self, page: page, box: box, rotation: rotation,
                            pixels: pixels, coverage: area,
                            trimmed: area != Self.viewportCoverage(pixels: pixels, visible: visible), tiles: [tile])
        }
    }

    /// Keep only the current window of tiles. A pan borrows matching output
    /// textures from the last complete frame, never from another revision.
    @_spi(PDFReplay) public func renderViewport(page: Int, box: PDFDisplayBox, rotation: Int32,
                                               pixels: CGSize, visible: CGRect,
                                               previous: Viewport? = nil) async throws -> Viewport {
        try await screenViewport(page: page, box: box, rotation: rotation, pixels: pixels,
                                 visible: visible, previous: previous, mode: .screen)
    }

    // Finish a fitted page from one edge only. Both tiles share an integral
    // boundary, so translucent pixels at the seam are composited exactly once.
    package nonisolated static func fittedStrip(_ old: CGRect, in bounds: CGRect) -> CGRect? {
        guard !old.isEmpty, bounds.contains(old), old.width == bounds.width,
              old.height < bounds.height, bounds.width * bounds.height <= 2_097_152,
              old.minY == 0 || old.maxY == bounds.maxY else { return nil }
        return CGRect(x: 0, y: old.minY == 0 ? old.maxY : 0,
                      width: bounds.width, height: bounds.height - old.height)
    }

    private nonisolated static func panStrip(_ old: CGRect, visible: CGRect, limit: CGRect) -> CGRect? {
        guard old.intersects(visible), !old.contains(visible) else { return nil }
        let needed = old.union(visible)
        guard needed.width - old.width <= 64, needed.height - old.height <= 64 else { return nil }
        let strip: CGRect
        if needed.width == old.width {
            let y = visible.minY < old.minY ? old.minY - 64 : old.maxY
            strip = CGRect(x: old.minX, y: y, width: old.width, height: 64)
        } else if needed.height == old.height {
            let x = visible.minX < old.minX ? old.minX - 64 : old.maxX
            strip = CGRect(x: x, y: old.minY, width: 64, height: old.height)
        } else { return nil }
        let clipped = strip.intersection(limit)
        return old.union(clipped).contains(visible) ? clipped : nil
    }

    package func screenViewport(page: Int, box: PDFDisplayBox, rotation: Int32, pixels: CGSize,
                                visible: CGRect, previous: Viewport?, mode: AnnotationMode,
                                tileLimit: Int? = nil, extendTrimmed: Bool = true, finishFitted: Bool = false,
                                prepared: (@Sendable () -> Void)? = nil) async throws -> Viewport {
        try Task.checkCancellation()
        let bounds = CGRect(origin: .zero, size: pixels)
        guard pixels.width > 0, pixels.height > 0, max(pixels.width, pixels.height) < 1e7,
              bounds.integral == bounds, !visible.isEmpty, visible.integral == visible,
              bounds.contains(visible), visible.width * visible.height <= 32_000_000 else {
            throw PDFUnsupported("viewport dimensions")
        }
        let area = tileLimit == nil ? Self.viewportCoverage(pixels: pixels, visible: visible) : visible
        let grid = Self.usesViewportGrid(pixels: pixels, visible: visible)
        let dx = max(1, tileLimit ?? (grid ? Self.gridStep(visible.width) : Int(area.width)))
        let dy = max(1, tileLimit ?? (grid ? Self.gridStep(visible.height) : Int(area.height)))
        var retained = [Int: PDFReplayTile]()
        if tileLimit == nil, let previous, previous.mode == mode, previous.owner === self, previous.page == page, previous.box == box,
           previous.rotation == rotation, previous.pixels == pixels {
            if previous.coverage.contains(grid ? area : visible) { return previous }
            // Extend a tight zoom window once. Keep a single non-overlapping
            // strip; a diagonal move or another miss returns to normal coverage.
            let finish = finishFitted && visible == bounds && previous.tiles.count == 1
            let extend = extendTrimmed && previous.trimmed && !grid && area.contains(previous.coverage)
            if let strip = finish ? Self.fittedStrip(previous.coverage, in: bounds)
                : (extend ? Self.panStrip(previous.coverage, visible: visible, limit: area) : nil) {
                let work = try await preparePage(page: page, box: box, rotation: rotation,
                                                 pixels: pixels, region: strip, annotations: mode,
                                                 displayZoom: nil, coverage: strip)
                prepared?()
                let tile = try await submitPage(work, page: page, box: box, rotation: rotation,
                                                pixels: pixels, annotations: mode)
                MVGFrameTrace.current?.viewportReady()
                return Viewport(owner: self, page: page, box: box, rotation: rotation, pixels: pixels,
                                mode: mode, coverage: previous.coverage.union(strip), tiles: previous.tiles + [tile])
            }
            for tile in previous.tiles {
                retained[tile.region.y * Int(pixels.width) + tile.region.x] = tile
            }
        }
        var tiles = [PDFReplayTile]()
        var pending = [CGRect]()
        for y in stride(from: Int(area.minY), to: Int(area.maxY), by: dy) {
            for x in stride(from: Int(area.minX), to: Int(area.maxX), by: dx) {
                try Task.checkCancellation()
                let w = min(dx, Int(area.maxX) - x)
                let h = min(dy, Int(area.maxY) - y)
                if let tile = retained[y * Int(pixels.width) + x], tile.region.width == w, tile.region.height == h {
                    tiles.append(tile)
                } else {
                    pending.append(CGRect(x: x, y: y, width: w, height: h))
                }
            }
        }
        // Prepare serially so the first region installs the compiled scene.
        // Overlap GPU work with the next preparation, with at most two tickets.
        try await withThrowingTaskGroup(of: PDFReplayTile.self) { group in
            var inFlight = 0
            for region in pending {
                try Task.checkCancellation()
                if inFlight == (tileLimit == nil ? 2 : 1), let tile = try await group.next() {
                    tiles.append(tile)
                    inFlight -= 1
                }
                let work = try await preparePage(page: page, box: box, rotation: rotation,
                                                 pixels: pixels, region: region,
                                                 annotations: mode, displayZoom: nil, coverage: tileLimit == nil ? area : region)
                if pending.count == 1 { prepared?() }
                group.addTask {
                    try await self.submitPage(work, page: page, box: box, rotation: rotation,
                                              pixels: pixels, annotations: mode)
                }
                inFlight += 1
            }
            for try await tile in group { tiles.append(tile) }
        }
        try Task.checkCancellation()
        MVGFrameTrace.current?.viewportReady()
        return Viewport(owner: self, page: page, box: box, rotation: rotation, pixels: pixels,
                        mode: mode, coverage: area, tiles: tiles)
    }
}
