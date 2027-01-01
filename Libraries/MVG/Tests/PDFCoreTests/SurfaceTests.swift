import MetalKit
@_spi(PDFRendering) import PDFCore
@_spi(PDFReplay) import PDFRenderer
@_spi(Reader) import MVGPresentation
@_spi(PDFRendering) @testable import PDFViewer
import XCTest

final class SurfaceTests: XCTestCase {
    private let content = "1 0 0 rg 8 10 40 40 re f 0 0 1 rg 48 10 40 40 re f"

    @MainActor private func pixels(_ frame: ScreenFrame, preferCompute: Bool = true,
                                  tints: [MVGFrameTint] = []) async throws -> [UInt32] {
        let device = try XCTUnwrap(MTLCreateSystemDefaultDevice())
        let engine = try ScreenCompositor(device: device, preferCompute: preferCompute)
        #if os(macOS)
        if device.supportsFamily(.apple4) || device.supportsFamily(.mac2) {
            XCTAssertEqual(engine.usesCompute, preferCompute)
        }
        #endif
        let w = Int(frame.size.width), h = Int(frame.size.height)
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm,
            width: w, height: h, mipmapped: false)
        descriptor.storageMode = .shared
        descriptor.usage = [.renderTarget, .shaderWrite]
        let texture = try XCTUnwrap(device.makeTexture(descriptor: descriptor))
        if frame.isPreview && frame.pages.isEmpty {
            let seed = [UInt32](repeating: 0xffff00ff, count: w * h)
            seed.withUnsafeBytes {
                texture.replace(region: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0,
                                withBytes: $0.baseAddress!, bytesPerRow: w * 4)
            }
        }
        let request = try PDFMetalWindow().request(frame.pages, size: frame.size)
        let buffer = try engine.encode(frame.presenting(request), into: texture, tints: tints)
        let ok = await withCheckedContinuation { continuation in
            buffer.addCompletedHandler { continuation.resume(returning: $0.status == .completed) }
            buffer.commit()
        }
        XCTAssertTrue(ok)
        var result = [UInt32](repeating: 0, count: w * h)
        result.withUnsafeMutableBytes {
            texture.getBytes($0.baseAddress!, bytesPerRow: w * 4, from: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0)
        }
        return result
    }

    @MainActor func testLinkPreviewAndLandingUseTheSameMetalGeometry() async throws {
        let document = try PDFMetalDocument(data: fixture(content))
        let pageRect = CGRect(x: 8, y: 12, width: 128, height: 96)
        var page = ScreenPage(number: 1, box: .mediaBox, rotation: 0, frame: pageRect,
                              visible: CGRect(origin: .zero, size: pageRect.size))
        let from = CGRect(x: 0.125, y: 0.125, width: 0.25, height: 0.25)
        let moved = from.offsetBy(dx: 0.5, dy: 0.5)
        let resized = CGRect(origin: from.origin, size: CGSize(width: 0.5, height: 0.375))
        let size = CGSize(width: 144, height: 120)
        let cases: [(String?, CGRect)] = [(nil, moved), (nil, resized), ("Page 2", resized)]
        for (title, to) in cases {
            let replacement = ScreenLinkOverlays.Replacement(page: 1, annotationIndex: 1, rect: to)
            page.linkRegions = [
                ScreenLinkRegion(rect: from, title: nil, density: 1, annotationIndex: 0),
                ScreenLinkRegion(rect: from, title: title, density: 1, selection: .resize, annotationIndex: 1)
            ]
            let source = try await ScreenFrame.render([page], size: size, document: document, previous: nil)
            let before = source.linkRegions(overlays: .init())
            let moving = source.linkRegions(overlays: .init(replacement: replacement))
            page.linkRegions[1] = ScreenLinkRegion(rect: to, title: title, density: 1, selection: .resize, annotationIndex: 1)
            let landed = ScreenFrame(size: size, pages: [page], windows: source.windows)
            let after = landed.linkRegions(overlays: .init())
            XCTAssertEqual(moving.count, 2)
            XCTAssertEqual(moving[0], before[0])
            XCTAssertNotEqual(moving[1].rect, before[1].rect)
            XCTAssertEqual(moving, after)
            func tints(_ links: [ScreenLinkRegion]) -> [MVGFrameTint] {
                links.map { MVGFrameTint(rect: $0.rect, color: SIMD4(0.16, 0.61, 0.94, $0.title == nil ? 0.16 : 0.72)) }
                    + links.flatMap(\.selectionTints)
            }
            let previewPixels = try await pixels(source, tints: tints(moving))
            let landingPixels = try await pixels(landed, tints: tints(after))
            XCTAssertEqual(previewPixels, landingPixels)
        }
    }

    @MainActor func testLinkMoveBindsSelectionToTheMatchingRevision() throws {
        let originalBounds = CGRect(x: 8, y: 8, width: 16, height: 12)
        let movedBounds = originalBounds.offsetBy(dx: 30, dy: 20)
        func document(_ bounds: CGRect) throws -> (PDFDocument, PDFAnnotation) {
            let document = try XCTUnwrap(PDFDocument(data: fixture(content)))
            let page = try XCTUnwrap(document.page(at: 0))
            page.addAnnotation(PDFAnnotation(bounds: originalBounds, forType: .link, withProperties: nil))
            let link = PDFAnnotation(bounds: bounds, forType: .link, withProperties: nil)
            page.addAnnotation(link)
            return (document, link)
        }
        let (original, link) = try document(originalBounds)
        let (updated, moved) = try document(movedBounds)
        let (unrelated, _) = try document(originalBounds)
        let view = PDFView(frame: CGRect(x: 0, y: 0, width: 144, height: 120))
        view.document = original
        view.linkRegionDisplay = .regions
        let page = try XCTUnwrap(link.page)
        let frame = view.convert(originalBounds, from: page)
        XCTAssertFalse(frame.isEmpty)
        let corner = CGPoint(x: frame.minX - 2, y: frame.minY - 2)
        view.selectLinkRegion(link)
        XCTAssertNil(view.selectedLinkResizeHandle(at: corner, radius: 12))
        view.selectLinkRegion(link, resizeHandles: true)
        let handle = view.selectedLinkResizeHandle(at: corner, radius: 12)
        XCTAssertEqual(handle?.horizontal, -1)
        XCTAssertEqual(handle?.vertical, -1)
        XCTAssertNil(view.selectedLinkResizeHandle(at: CGPoint(x: frame.midX, y: frame.midY), radius: 12))
        view.previewLinkRegion(link, at: movedBounds)
        XCTAssertNil(view.replacementForLinkRegion(in: updated))
        view.previewLinkRegion(link, at: movedBounds, awaitingRevision: true)
        view.clearLinkRegionPreview(unlessAwaitingRevision: true)
        XCTAssertNil(view.replacementForLinkRegion(in: unrelated))
        XCTAssertTrue(view.replacementForLinkRegion(in: updated) === moved)
        view.document = updated
        XCTAssertTrue(view.selectedLinkRegion === moved)
        XCTAssertNil(view.replacementForLinkRegion(in: original))
    }

    @MainActor func testPageAndTransparentMargin() async throws {
        let document = try PDFMetalDocument(data: fixture(content))
        let rect = CGRect(x: 5, y: 7, width: 96, height: 80)
        let page = ScreenPage(number: 1, box: .mediaBox, rotation: 0, frame: rect,
                              visible: CGRect(origin: .zero, size: rect.size))
        let size = CGSize(width: 112, height: 92)
        let frame = try await ScreenFrame.render([page], size: size, document: document, previous: nil)
        let result = try await pixels(frame)
        for (i, pixel) in result.enumerated() {
            let x = i % 112, y = i / 112
            var expected: UInt32 = rect.contains(CGPoint(x: x, y: y)) ? 0xffffffff : 0
            if (37..<77).contains(y), (13..<93).contains(x) { expected = x < 53 ? 0xffff0000 : 0xff0000ff }
            guard pixel == expected else { return XCTFail("Mismatch at \(x), \(y)") }
        }
        let next = ScreenPage(number: 2, box: .mediaBox, rotation: 0, frame: rect, visible: page.visible)
        XCTAssertTrue(frame.preview([next], size: size).pages.isEmpty)
        XCTAssertTrue(frame.canReplaceInPlace(with: [next], size: size))
        XCTAssertFalse(frame.canReplaceInPlace(with: [page], size: size))
        XCTAssertFalse(frame.canReplaceInPlace(with: [page, next], size: size))
        XCTAssertFalse(frame.canReplaceInPlace(with: [next], size: rect.size))
        let moved = ScreenPage(number: 2, box: .mediaBox, rotation: 0,
                               frame: rect.offsetBy(dx: 1, dy: 0), visible: page.visible)
        XCTAssertFalse(frame.canReplaceInPlace(with: [moved], size: size))
        XCTAssertFalse(frame.preview([page], size: size).canReplaceInPlace(with: [next], size: size))
    }

    @MainActor func testPanAcrossTileBoundary() async throws {
        let document = try PDFMetalDocument(data: fixture(content))
        let size = CGSize(width: 640, height: 480)
        var previous: ScreenFrame?
        for left in [2000, 2100] {
            let page = ScreenPage(number: 1, box: .mediaBox, rotation: 0,
                frame: CGRect(x: -left, y: -1300, width: 4608, height: 3840),
                visible: CGRect(x: left, y: 1300, width: 640, height: 480))
            let frame = try await ScreenFrame.render([page], size: size, document: document, previous: previous)
            let tiles = try XCTUnwrap(frame.windows[1]).tiles
            if let old = previous?.windows[1] {
                XCTAssertTrue(tiles.contains { tile in old.tiles.contains { $0.texture === tile.texture } })
            }
            let result = try await pixels(frame)
            // PDF bottom-left coordinates, magnified 48x. The split is at x=48 and top at y=50.
            for (i, pixel) in result.enumerated() {
                let x = i % 640 + left, y = i / 640 + 1300
                let expected: UInt32 = y < 1440 ? 0xffffffff : (x < 2304 ? 0xffff0000 : 0xff0000ff)
                guard pixel == expected else { return XCTFail("Mismatch at \(x), \(y)") }
            }
            previous = frame
        }
    }

    @MainActor func testClippedSpreadAndZoomPreview() async throws {
        let document = try PDFMetalDocument(data: fixture(content, second: "0 1 0 rg 0 0 96 80 re f"))
        let size = CGSize(width: 113, height: 79)
        func page(_ n: Int, _ x: Int, _ y: Int, _ w: Int, _ h: Int) -> ScreenPage {
            let rect = CGRect(x: x, y: y, width: w, height: h)
            let hit = rect.intersection(CGRect(origin: .zero, size: size))
            return ScreenPage(number: n, box: .mediaBox, rotation: 0, frame: rect,
                              visible: hit.offsetBy(dx: -rect.minX, dy: -rect.minY))
        }
        let pages = [page(1, -39, -5, 96, 80), page(2, 61, 3, 96, 80)]
        let frame = try await ScreenFrame.render(pages, size: size, document: document, previous: nil)
        let preview = frame.preview([page(1, 3, 4, 48, 40), page(2, 60, -9, 144, 120)], size: size)
        XCTAssertTrue(preview.isZoomPreview)
        XCTAssertTrue(!frame.preview(pages, size: size).isZoomPreview)
        let final = try await ScreenFrame.render(preview.pages, size: size, document: document, previous: frame)
        XCTAssertTrue(!final.isZoomPreview)
        XCTAssertEqual(final.windows.count, 2)
        for candidate in [frame, preview, final] {
            let actual = try await pixels(candidate)
            let reference = try await pixels(candidate, preferCompute: false)
            for i in actual.indices {
                let x = i % 113, y = i / 113
                var expected: UInt32 = 0
                if candidate.pages == preview.pages {
                    if x >= 60 { expected = 0xff00ff00 }
                    if (3..<51).contains(x), (4..<44).contains(y) { expected = 0xffffffff }
                    if (7..<47).contains(x), (19..<39).contains(y) { expected = x < 27 ? 0xffff0000 : 0xff0000ff }
                } else {
                    if x >= 61, y >= 3 { expected = 0xff00ff00 }
                    if x < 57, y < 75 { expected = 0xffffffff }
                    if x < 49, (25..<65).contains(y) { expected = x < 9 ? 0xffff0000 : 0xff0000ff }
                }
                guard actual[i] == expected, reference[i] == expected else {
                    return XCTFail("Mismatch at \(x), \(y), preview \(candidate.isPreview)")
                }
            }
        }
    }

    @MainActor func testSpreadReplacementClearsOldPixelsAndKeepsValidPages() async throws {
        let document = try PDFMetalDocument(data: fixture("1 0 0 rg 0 0 96 80 re f",
                                                          second: "0 1 0 rg 0 0 96 80 re f"))
        let size = CGSize(width: 200, height: 80)
        func page(_ number: Int, _ x: Int) -> ScreenPage {
            ScreenPage(number: number, box: .mediaBox, rotation: 0,
                       frame: CGRect(x: x, y: 0, width: 96, height: 80),
                       visible: CGRect(x: 0, y: 0, width: 96, height: 80))
        }
        let spread = [page(1, 0), page(2, 104)]
        let frame = try await ScreenFrame.render(spread, size: size, document: document, previous: nil)
        let empty = frame.preview([page(3, 0), page(4, 104)], size: size)
        let partial = frame.preview([page(2, 0), page(3, 104)], size: size)
        let failed = try await ScreenFrame.render([page(3, 0), page(2, 104)], size: size,
                                                  document: document, previous: nil)
        XCTAssertEqual(failed.windows.keys.sorted(), [2])
        for (candidate, left, right) in [(frame, UInt32(0xffff0000), UInt32(0xff00ff00)),
                                         (empty, 0, 0), (partial, 0xff00ff00, 0), (failed, 0, 0xff00ff00)] {
            let actual = try await pixels(candidate)
            for i in actual.indices {
                let x = i % 200
                let expected: UInt32 = x < 96 ? left : (x >= 104 ? right : 0)
                guard actual[i] == expected else { return XCTFail("Incorrect spread pixel at \(i)") }
            }
        }
    }

    func testMotionSubmissionLimitAndLateCallbacks() {
        for newestFirst in [true, false] {
            var queue = ScreenSubmissions()
            let first = queue.begin(zoomPreview: nil)
            XCTAssertFalse(queue.allows(generation: 2, preview: true))
            XCTAssertTrue(queue.allows(generation: 2, preview: true, stream: true))
            let second = queue.begin(zoomPreview: 2)
            XCTAssertFalse(queue.allows(generation: 2, preview: false, stream: true))
            XCTAssertFalse(queue.allows(generation: 3, preview: true, stream: true))
            XCTAssertEqual(queue.finish(newestFirst ? second : first), newestFirst)
            XCTAssertEqual(queue.allows(generation: 3, preview: true, stream: true), !newestFirst)
            XCTAssertEqual(queue.finish(newestFirst ? first : second), !newestFirst)
            XCTAssertFalse(queue.busy)
        }
    }

    @MainActor func testMotionPreviewCoverage() async throws {
        let doc = try PDFMetalDocument(data: fixture(content))
        let size = CGSize(width: 256, height: 160)
        func page(_ y: Int, _ width: Int = 768) -> ScreenPage {
            ScreenPage(number: 1, box: .mediaBox, rotation: 0,
                       frame: CGRect(x: 0, y: -y, width: width, height: width * 5 / 6),
                       visible: CGRect(x: 0, y: y, width: 256, height: 160))
        }
        let first = try await ScreenFrame.render([page(0)], size: size, document: doc, previous: nil)
        let pan = [page(128)]
        XCTAssertTrue(ScreenFrame.continuesPan(from: first.pages, to: pan))
        XCTAssertFalse(ScreenFrame.continuesPan(from: first.pages, to: [page(300)]))
        XCTAssertTrue(first.preview(pan, size: size).coversViewport(pan))
        let zoom = [page(480, 1536)]
        XCTAssertFalse(ScreenFrame.continuesPan(from: first.pages, to: zoom))
        XCTAssertTrue(first.preview(zoom, size: size).coversPreview(zoom))
        XCTAssertFalse(first.preview(zoom, size: size).coversViewport(zoom))
        let missing = [page(700, 1536)]
        XCTAssertFalse(first.preview(missing, size: size).coversPreview(missing))
        var rotated = pan
        rotated[0] = ScreenPage(number: 1, box: .mediaBox, rotation: 90,
                                frame: pan[0].frame, visible: pan[0].visible)
        XCTAssertFalse(ScreenFrame.continuesPan(from: first.pages, to: rotated))
        XCTAssertFalse(first.preview(rotated, size: size).coversPreview(rotated))
        let image = try await pixels(first.preview(pan, size: size))
        for i in image.indices {
            let red = i % 256 >= 64 && i / 256 + 128 >= 240
            guard image[i] == (red ? 0xffff0000 : 0xffffffff) else {
                return XCTFail("Incorrect moving page at pixel \(i)")
            }
        }
    }

    func testResumeProtectsOnlyFirstMotionFrame() {
        var queue = ScreenSubmissions()
        let first = queue.begin(zoomPreview: nil, time: 1)
        XCTAssertTrue(queue.finish(first))
        let resumed = queue.begin(zoomPreview: 2, time: 1.5, continuous: true)
        XCTAssertFalse(queue.allows(generation: 2, preview: false))
        XCTAssertFalse(queue.allows(generation: 3, preview: true, stream: true))
        XCTAssertFalse(queue.finish(first))
        XCTAssertFalse(queue.allows(generation: 3, preview: true, stream: true))
        XCTAssertTrue(queue.finish(resumed))
        let next = queue.begin(zoomPreview: nil, time: 1.53, continuous: true)
        XCTAssertTrue(queue.allows(generation: 4, preview: true, stream: true))
        XCTAssertTrue(queue.finish(next))
    }

    func testCachedPanOverlapAfterIdle() {
        for rate in [60, 120] {
            for newestFirst in [true, false] {
                var queue = ScreenSubmissions()
                let initial = queue.begin(zoomPreview: nil, time: 0)
                XCTAssertTrue(queue.finish(initial))
                let first = queue.begin(zoomPreview: nil, time: 1, continuous: true, motionRate: rate)
                let early = 1 + 1.1 / Double(rate), next = 1 + 1.9 / Double(rate)
                XCTAssertFalse(queue.allows(generation: 3, preview: false, stream: true, motionTime: early))
                XCTAssertFalse(queue.allows(generation: 4, preview: false, motionTime: next))
                XCTAssertFalse(queue.allows(generation: 4, preview: true, stream: true, motionTime: next))
                XCTAssertFalse(queue.allows(generation: 4, preview: false, stream: true))
                XCTAssertTrue(queue.allows(generation: 4, preview: false, stream: true, motionTime: next))
                let second = queue.begin(zoomPreview: nil, time: next, continuous: true, motionRate: rate)
                XCTAssertFalse(queue.allows(generation: 5, preview: false, stream: true, motionTime: 1.1))
                XCTAssertEqual(queue.finish(newestFirst ? second : first), newestFirst)
                XCTAssertEqual(queue.allows(generation: 5, preview: false, stream: true, motionTime: 1.1), !newestFirst)
                XCTAssertEqual(queue.finish(newestFirst ? first : second), !newestFirst)
                XCTAssertFalse(queue.busy)
            }
        }
    }

    func testCoveredZoomOverlapAfterIdle() {
        for rate in [60, 120] {
            for newestFirst in [true, false] {
                var queue = ScreenSubmissions()
                let idle = queue.begin(zoomPreview: nil, time: 0)
                XCTAssertTrue(queue.finish(idle))
                let first = queue.begin(zoomPreview: 2, time: 1, continuous: true, motionRate: rate)
                let early = 1 + 2.1 / Double(rate), next = 1 + 2.9 / Double(rate)
                XCTAssertFalse(queue.allows(generation: 3, preview: true, stream: true, motionTime: early))
                XCTAssertFalse(queue.allows(generation: 4, preview: true, motionTime: next))
                XCTAssertFalse(queue.allows(generation: 4, preview: true, stream: true))
                XCTAssertFalse(queue.allows(generation: 2, preview: true, stream: true, motionTime: next))
                XCTAssertFalse(queue.allows(generation: 2, preview: false, stream: true, motionTime: next))
                XCTAssertFalse(queue.allows(generation: 4, preview: false, stream: true, motionTime: next))
                XCTAssertTrue(queue.allows(generation: 4, preview: true, stream: true, motionTime: next))
                let second = queue.begin(zoomPreview: 4, time: next, continuous: true, motionRate: rate)
                XCTAssertFalse(queue.allows(generation: 4, preview: false))
                XCTAssertEqual(queue.finish(newestFirst ? second : first), newestFirst)
                XCTAssertEqual(queue.allows(generation: 4, preview: false), !newestFirst)
                XCTAssertEqual(queue.finish(newestFirst ? first : second), !newestFirst)
                XCTAssertFalse(queue.busy)
            }
        }
    }

    @MainActor func testFittedScrollCoverageAndPixels() async throws {
        let doc = try PDFMetalDocument(data: fixture(content))
        let size = CGSize(width: 768, height: 160)
        func page(_ y: Int) -> ScreenPage {
            ScreenPage(number: 1, box: .mediaBox, rotation: 0,
                       frame: CGRect(x: 0, y: -y, width: 768, height: 640),
                       visible: CGRect(x: 0, y: y, width: 768, height: 160))
        }
        let top = page(0)
        XCTAssertEqual(ScreenFrame.scrollRegion(top, previous: nil, remaining: 768 * 640 * 4 - 1), top.visible)
        let zoomed = ScreenPage(number: 1, box: .mediaBox, rotation: 0,
                                frame: CGRect(x: 0, y: 0, width: 1536, height: 2048),
                                visible: CGRect(x: 0, y: 0, width: 1280, height: 1024))
        let zoomedPage = CGRect(origin: .zero, size: zoomed.frame.size)
        XCTAssertEqual(ScreenFrame.scrollRegion(zoomed, previous: nil, remaining: 96 << 20), zoomedPage)
        let narrow = ScreenPage(number: 1, box: .mediaBox, rotation: 0, frame: zoomed.frame,
                                visible: CGRect(x: 0, y: 0, width: 900, height: 1024))
        XCTAssertEqual(ScreenFrame.scrollRegion(narrow, previous: nil, remaining: 96 << 20), narrow.visible)
        let large = ScreenPage(number: 1, box: .mediaBox, rotation: 0,
                               frame: CGRect(x: 0, y: 0, width: 768, height: 6144), visible: top.visible)
        XCTAssertEqual(ScreenFrame.scrollRegion(large, previous: nil, remaining: 96 << 20), large.visible)
        let frame = try await ScreenFrame.render([top], size: size, document: doc,
                                                 previous: nil, scrolling: true)
        let target = ScreenPage(number: 2, box: .mediaBox, rotation: 0,
                                frame: page(224).frame, visible: page(224).visible)
        XCTAssertTrue(frame.canReplaceColumn(with: [target], size: size))
        XCTAssertTrue(frame.preview([target], size: size).pages.isEmpty)
        XCTAssertFalse(frame.canReplaceColumn(with: [page(224)], size: size))
        let shifted = ScreenPage(number: 2, box: .mediaBox, rotation: 0,
                                 frame: target.frame.offsetBy(dx: 8, dy: 0), visible: target.visible)
        XCTAssertFalse(frame.canReplaceColumn(with: [shifted], size: size))
        for y in [480, 224, 0] {
            let preview = frame.preview([page(y)], size: size)
            XCTAssertTrue(preview.coversViewport([page(y)]))
            let image = try await pixels(preview)
            for i in image.indices {
                let x = i % 768, row = y + i / 768
                let colored = (64..<704).contains(x) && (240..<560).contains(row)
                let expected: UInt32 = colored ? (x < 384 ? 0xffff0000 : 0xff0000ff) : 0xffffffff
                guard image[i] == expected else { return XCTFail("Scroll mismatch at \(x), \(row)") }
            }
        }
    }

    @MainActor func testScrollNeighborDirectionAndSeam() async throws {
        let doc = try PDFMetalDocument(data: fixture(content))
        let pageSize = CGSize(width: 768, height: 640)
        let size = CGSize(width: 768, height: 320)
        func page(_ number: Int, _ y: CGFloat) -> ScreenPage {
            let frame = CGRect(origin: CGPoint(x: 0, y: y), size: pageSize)
            return ScreenPage(number: number, box: .mediaBox, rotation: 0, frame: frame,
                              visible: frame.intersection(CGRect(origin: .zero, size: size)).offsetBy(dx: 0, dy: -y))
        }
        XCTAssertEqual(ScreenFrame.neighbor(from: [page(2, -180)], to: [page(2, -190)]), 3)
        XCTAssertEqual(ScreenFrame.neighbor(from: [page(2, -40)], to: [page(2, -25)]), 1)
        XCTAssertNil(ScreenFrame.neighbor(from: [page(2, -40)], to: [page(2, -50)]))
        XCTAssertNil(ScreenFrame.neighbor(from: [page(2, -40)], to: [page(2, -40)]))
        let full = ScreenPage(number: 1, box: .mediaBox, rotation: 0,
                              frame: CGRect(origin: .zero, size: pageSize),
                              visible: CGRect(origin: .zero, size: pageSize))
        let prepared = try await ScreenFrame.render([full], size: pageSize, document: doc, previous: nil)
        let empty = ScreenFrame(size: size, pages: [], windows: [:])
        let entering = page(1, 32)
        XCTAssertNil(empty.addingNeighbor(prepared, for: [page(2, 32)]))
        let rotated = ScreenPage(number: 1, box: .mediaBox, rotation: 180,
                                 frame: entering.frame, visible: entering.visible)
        XCTAssertNil(empty.addingNeighbor(prepared, for: [rotated]))
        let hit = try XCTUnwrap(empty.addingNeighbor(prepared, for: [entering]))
        let image = try await pixels(hit)
        for i in image.indices {
            let x = i % 768, y = i / 768
            let ink = y >= 272 && (64..<704).contains(x)
            let expected: UInt32 = y < 32 ? 0 : ink ? (x < 384 ? 0xffff0000 : 0xff0000ff) : 0xffffffff
            guard image[i] == expected else { return XCTFail("Incorrect neighbor pixel at \(x), \(y)") }
        }
    }

    @MainActor func testFittedRefillInBothDirections() async throws {
        let doc = try PDFMetalDocument(data: fixture(content))
        let size = CGSize(width: 768, height: 160)
        let bounds = CGRect(x: 0, y: 0, width: 768, height: 640)
        func page(_ y: CGFloat) -> ScreenPage {
            ScreenPage(number: 1, box: .mediaBox, rotation: 0, frame: bounds.offsetBy(dx: 0, dy: -y),
                       visible: CGRect(origin: CGPoint(x: 0, y: y), size: size))
        }
        XCTAssertNil(PDFMetalDocument.fittedStrip(bounds.insetBy(dx: 0, dy: 1), in: bounds))
        XCTAssertNil(PDFMetalDocument.fittedStrip(bounds, in: CGRect(x: 0, y: 0, width: 768, height: 3000)))
        let full = ScreenPage(number: 1, box: .mediaBox, rotation: 0, frame: bounds, visible: bounds)
        let reference = try await ScreenFrame.render([full], size: bounds.size, document: doc, previous: nil)
        let expected = try await pixels(reference)
        for start: CGFloat in [0, 480] {
            let step: CGFloat = start == 0 ? 1 : -1
            let initial = try await ScreenFrame.render([page(start)], size: size, document: doc, previous: nil)
            let next = page(start + step * 64)
            XCTAssertNil(initial.refill(from: [page(start)], to: [page(start + step)]))
            XCTAssertNil(initial.refill(from: [next], to: [page(start + step * 60)]))
            let request = try XCTUnwrap(initial.refill(from: [page(start)], to: [next]))
            let old = try XCTUnwrap(initial.windows[1])
            let window = try await doc.screenViewport(page: 1, box: .mediaBox, rotation: 0, pixels: bounds.size,
                visible: request.visible, previous: old, mode: .screen, finishFitted: true)
            XCTAssertEqual(window.tiles.count, 2)
            XCTAssertTrue(window.tiles.first?.texture === old.tiles.first?.texture)
            XCTAssertEqual(window.tiles.last?.region.height, 224)
            XCTAssertTrue(window.tiles.reduce(0) { $0 + $1.texture.allocatedSize } <= ScreenFrame.neighborAllocationLimit)
            let result = ScreenFrame(size: size, pages: [request], windows: [1: window])
            let hit = try XCTUnwrap(initial.addingNeighbor(result, for: [next]))
            XCTAssertNil(hit.refill(from: [next], to: [page(start + step * 80)]))
            let image = try await pixels(hit.preview([full], size: bounds.size))
            XCTAssertEqual(image.count, expected.count)
            for i in image.indices {
                let x = i % 768, y = i / 768
                let ink = (64..<704).contains(x) && (240..<560).contains(y)
                let color: UInt32 = ink ? (x < 384 ? 0xffff0000 : 0xff0000ff) : 0xffffffff
                guard image[i] == color, image[i] == expected[i] else { return XCTFail("Refill pixel at \(x), \(y)") }
            }
        }
    }

    func testOnlyMatchingFinalCanFollowZoomPreview() {
        for finalFirst in [true, false] {
            var queue = ScreenSubmissions()
            let preview = queue.begin(zoomPreview: 7)
            XCTAssertFalse(queue.allows(generation: 8, preview: false))
            XCTAssertFalse(queue.allows(generation: 7, preview: true))
            XCTAssertTrue(queue.allows(generation: 7, preview: false))
            let final = queue.begin(zoomPreview: nil)
            XCTAssertFalse(queue.allows(generation: 7, preview: false))
            XCTAssertEqual(queue.finish(finalFirst ? final : preview), finalFirst)
            XCTAssertTrue(queue.busy)
            XCTAssertFalse(queue.allows(generation: 8, preview: true))
            XCTAssertEqual(queue.finish(finalFirst ? preview : final), !finalFirst)
            XCTAssertFalse(queue.busy)
            let ordinary = queue.begin(zoomPreview: nil)
            XCTAssertFalse(queue.allows(generation: 8, preview: false))
            XCTAssertTrue(queue.finish(ordinary))
            XCTAssertFalse(queue.finish(ordinary))
            XCTAssertFalse(queue.busy)
        }
    }

    @MainActor func testSpreadZoomOutKeepsPanMargin() async throws {
        let doc = try PDFMetalDocument(data: fixture(content, second: "0 1 0 rg 0 0 96 80 re f"))
        let size = CGSize(width: 656, height: 256)
        let large = ScreenPage(number: 1, box: .mediaBox, rotation: 0,
            frame: CGRect(x: -448, y: -400, width: 1536, height: 1280),
            visible: CGRect(x: 448, y: 400, width: 656, height: 256))
        let old = try await ScreenFrame.render([large], size: size, document: doc, previous: nil)
        func pages(_ y: Int) -> [ScreenPage] {
            [ScreenPage(number: 1, box: .mediaBox, rotation: 0,
                        frame: CGRect(x: -448, y: -y, width: 768, height: 640),
                        visible: CGRect(x: 448, y: y, width: 320, height: 256)),
             ScreenPage(number: 2, box: .mediaBox, rotation: 0,
                        frame: CGRect(x: 336, y: -y, width: 768, height: 640),
                        visible: CGRect(x: 0, y: y, width: 320, height: 256))]
        }
        let frame = try await ScreenFrame.render(pages(200), size: size, document: doc, previous: old)
        let normal = try await ScreenFrame.render(pages(200), size: size, document: doc, previous: old,
                                                  trimOverscan: false)
        let window = try XCTUnwrap(frame.windows[1])
        XCTAssertEqual(window.coverage, CGRect(x: 440, y: 192, width: 328, height: 272))
        XCTAssertEqual(frame.windows[2]?.coverage, normal.windows[2]?.coverage)
        let pan = try await ScreenFrame.render(pages(208), size: size, document: doc, previous: frame)
        let outside = try await ScreenFrame.render(pages(209), size: size, document: doc, previous: pan)
        let tile = try XCTUnwrap(window.tiles.first)
        XCTAssertTrue(pan.windows[1]?.tiles.first?.texture === tile.texture)
        XCTAssertTrue(frame.preview(pages(208), size: size).coversSpread(pages(208)))
        XCTAssertFalse(frame.preview(pages(209), size: size).coversSpread(pages(209)))
        XCTAssertTrue(outside.preview(pages(200), size: size).coversSpread(pages(200)))
        let extended = try XCTUnwrap(outside.windows[1])
        XCTAssertEqual(extended.tiles.count, 2)
        XCTAssertTrue(extended.tiles.first?.texture === tile.texture)
        XCTAssertEqual(extended.tiles.last?.region.height, 64)
        let further = try await ScreenFrame.render(pages(272), size: size, document: doc, previous: outside)
        XCTAssertTrue(further.windows[1]?.tiles.last?.texture === extended.tiles.last?.texture)
        let beyond = try await ScreenFrame.render(pages(273), size: size, document: doc, previous: further)
        XCTAssertFalse(beyond.windows[1]?.tiles.first?.texture === tile.texture)
        let up = try await ScreenFrame.render(pages(160), size: size, document: doc, previous: frame)
        XCTAssertTrue(up.windows[1]?.tiles.first?.texture === tile.texture)
        XCTAssertEqual(up.windows[1]?.tiles.count, 2)
        // Moving left exposes one vertical strip. A diagonal miss needs
        // two edges, so it must replace the window without leaving a hole.
        for y in [200, 160] {
            let left = ScreenPage(number: 1, box: .mediaBox, rotation: 0,
                                  frame: CGRect(x: -416, y: -y, width: 768, height: 640),
                                  visible: CGRect(x: 416, y: y, width: 320, height: 256))
            let shifted = try await ScreenFrame.render([left], size: CGSize(width: 320, height: 256),
                                                       document: doc, previous: frame)
            XCTAssertEqual(shifted.windows[1]?.tiles.count, y == 200 ? 2 : 1)
            XCTAssertEqual(shifted.windows[1]?.tiles.first?.texture === tile.texture, y == 200)
            let image = try await pixels(shifted)
            for i in image.indices {
                let blue = i % 320 < 288 && i / 320 + y >= 240
                guard image[i] == (blue ? 0xff0000ff : 0xffffffff) else { return XCTFail("Pan mismatch at pixel \(i)") }
            }
        }
        for (candidate, offset) in [(frame, 200), (normal, 200), (pan, 208), (outside, 209),
                                    (further, 272), (beyond, 273), (up, 160)] {
            let result = try await pixels(candidate)
            for i in result.indices {
                let x = i % 656, y = i / 656 + offset
                var expected: UInt32 = 0
                if x < 320 { expected = x < 256 && y >= 240 ? 0xff0000ff : 0xffffffff }
                if x >= 336 { expected = 0xff00ff00 }
                guard result[i] == expected else { return XCTFail("Zoom-out mismatch at \(x), \(y)") }
            }
        }
    }

    @MainActor func testCompactSpreadFromSinglePage() async throws {
        let document = try PDFMetalDocument(data: fixture(content, second: "0 1 0 rg 0 0 96 80 re f"))
        let size = CGSize(width: 104, height: 48)
        func page(_ number: Int, x: Int, scale: Int) -> ScreenPage {
            let frame = CGRect(x: x, y: 4, width: 48 * scale, height: 40 * scale)
            return ScreenPage(number: number, box: .mediaBox, rotation: 0, frame: frame,
                              visible: CGRect(origin: .zero, size: frame.size))
        }
        let single = try await ScreenFrame.render([page(1, x: 4, scale: 2)], size: size,
                                                   document: document, previous: nil)
        let pages = [page(1, x: 0, scale: 1), page(2, x: 56, scale: 1)]
        func eligible(_ items: [ScreenPage], _ previous: ScreenFrame?) -> Bool {
            ScreenFrame.canOverlap(items, previous: previous, limit: 96 << 20, compact: true)
        }
        XCTAssertTrue(eligible(pages, single))
        // Six 1024 pt pages at 0.24 zoom on a 2x display.
        let spread = (1...6).map { n in
            let frame = CGRect(x: 0, y: 0, width: 492, height: 492)
            return ScreenPage(number: n, box: .mediaBox, rotation: 0, frame: frame, visible: frame)
        }
        XCTAssertTrue(eligible(spread, single))
        XCTAssertFalse(eligible(spread + spread, single))
        XCTAssertFalse(eligible(pages, nil))
        XCTAssertFalse(eligible([pages[0], page(2, x: 56, scale: 24)], single))
        XCTAssertFalse(eligible([page(1, x: 4, scale: 2), pages[1]], single))
        var hidden = pages
        hidden[1].mode = .omitted
        XCTAssertFalse(eligible(hidden, single))
        for serial in [false, true] {
            let frame = try await ScreenFrame.render(pages, size: size, document: document,
                                                     previous: single, serial: serial)
            XCTAssertFalse(eligible(pages, frame))
            let actual = try await pixels(frame)
            for i in actual.indices {
                let x = i % 104, y = i / 104
                var expected: UInt32 = 0
                if (4..<44).contains(y) {
                    if x < 48 { expected = 0xffffffff }
                    if x >= 56 { expected = 0xff00ff00 }
                    if (4..<44).contains(x), (19..<39).contains(y) {
                        expected = x < 24 ? 0xffff0000 : 0xff0000ff
                    }
                }
                guard actual[i] == expected else { return XCTFail("Spread mismatch at \(x), \(y)") }
            }
        }
    }

    @MainActor func testBudgetTilesAndReducedResolution() async throws {
        let document = try PDFMetalDocument(data: fixture(content))
        let page = ScreenPage(number: 1, box: .mediaBox, rotation: 0,
            frame: CGRect(x: -256, y: -128, width: 1536, height: 1280),
            visible: CGRect(x: 256, y: 128, width: 1024, height: 768))
        let size = page.visible.size
        let tiled = try await ScreenFrame.render([page], size: size, document: document,
                                                previous: nil, limit: 3584 << 10)
        XCTAssertEqual(tiled.windows[1]?.tiles.count, 4)
        let actual = try await pixels(tiled)
        for i in actual.indices {
            let expected: UInt32 = i / 1024 < 352 ? 0xffffffff : (i % 1024 < 512 ? 0xffff0000 : 0xff0000ff)
            guard actual[i] == expected else { return XCTFail("Tiled pixel mismatch at \(i)") }
        }
        let solid = try PDFMetalDocument(data: fixture("0 1 0 rg 0 0 96 80 re f"))
        for (budget, width) in [(1024, 768), (320, 384)] {
            let reduced = try await ScreenFrame.render([page], size: size, document: solid,
                                                       previous: nil, limit: budget << 10)
            XCTAssertEqual(reduced.windows[1]?.pageSize.width, CGFloat(width))
            let green = try await pixels(reduced)
            XCTAssertTrue(green.allSatisfy { $0 == 0xff00ff00 })
        }
        let rejected = try await ScreenFrame.render([page], size: size, document: document,
                                                    previous: tiled, limit: 1)
        XCTAssertTrue(rejected.windows.isEmpty)
    }

    @MainActor func testWindowSeparatesDocumentsAndCancelsPrefetch() async throws {
        let red = try XCTUnwrap(PDFDocument(data: fixture("1 0 0 rg 0 0 96 80 re f", second: content)))
        let blue = try XCTUnwrap(PDFDocument(data: fixture("0 0 1 rg 0 0 96 80 re f")))
        let first = try XCTUnwrap(red.page(at: 0)?.screenBase)
        let second = try XCTUnwrap(blue.page(at: 0)?.screenBase)
        let rect = CGRect(x: 0, y: 0, width: 96, height: 80)
        let page = ScreenPage(number: 1, box: .mediaBox, rotation: 0, frame: rect, visible: rect)
        let window = PDFMetalWindow()
        window.reset(for: first.document)
        let setup = window.renderer(for: first, reusing: nil)
        let (renderer, pipeline) = try await setup.value
        let (same, _) = try await window.renderer(for: first, reusing: nil).value
        XCTAssertTrue(same === renderer)
        window.cached = try await ScreenFrame.render([page], size: rect.size, document: renderer, previous: nil)
        let oldPixels = try await pixels(XCTUnwrap(window.cached))
        XCTAssertTrue(oldPixels.allSatisfy { $0 == 0xffff0000 })
        window.prepareNeighbor(2, size: rect.size, probe: nil) { number in
            ScreenPage(number: number, box: .mediaBox, rotation: 0, frame: rect, visible: rect)
        }
        XCTAssertEqual(window.neighborNumber, 2)

        // Same page number and geometry in a different document.
        window.reset(for: second.document)
        XCTAssertTrue(setup.isCancelled)
        XCTAssertNil(window.cached)
        XCTAssertNil(window.neighborNumber)
        let (next, _) = try await window.renderer(for: second, reusing: pipeline).value
        XCTAssertFalse(next === renderer)
        let frame = try await ScreenFrame.render([page], size: rect.size, document: next, previous: window.cached)
        let newPixels = try await pixels(frame)
        XCTAssertTrue(newPixels.allSatisfy { $0 == 0xff0000ff })
        XCTAssertNil(window.neighborNumber)

        window.cached = frame
        window.trimCache()
        XCTAssertNil(window.cached)
        let (retained, _) = try await window.renderer(for: second, reusing: pipeline).value
        XCTAssertTrue(retained === next)
        window.invalidateRenderer()
        XCTAssertTrue(window.document === second.document)
        XCTAssertNil(window.cached)
        let (retry, _) = try await window.renderer(for: second, reusing: pipeline).value
        XCTAssertFalse(retry === next)
        window.reset()
        XCTAssertNil(window.document)
    }

    @MainActor func testScreenRevisionWithLiveAnnotation() async throws {
        let document = try XCTUnwrap(PDFDocument(data: fixture("1 0 0 rg 0 0 96 80 re f")))
        let page = try XCTUnwrap(document.page(at: 0))
        let renderer = PDFMetalDocument(screen: try XCTUnwrap(page.screenBase))
        let rect = CGRect(x: 0, y: 0, width: 96, height: 80)
        let mark = PDFAnnotation(bounds: CGRect(x: 16, y: 16, width: 40, height: 40), forType: .square)
        mark.interiorColor = .blue
        page.addAnnotation(mark)
        var previous: ScreenFrame?
        for show in [true, false, true] {
            page.displaysAnnotations = show
            let item = try XCTUnwrap(ScreenPage(page: page, number: 1, box: .mediaBox, frame: rect,
                                                viewport: rect, density: 1))
            let frame = try await ScreenFrame.render([item], size: rect.size, document: renderer, previous: previous)
            let result = try await pixels(frame)
            XCTAssertEqual(result[44 * 96 + 36], show ? 0xff0000ff : 0xffff0000)
            XCTAssertEqual(result[4 * 96 + 4], 0xffff0000)
            previous = frame
        }
    }

    @MainActor func testLiveEditsExcludeOnlyEditedPage() throws {
        let document = try XCTUnwrap(PDFDocument(data: fixture(content, second: content)))
        let page = try XCTUnwrap(document.page(at: 0))
        XCTAssertNotNil(page.screenSource(for: .mediaBox))
        page.addAnnotation(PDFAnnotation(bounds: CGRect(x: 8, y: 8, width: 12, height: 16), forType: .square))
        XCTAssertNil(page.screenSource(for: .mediaBox))
        XCTAssertNotNil(document.page(at: 1)?.screenSource(for: .mediaBox))
    }
}
