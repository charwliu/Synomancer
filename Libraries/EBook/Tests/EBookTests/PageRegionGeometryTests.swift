import XCTest
import EBookLayout
import GraphicsCore

final class PageRegionGeometryTests: XCTestCase {
    func testClippedAndDegeneratePolygons() throws {
        let size = Size2D(width: 1000, height: 800)
        let clipped = try XCTUnwrap(EBookPageRegion("xyn=900,400,1100,400,900,600")?.normalized(in: size))
        XCTAssertEqual(clipped, Rect2D(origin: .init(x: 0.9, y: 0.5), size: .init(width: 0.1, height: 0.25)))
        XCTAssertNil(EBookPageRegion("xyn=900,950,1100,1100,1150,650")?.normalized(in: size))
        XCTAssertNil(EBookPageRegion("xyn=0,0,10,20,20,40")?.normalized(in: size))
        XCTAssertEqual(EBookPageRegion("xyr=percent:50,50,20")?.normalized(in: size),
                       Rect2D(origin: .init(x: 0.3, y: 0.25), size: .init(width: 0.4, height: 0.5)))
    }
}
