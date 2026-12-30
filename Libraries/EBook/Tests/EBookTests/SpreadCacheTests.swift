import XCTest
@_spi(Reader) import EBook
@testable import EBookLayout
@testable @_spi(Reader) import EBookRenderer

final class SpreadCacheTests: XCTestCase {
    @MainActor
    func testStaticPairReuseAndMarkupIsolation() async throws {
        let url = try XCTUnwrap(Bundle.module.url(forResource: "cross-chapter-spread", withExtension: "epub",
                                                  subdirectory: "Fixtures"))
        let book = try FileLayoutBook(source: .archive(Archive(file: url)), paths: ["dusk.xhtml", "dawn.xhtml"])
        let settings = EBookLayout.Configuration(viewport: .init(width: 840, height: 330),
                                                  appearance: .init(columns: .double))
        let layout = try EBookLayout.paginatedSection(package: book, chapter: book.chapter(at: 0),
                                                      configuration: settings, imageDimensions: [:])
        let last = try XCTUnwrap(layout.pages.indices.last)
        let second = try XCTUnwrap(layout.pages[last].continuation?.layout)
        func spread(selection: Range<Int>? = nil, scale: Double = 1) throws -> EBookMetalSurface.Frame {
            let left = EBookNativePage(layout: layout, index: last)
            let right = EBookNativePage(layout: second, index: 0, selection: selection)
            return .spread(try XCTUnwrap(EBookTextSpreadSnapshot(leading: left, following: right, pixelsPerPoint: scale)))
        }

        let window = EBookMetalSurface()
        let prepared = try await Task.detached { try EBookMetalPageRenderer.preparedForOpening() }.value
        window.adoptIfIdle(prepared)
        window.prefetch(try spread())
        let deadline = ContinuousClock.now + .seconds(5)
        while window.prefetches == 0 && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertEqual(window.prefetches, 1)
        let prefetched = try await window.displayFrame(spread())
        XCTAssertEqual(window.pageHits, 1)
        XCTAssertGreaterThan(window.cachedBytes, 0)
        _ = try await window.displayFrame(spread(selection: 0..<3))
        _ = try await window.displayFrame(spread(scale: 2))
        XCTAssertEqual(window.pageHits, 1)
        let restored = try await window.displayFrame(spread())
        XCTAssertTrue(restored === prefetched)
        let cold = try await EBookMetalSurface().displayFrame(spread())
        XCTAssertEqual(try restored.bgraBytes(), try cold.bgraBytes())
        window.trimCache()
        XCTAssertEqual(window.cachedBytes, 0)
        let redrawn = try await window.displayFrame(spread())
        XCTAssertFalse(redrawn === restored)
        XCTAssertEqual(try redrawn.bgraBytes(), try restored.bgraBytes())
    }
}
