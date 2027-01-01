import QuartzCore
import CoreGraphics
import Metal
@_spi(PDFReplay) import PDFRenderer
import XCTest

final class ViewportTests: XCTestCase {
    private typealias Window = PDFMetalDocument.Viewport

    private func read(_ window: Window, _ visible: CGRect) -> [UInt32] {
        let width = Int(visible.width)
        var bytes = [UInt32](repeating: 0, count: width * Int(visible.height))
        bytes.withUnsafeMutableBytes { storage in
            window.copies(in: visible, origin: .zero) { tile, src, dst in
                let region = MTLRegionMake2D(Int(src.minX), Int(src.minY), Int(src.width), Int(src.height))
                tile.texture.getBytes(storage.baseAddress! + 4 * (Int(dst.y) * width + Int(dst.x)),
                                      bytesPerRow: width * 4, from: region, mipmapLevel: 0)
            }
        }
        return bytes
    }

    @MainActor func testFirstPagePresentationTransfersOnce() async throws {
        let doc = try PDFMetalDocument(data: fixture("1 0 0 rg 24 22 32 32 re f 0 0 1 rg 32 30 8 16 re f"))
        let rect = CGRect(x: 0, y: 0, width: 96, height: 80)
        let view = try await doc.renderViewport(page: 1, box: .mediaBox, rotation: 0,
                                                pixels: rect.size, visible: rect)
        let tile = try XCTUnwrap(view.tiles.first)
        let device = tile.texture.device
        let queue = try XCTUnwrap(device.makeCommandQueue())
        let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: tile.texture.pixelFormat,
                                                           width: 96, height: 80, mipmapped: false)
        desc.storageMode = .shared
        let target = try XCTUnwrap(device.makeTexture(descriptor: desc))
        let cancelled = FirstPagePresentation(queue: queue, target: target)
        cancelled.cancel()
        XCTAssertFalse(cancelled.submit(tile) { _, _ in XCTFail() })
        desc.width = 95
        let small = try XCTUnwrap(device.makeTexture(descriptor: desc))
        let resized = FirstPagePresentation(queue: queue, target: small)
        XCTAssertFalse(resized.submit(tile) { _, _ in XCTFail() })

        let request = FirstPagePresentation(queue: queue, target: target)
        let result = try await doc.renderFirstPage(page: 1, box: .mediaBox, rotation: 0,
                                                   pixels: rect.size, presentation: request) { _, _ in XCTFail() }
        XCTAssertTrue(result.submitted)
        XCTAssertFalse(request.submit(tile) { _, _ in XCTFail() })
        let fence = try XCTUnwrap(queue.makeCommandBuffer())
        let completed = await withCheckedContinuation { continuation in
            fence.addCompletedHandler { continuation.resume(returning: $0.status == .completed) }
            fence.commit()
        }
        XCTAssertTrue(completed)
        var pixels = [UInt32](repeating: 0, count: 96 * 80)
        pixels.withUnsafeMutableBytes {
            target.getBytes($0.baseAddress!, bytesPerRow: 96 * 4, from: MTLRegionMake2D(0, 0, 96, 80), mipmapLevel: 0)
        }
        XCTAssertEqual(pixels, read(view, rect))
        XCTAssertNotEqual(pixels[40 * 96 + 36], pixels[40 * 96 + 26])
    }

    private final class UnavailableLayer: CAMetalLayer {
        override func nextDrawable() -> (any CAMetalDrawable)? { nil }
    }

    @MainActor func testFirstPageRecoveryUsesOnlyNewVisibleRefreshes() async throws {
        let doc = try PDFMetalDocument(data: fixture("1 0 0 rg 24 22 32 32 re f"))
        let rect = CGRect(x: 0, y: 0, width: 96, height: 80)
        let view = try await doc.renderViewport(page: 1, box: .mediaBox, rotation: 0,
                                                pixels: rect.size, visible: rect)
        let tile = try XCTUnwrap(view.tiles.first)
        let queue = try XCTUnwrap(tile.texture.device.makeCommandQueue())
        let layer = UnavailableLayer()
        layer.device = queue.device
        layer.framebufferOnly = false
        layer.drawableSize = rect.size
        layer.pixelFormat = tile.texture.pixelFormat
        let recovery = FirstPageRecovery(tile: tile, queue: queue, layer: layer)
        for time in 1...7 {
            let tick = Double(time)
            for (timestamp, visible) in [(tick, false), (tick, true), (tick, true), (tick - 1, true)] {
                XCTAssertEqual(recovery.refresh(timestamp: timestamp, visible: visible) { _, _ in XCTFail() },
                               .needsRefresh)
            }
        }
        XCTAssertEqual(recovery.refresh(timestamp: 8, visible: true) { _, _ in XCTFail() }, .fallback)
        XCTAssertEqual(recovery.refresh(timestamp: 9, visible: true) { _, _ in XCTFail() }, .fallback)
        let cancelled = FirstPageRecovery(tile: tile, queue: queue, layer: layer)
        cancelled.cancel()
        XCTAssertEqual(cancelled.refresh(timestamp: 1, visible: true) { _, _ in XCTFail() }, .cancelled)
        let resized = FirstPageRecovery(tile: tile, queue: queue, layer: layer)
        layer.drawableSize = CGSize(width: 97, height: 80)
        XCTAssertEqual(resized.refresh(timestamp: 1, visible: true) { _, _ in XCTFail() }, .fallback)
    }

    @MainActor func testViewportGridAndPan() async throws {
        let data = fixture("1 0 0 rg 24 22 32 32 re f 0 0 1 rg 32 30 8 16 re f")
        let doc = try PDFMetalDocument(data: data)
        let size = CGSize(width: 2560, height: 1920)
        let rect = CGRect(x: 451, y: 399, width: 900, height: 730)
        let start = ContinuousClock.now
        let first = try await doc.renderViewport(page: 1, box: .cropBox, rotation: 0, pixels: size, visible: rect)
        let initial = start.duration(to: .now)
        XCTAssertEqual(first.tiles.count, 9)
        let pan = rect.offsetBy(dx: 512, dy: 0)
        let begin = ContinuousClock.now
        let next = try await doc.renderViewport(page: 1, box: .cropBox, rotation: 0, pixels: size,
                                                visible: pan, previous: first)
        let elapsed = begin.duration(to: .now)
        let usage = await doc.usage()
        XCTAssertEqual(next.tiles.filter { tile in first.tiles.contains { $0.texture === tile.texture } }.count, 6)
        let fullDoc = try PDFMetalDocument(data: data)
        let fullStart = ContinuousClock.now
        let full = try await fullDoc.render(page: 1, pixels: size)
        let whole = fullStart.duration(to: .now)
        let peak = await fullDoc.usage().peakGPUBytes
        XCTAssertLessThan(usage.peakGPUBytes, peak)
        print("viewport stats first=\(initial) pan=\(elapsed) peak=\(usage.peakGPUBytes) full=\(whole) peak=\(peak)")
        for (window, area) in [(first, rect), (next, pan)] {
            let actual = read(window, area)
            var crop = [UInt32](repeating: 0, count: actual.count)
            full.texture.getBytes(&crop, bytesPerRow: Int(area.width) * 4,
                from: MTLRegionMake2D(Int(area.minX), Int(area.minY), Int(area.width), Int(area.height)), mipmapLevel: 0)
            XCTAssertNil(actual.indices.first { actual[$0] != crop[$0] })
            XCTAssertNil(actual.indices.first { i in
                let x = i % Int(area.width) + Int(area.minX)
                let y = i / Int(area.width) + Int(area.minY)
                let red = (512..<1536).contains(x) && (512..<1536).contains(y)
                let blue = (768..<1024).contains(x) && (768..<1280).contains(y)
                return actual[i] != (blue ? 0xff0000ff : red ? 0xffff0000 : 0xffffffff)
            })
        }
    }

    @MainActor func testOversizePageEdges() async throws {
        let doc = try PDFMetalDocument(data: fixture("1 0 0 rg 8 10 80 60 re f"))
        let size = CGSize(width: 40000, height: 30000)
        let area = CGRect(x: 39253, y: 29393, width: 747, height: 607)
        let start = ContinuousClock.now
        let view = try await doc.renderViewport(page: 1, box: .cropBox, rotation: 0, pixels: size, visible: area)
        let time = start.duration(to: .now)
        let usage = await doc.usage()
        XCTAssertTrue(view.tiles.allSatisfy { $0.texture.width <= 512 && $0.texture.height <= 512 })
        XCTAssertLessThan(usage.peakGPUBytes, 16 << 20)
        XCTAssertTrue(read(view, area).allSatisfy { $0 == 0xffff0000 })
        print("viewport stats oversize=\(time) peak=\(usage.peakGPUBytes)")
    }
}

extension ViewportTests {
    @MainActor func testViewportPanCost() async throws {
        try await measurePan(distance: 512)
        try await measurePan(distance: 1024)
    }

    @MainActor private func measurePan(distance: CGFloat) async throws {
        let data = fixture("1 0 0 rg 24 22 32 32 re f 0 0 1 rg 32 30 8 16 re f")
        let size = CGSize(width: 16000, height: 12000)
        let area = CGRect(x: 4096, y: 3072, width: 2048, height: 1536)
        let moved = area.offsetBy(dx: distance, dy: 0)
        let doc = try PDFMetalDocument(data: data)
        let legacy = try PDFMetalDocument(data: data)
        var window: Window?
        var old: PDFReplayTile?
        var gridTimes = [Double](), singleTimes = [Double]()
        for i in 0...11 {
            let visible = i.isMultiple(of: 2) ? area : moved
            let t = CACurrentMediaTime()
            window = try await doc.renderViewport(page: 1, box: .cropBox, rotation: 0, pixels: size,
                                                  visible: visible, previous: window)
            let t1 = CACurrentMediaTime()
            let region = visible.insetBy(dx: -128, dy: -256)
            let next = try await legacy.render(page: 1, pixels: size, region: region)
            withExtendedLifetime(old) {}
            old = next
            if i > 0 {
                gridTimes.append((t1 - t) * 1000)
                singleTimes.append((CACurrentMediaTime() - t1) * 1000)
            }
        }
        let grid = await doc.usage().peakGPUBytes
        let single = await legacy.usage().peakGPUBytes
        XCTAssertLessThan(grid, single)
        let final = try XCTUnwrap(window)
        let cached = try await doc.renderViewport(page: 1, box: .cropBox, rotation: 0, pixels: size,
                                                 visible: moved.insetBy(dx: 12, dy: 24), previous: final)
        XCTAssertEqual(cached.tiles.count, final.tiles.count)
        XCTAssertTrue(zip(cached.tiles, final.tiles).allSatisfy { $0.texture === $1.texture })
        print("viewport stats distance=\(distance) grid_ms=\(gridTimes.sorted()[5]) peak=\(grid) original_ms=\(singleTimes.sorted()[5]) peak=\(single)")
    }
}
