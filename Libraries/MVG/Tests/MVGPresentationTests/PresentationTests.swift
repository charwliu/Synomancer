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
}
