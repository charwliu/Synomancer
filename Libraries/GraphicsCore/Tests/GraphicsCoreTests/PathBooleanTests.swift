@_spi(Rendering) import GraphicsCore
import XCTest

final class PathBooleanTests: XCTestCase {
    private func rect(_ x: Double, _ y: Double, _ w: Double, _ h: Double) -> [PathElement2D] {
        let path = PathBuffer2D()
        path.rectangle(.init(origin: .init(x: x, y: y), size: .init(width: w, height: h)))
        return path.elements
    }

    func testNestedAndTouchingSubpaths() throws {
        let a = rect(0, 0, 10, 10), b = rect(2, 2, 5, 5)
        let empty = try PathBoolean.combine(a, a, operation: .difference)
        XCTAssertTrue(empty.isEmpty)
        let hole = try PathBoolean.combine(a, b, operation: .difference)
        let center = Point2D(x: 4, y: 4)
        XCTAssertFalse(try PathMeasure(hole, tolerance: 0.01).contains(center, rule: .nonZero))
        XCTAssertTrue(try PathMeasure(PathBoolean.combine(a + b), tolerance: 0.01).contains(center, rule: .nonZero))
        XCTAssertEqual(try PathBoolean.combine(a + b, rule: .evenOdd), hole)
        let joined = try PathBoolean.combine(a, rect(10, 0, 5, 10))
        XCTAssertEqual(try PathMeasure(joined, tolerance: 0.01).length, 50, accuracy: 1e-8)
    }

    func testSelfIntersectionAndClipping() throws {
        let a: [PathElement2D] = [.move(.init(x: 0, y: 0)), .line(.init(x: 10, y: 10)),
                                  .line(.init(x: 0, y: 10)), .line(.init(x: 10, y: 0))]
        let b = rect(3, 2, 8, 6)
        let first = try PathMeasure(a, tolerance: 0.001)
        let second = try PathMeasure(b, tolerance: 0.001)
        for op in [PathBoolean.Operation.intersection, .difference, .union] {
            let path = try PathBoolean.combine(a, b, operation: op)
            let polygon = try PathMeasure(path, tolerance: 0.001)
            for x in 0...11 {
                for y in 0...10 {
                    let p = Point2D(x: Double(x) + 0.2, y: Double(y) + 0.4)
                    let l = first.contains(p, rule: .nonZero), r = second.contains(p, rule: .nonZero)
                    let expected = op == .intersection ? l && r : op == .difference ? l && !r : l || r
                    XCTAssertEqual(polygon.contains(p, rule: .nonZero), expected, "\\(op) \\(p)")
                }
            }
        }
    }
}
