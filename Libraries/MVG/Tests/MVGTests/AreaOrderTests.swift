import enum GraphicsCore.FillRule
@testable import MVG
import XCTest

extension RenderingTests {
    func testAnalyticCoverageIsIndependentOfContourOrder() throws {
        let renderer = try VectorRenderer()
        // Reorder the same cancelling contours around a half-covered edge.
        // This exercises different summation orders without relying on GPU timing.
        func triangle(_ b: Point, _ c: Point) -> VectorPath {
            var path = VectorPath()
            path.move(to: Point(2.13, 1.11))
            path.line(to: b)
            path.line(to: c)
            path.close()
            return path
        }
        let b = Point(12.31, 2.07), c = Point(8.97, 14.89)
        let forward = triangle(b, c), reverse = triangle(c, b)
        for rule in [FillRule.nonZero, .evenOdd] {
            func draw(grouped: Bool) throws -> [UInt32] {
                var path = VectorPath.rect(5.5, 1, 5, 14)
                for _ in 0..<129 {
                    path.append(forward)
                    path.append(grouped ? forward : reverse)
                }
                for _ in 0..<129 {
                    path.append(reverse)
                    path.append(grouped ? reverse : forward)
                }
                var scene = Scene()
                scene.fill(path, with: .solid(.white), rule: rule)
                let image = try renderer.render(scene, width: 16, height: 16)
                return (0..<256).map { pixel(image, $0 % 16, $0 / 16) }
            }
            let expected = try draw(grouped: false)
            XCTAssertEqual(expected[8 * 16 + 7], 0xffff_ffff)
            XCTAssertEqual(expected[8 * 16 + 14], 0)
            let actual = try draw(grouped: true)
            XCTAssertEqual(zip(expected, actual).filter { $0 != $1 }.count, 0, "\(rule)")
        }
    }
}
