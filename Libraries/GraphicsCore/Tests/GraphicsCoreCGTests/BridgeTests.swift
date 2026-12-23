import CoreGraphics
import GraphicsCore
import GraphicsCoreCG
import XCTest

final class BridgeTests: XCTestCase {
    func testGeometry() throws {
        let rect = CGRect(x: -8.25, y: 1, width: 0, height: 2.5)
        XCTAssertEqual(try GraphicsCG.rect(GraphicsCG.rect(rect)), rect)
        let t = CGAffineTransform(a: -1, b: 2, c: -3, d: 4, tx: 1e12, ty: 0.125)
        XCTAssertEqual(try GraphicsCG.transform(GraphicsCG.transform(t)), t)
        for bad in [CGRect.null, .infinite, CGRect(x: 1, y: 2, width: -1, height: 2)] {
            XCTAssertThrowsError(try GraphicsCG.rect(bad))
        }
        XCTAssertThrowsError(try GraphicsCG.size(Size2D(width: -1, height: 3)))
        XCTAssertThrowsError(try GraphicsCG.point(Point2D(x: .nan, y: 0)))
        XCTAssertThrowsError(try GraphicsCG.transform(CGAffineTransform(scaleX: .infinity, y: 1)))
    }

    func testSubpaths() throws {
        let p = Point2D(x: 1, y: 2), q = Point2D(x: 5, y: -3), r = Point2D(x: 2, y: 7)
        let path: [PathElement2D] = [.move(p), .line(q), .quad(p, r), .close, .move(q), .cubic(r, q, p)]
        XCTAssertEqual(try GraphicsCG.path(GraphicsCG.path(path)), path)
        XCTAssertEqual(try GraphicsCG.path(GraphicsCG.path([])), [])
        let continued: [PathElement2D] = [.move(p), .line(q), .close, .line(r)]
        XCTAssertEqual(try GraphicsCG.path(GraphicsCG.path(continued)), continued)
        XCTAssertThrowsError(try GraphicsCG.path([.move(p), .move(q)]))
        XCTAssertThrowsError(try GraphicsCG.path([.line(p)]))
        XCTAssertThrowsError(try GraphicsCG.path([.move(p), .line(Point2D(x: .infinity, y: 1))]))
    }

    func testColors() throws {
        for alpha in [0.0, 0.5, 1.0] {
            let color = try SRGBA(0.25, 0.5, 1, alpha)
            XCTAssertEqual(try GraphicsCG.color(GraphicsCG.color(color)), color)
        }
        let gray = try GraphicsCG.color(CGColor(gray: 0.5, alpha: 0.25)).components
        XCTAssertEqual(gray.x, gray.y, accuracy: 0.001)
        XCTAssertEqual(gray.y, gray.z, accuracy: 0.001)
        XCTAssertEqual(gray.w, 0.25)
        for name in [CGColorSpace.extendedSRGB, CGColorSpace.displayP3] {
            let space = try XCTUnwrap(CGColorSpace(name: name))
            let red = try XCTUnwrap(CGColor(colorSpace: space, components: [name == CGColorSpace.displayP3 ? 1 : 1.2, 0, 0, 1]))
            XCTAssertThrowsError(try GraphicsCG.color(red))
        }
    }
}
