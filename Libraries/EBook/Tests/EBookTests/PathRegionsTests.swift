import XCTest
import GraphicsCore
@testable import EBookLayout

final class PathRegionsTests: XCTestCase {
    func testCrossingsAndHoleWinding() {
        let bow = BookPath()
        bow.addLines(between: [.init(x: 0, y: 0), .init(x: 10, y: 10), .init(x: 0, y: 10), .init(x: 10, y: 0)])
        let lobes = bow.normalized(using: .evenOdd)
        XCTAssertTrue(lobes.contains(.init(x: 5, y: 1)))
        XCTAssertTrue(lobes.contains(.init(x: 5, y: 9)))
        XCTAssertFalse(lobes.contains(.init(x: 2, y: 5)))
        let outside = BookPath(rect: .init(x: 0, y: 0, width: 10, height: 10), transform: nil)
        let hole = BookPath(ellipseIn: .init(x: 2, y: 2, width: 6, height: 6), transform: nil)
        let ring = outside.subtracting(hole)
        let center = Point2D(x: 5, y: 5)
        XCTAssertFalse(ring.contains(center))
        XCTAssertTrue(ring.union(hole).contains(center))
        XCTAssertTrue(ring.intersection(lobes).contains(.init(x: 5, y: 1)))
        outside.addPath(hole)
        XCTAssertFalse(outside.normalized(using: .evenOdd).contains(center))
        XCTAssertTrue(outside.normalized(using: .nonZero).contains(center))
    }
}
