import XCTest
@_spi(Rendering) import GraphicsCore

private func p(_ x: Double, _ y: Double) -> Point2D { Point2D(x: x, y: y) }
private func size(_ x: Double, _ y: Double) -> Size2D { Size2D(width: x, height: y) }

final class GeometryTests: XCTestCase {
    func testAffinePathMapsAllControlPointsAndChecksOverflow() throws {
        let t = Affine2D(a: 0, b: 2, c: -1, d: 0, tx: 9, ty: -4)
        let path: [PathElement2D] = [.move(p(1, 2)), .quad(p(2, 3), p(3, 4)),
                                     .cubic(p(4, 5), p(5, 6), p(6, 7)), .close]
        XCTAssertEqual(try Geometry64.apply(t, to: path), [
            .move(p(7, -2)), .quad(p(6, 0), p(5, 2)), .cubic(p(4, 4), p(3, 6), p(2, 8)), .close
        ])
        XCTAssertThrowsError(try Geometry64.apply(t, to: p(.greatestFiniteMagnitude, 1)))
    }

    func testClosingEdgeBelowCumulativePrecision() throws {
        let path: [PathElement2D] = [.move(p(1, 0)), .line(p(100, 0)), .line(p(1, 100)),
                                     .line(p(1.nextUp, 0)), .close]
        let measure = try PathMeasure(path, tolerance: 0.1)
        XCTAssertTrue(measure.contains(p(5, 5), rule: .nonZero))
        XCTAssertEqual(try measure.sample(distance: measure.length).point.x, 1, accuracy: 1e-12)
    }

    func testCompositionAndInverse() throws {
        let scale = Affine2D(a: 2, b: 0, c: 0, d: 4, tx: 0, ty: 0)
        let rotation = Affine2D(a: 0, b: 1, c: -1, d: 0, tx: 3, ty: 5)
        let combined = try Geometry64.compose(scale, rotation)
        XCTAssertEqual(combined, Affine2D(a: 0, b: 4, c: -2, d: 0, tx: 6, ty: 20))
        XCTAssertEqual(try Geometry64.inverse(combined), Affine2D(a: 0, b: -0.5, c: 0.25, d: 0, tx: -5, ty: 3))
        let large = Affine2D(a: 1e200, b: 0, c: 0, d: 1e200, tx: 0, ty: 0)
        XCTAssertEqual(try Geometry64.inverse(large).a, 1e-200)
        XCTAssertThrowsError(try Geometry64.compose(large, large))
        XCTAssertThrowsError(try Geometry64.inverse(.init(a: 2, b: 4, c: 3, d: 6, tx: 1, ty: 2))) {
            XCTAssertEqual($0 as? GraphicsValueError, .singular)
        }
        XCTAssertThrowsError(try Geometry64.inverse(.init(a: .nan, b: 0, c: 1, d: 2, tx: 0, ty: 0)))
    }

    func testRadii() throws {
        let r = size(80, 20)
        let fit = try Geometry64.fittedRadii(in: size(100, 60), topLeft: r, topRight: r,
                                             bottomRight: r, bottomLeft: r)
        XCTAssertEqual(fit.topLeft, size(50, 12.5))
        XCTAssertEqual(fit.bottomRight, fit.topLeft)
        let asymmetric = try Geometry64.fittedRadii(in: size(300, 20), topLeft: size(10, 30),
            topRight: size(40, 0), bottomRight: size(20, 0), bottomLeft: size(20, 10))
        XCTAssertEqual(asymmetric.topRight, size(20, 0))
        XCTAssertEqual(try Geometry64.fittedRadii(in: size(0, 0), topLeft: r, topRight: r,
                                                bottomRight: r, bottomLeft: r).bottomLeft, size(0, 0))
        XCTAssertThrowsError(try Geometry64.fittedRadii(in: r, topLeft: size(-1, 0), topRight: r,
                                                      bottomRight: r, bottomLeft: r))
    }

    func testOpenAndClosedSubpaths() throws {
        let triangle: [PathElement2D] = [.move(p(0, 0)), .line(p(3, 0)), .line(p(3, 4))]
        let open = try PathMeasure(triangle, tolerance: 0.01)
        XCTAssertEqual(open.length, 7)
        XCTAssertTrue(open.contains(p(1.5, 2), rule: .evenOdd))
        XCTAssertTrue(open.contains(p(2, 1), rule: .nonZero))
        XCTAssertFalse(open.contains(p(1, 3), rule: .nonZero))
        XCTAssertEqual(try open.sample(distance: 3).tangent, p(0, 1))
        XCTAssertEqual(try open.sample(distance: 7).point, p(3, 4))
        let twice = try PathMeasure(triangle + [.close] + triangle, tolerance: 0.01)
        XCTAssertEqual(twice.length, 19)
        XCTAssertTrue(twice.contains(p(2, 1), rule: .nonZero))
        XCTAssertFalse(twice.contains(p(2, 1), rule: .evenOdd))
        let jump = try PathMeasure(triangle + [.move(p(20, 30)), .line(p(20, 25))], tolerance: 1)
        XCTAssertEqual(try jump.sample(distance: 7).point, p(20, 30))
        XCTAssertEqual(try jump.sample(distance: 12).tangent, p(0, -1))
        XCTAssertThrowsError(try jump.sample(distance: 13))
    }

    func testCurveExtremaAndLength() throws {
        let path: [PathElement2D] = [.move(p(0, 0)), .cubic(p(0, 4), p(4, 4), p(4, 0))]
        let curve = try PathMeasure(path, tolerance: 0.0001)
        XCTAssertEqual(curve.length, 8, accuracy: 0.0001)
        XCTAssertEqual(curve.bounds.size, size(4, 3))
        let mid = try curve.sample(distance: curve.length / 2)
        XCTAssertEqual(mid.point.x, 2, accuracy: 1e-10)
        XCTAssertEqual(mid.point.y, 3, accuracy: 1e-10)
        let quad = try PathMeasure([.move(p(0, 0)), .quad(p(2, -6), p(4, -3))], tolerance: 10)
        XCTAssertEqual(quad.bounds.origin.y, -4, accuracy: 1e-12)
        XCTAssertThrowsError(try PathMeasure(path, tolerance: 1e-40))
        let stroke = try curve.strokeBounds(StrokeStyle(width: 2, join: .round))
        XCTAssertEqual(stroke, Rect2D(origin: p(-1, -1), size: size(6, 5)))
    }

    func testTransformedCurveBounds() throws {
        let path: [PathElement2D] = [.move(p(0, 0)), .quad(p(4, 6), p(8, 0))]
        let transform = Affine2D(a: 1, b: 0.5, c: 1, d: 1, tx: 10, ty: -3)
        let bounds = try PathMeasure.bounds(of: path, transformedBy: transform)
        // The transformed axes peak at t=5/6 and t=2/3 respectively.
        XCTAssertEqual(bounds.origin, p(10, -3))
        XCTAssertEqual(bounds.size.width, 25.0 / 3, accuracy: 1e-12)
        XCTAssertEqual(bounds.size.height, 16.0 / 3, accuracy: 1e-12)
    }

    func testClosedCurveAndStrokeExtent() throws {
        let loop = try PathMeasure([.move(p(1, 1)), .quad(p(3, 1), p(1, 1))], tolerance: 100)
        XCTAssertEqual(loop.length, 2)
        XCTAssertEqual(try loop.sample(distance: 1).tangent, p(-1, 0))
        let box = try loop.strokeBounds(StrokeStyle(width: 2, miterLimit: 5))
        XCTAssertEqual(box.origin, p(-4, -4))
        XCTAssertEqual(box.size, size(11, 10))
    }

    func testInvalidPaths() throws {
        XCTAssertThrowsError(try PathMeasure([], tolerance: 0))
        XCTAssertThrowsError(try PathMeasure([.line(p(0, 0))], tolerance: 1))
        XCTAssertThrowsError(try PathMeasure([.move(p(0, 0)), .line(p(.infinity, 0))], tolerance: 1))
        let empty = try PathMeasure([.move(p(1, 1)), .close], tolerance: 1)
        XCTAssertThrowsError(try empty.sample(distance: 0))
        XCTAssertFalse(empty.contains(p(1, 1), rule: .nonZero))
    }
}
