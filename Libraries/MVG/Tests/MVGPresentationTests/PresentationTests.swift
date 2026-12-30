import XCTest
import MVG
@_spi(Reader) import MVGPresentation

final class PresentationTests: XCTestCase {
    func testRevisionAndLayoutAreIndependent() {
        let book = UUID()
        func page(_ layout: UInt64, _ revision: UInt64) -> MVGPageID {
            .init(document: book, layout: layout, leaf: 7, revision: revision)
        }
        XCTAssertEqual(Set([page(1, 0), page(1, 1), page(2, 0)]).count, 3)
    }

    func testPlacementOrderAndClipping() throws {
        let page = MVGPageID(document: UUID(), layout: 1, leaf: 7, revision: 0)
        let source = try PixelRegion(x: 10, y: 20, width: 100, height: 100)
        func placement(_ x: Int) throws -> MVGPlacement {
            try .init(page: page, raster: source, source: source,
                      destination: .init(x: x, y: 0, width: 50, height: 50), operation: .replace)
        }
        let surface = UUID()
        func viewport(_ x: Int) throws -> MVGViewport {
            try .init(surface: surface, generation: 1, width: 100, height: 50,
                      placements: [placement(0), placement(x)])
        }
        let pair = try viewport(50)
        XCTAssertEqual(pair.placements.map(\.destination.x), [0, 50])
        XCTAssertThrowsError(try MVGPlacement(page: page, raster: source,
                                              source: .init(x: 11, y: 20, width: 100, height: 100),
                                              destination: source, operation: .sourceOver))
        XCTAssertThrowsError(try viewport(-1))
        XCTAssertThrowsError(try viewport(51))
        XCTAssertThrowsError(try MVGPresentationFrame(viewport: pair, quality: .final, content: []))
    }

    func testViewportRejectsLatePreviewsAndDetachedFrames() throws {
        var state = MVGViewportState()
        let size = CGSize(width: 4, height: 4)
        let first = try state.request(size: size, placements: [])
        let preview = try MVGPresentationFrame(viewport: first, quality: .preview, content: [])
        let final = try MVGPresentationFrame(viewport: first, quality: .final, content: [])
        XCTAssertTrue(state.accepts(preview))
        state.submitted(final)
        XCTAssertFalse(state.accepts(preview))
        XCTAssertTrue(state.accepts(final))
        state.detach()
        XCTAssertFalse(state.accepts(final))
        let new = try state.request(size: size, placements: [])
        XCTAssertNotEqual(first.surface, new.surface)
        XCTAssertFalse(state.accepts(final))
    }

    func testDamageInvalidatesOnlyOverlappingPageRevision() throws {
        let document = UUID()
        let page = MVGPageID(document: document, layout: 2, leaf: 7, revision: 4)
        let other = MVGPageID(document: document, layout: 2, leaf: 7, revision: 5)
        let pixels = try PixelRegion(x: 0, y: 0, width: 4, height: 4)
        let placement = try MVGPlacement(page: page, raster: pixels, source: pixels,
                                         destination: pixels, operation: .replace)
        let outside = try PixelRegion(x: 4, y: 0, width: 1, height: 4)
        var state = MVGViewportState()
        _ = try state.request(size: pixels.rect.size, placements: [placement])
        XCTAssertFalse(state.invalidate(page: other, region: pixels))
        XCTAssertFalse(state.invalidate(page: page, region: outside))
        XCTAssertTrue(state.invalidate(page: page, region: pixels))
        XCTAssertFalse(state.invalidate(page: page, region: pixels))
    }

}

extension PresentationTests {
    @MainActor func testTextureCacheAdmissionAndReversal() {
        let cache = MVGTextureCache<Int, Int>(limit: 40, capacity: 3) { $1.include(bytes: $0) }
        XCTAssertTrue(cache.store(10, for: 1))
        XCTAssertTrue(cache.store(10, for: 0, prefetch: true))
        XCTAssertFalse(cache.canPrefetch(0, pending: nil))
        XCTAssertFalse(cache.canPrefetch(2, pending: 2))
        XCTAssertTrue(cache.store(10, for: 2))
        XCTAssertTrue(cache.store(10, for: 3, prefetch: true))
        XCTAssertEqual(cache.bytes, 40)
        XCTAssertEqual(cache.promote(0), 10)
        XCTAssertFalse(cache.store(31, for: 4, prefetch: true))
        XCTAssertEqual(cache.bytes, 40)
        XCTAssertTrue(cache.store(30, for: 4, prefetch: true))
        XCTAssertEqual(cache.peek(0), 10)
        XCTAssertNil(cache.peek(3))
        cache.remove(4)
        XCTAssertEqual(cache.bytes, 10)
        cache.removeAll()
        XCTAssertTrue(cache.isEmpty)
        XCTAssertEqual(cache.bytes, 0)
    }

    @MainActor func testCacheReplacementAndIsolation() {
        func make() -> MVGTextureCache<Int, Int> {
            MVGTextureCache(limit: 12, capacity: 2) { $1.include(bytes: $0) }
        }
        let first = make(), second = make()
        let warm = MVGTextureCache<Int, Int>(limit: 0, capacity: 2) { $1.include(bytes: $0) }
        XCTAssertTrue(warm.canPrefetch(1, pending: nil))
        XCTAssertFalse(warm.store(1, for: 1, prefetch: true))
        XCTAssertTrue(warm.isEmpty)
        first.store(7, for: 0)
        first.store(5, for: 1, prefetch: true)
        XCTAssertFalse(first.store(13, for: 0))
        XCTAssertEqual(first.peek(0), 7)
        XCTAssertTrue(first.store(8, for: 0))
        XCTAssertNil(first.peek(1))
        XCTAssertEqual(first.bytes, 8)
        XCTAssertNil(second.peek(0))
    }
}
