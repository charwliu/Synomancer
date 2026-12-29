import MVGCG
import enum GraphicsCore.FillRule
import Metal
import XCTest

@testable import MVG

extension RenderingTests {
    func testMultisampleCoverage() throws {
        let renderer = try VectorRenderer()
        var scene = Scene()
        var triangle = VectorPath()
        triangle.move(to: Point(2.2, 3.2))
        triangle.line(to: Point(61.2, 3.2))
        triangle.line(to: Point(2.2, 42.2))
        triangle.close()
        scene.fill(triangle, with: .solid(.white))
        let original = try renderer.render(scene, width: 65, height: 45)
        let reference = try XCTUnwrap(VectorRenderer.snapshot(original).dataProvider?.data) as Data
        let bytes = renderer.scratchBytes
        let patterns: [(Antialiasing, [Int])] = [
            (.singleSample, [0]),
            (.msaa8, [0, 5, 3, 7, 1, 4, 6, 2]),
            (.msaa16, [1, 8, 4, 11, 15, 7, 3, 12, 0, 9, 5, 13, 2, 10, 6, 14]),
        ]
        for (mode, pattern) in patterns {
            let image = try renderer.render(scene, width: 65, height: 45, antialiasing: mode)
            let n = Double(pattern.count)
            for y in 0..<45 {
                for x in 0..<65 {
                    var hits = 0
                    for (i, column) in pattern.enumerated() {
                        let dx = Double(x) + (Double(column) + 0.5) / n - 2.2
                        let dy = Double(y) + (Double(i) + 0.5) / n - 3.2
                        if dx >= 0 && dy >= 0 && dx * 39 + dy * 59 < 59 * 39 { hits += 1 }
                    }
                    let channel = UInt32((255 * Double(hits) / n).rounded())
                    let actual = pixel(image, x, y)
                    guard actual == channel * 0x0101_0101 else {
                        return XCTFail("\(mode) at (\(x),\(y)) expected \(channel), got \(actual >> 24)")
                    }
                }
            }
        }
        let area = try renderer.render(scene, width: 65, height: 45, antialiasing: .area)
        XCTAssertEqual(renderer.scratchBytes, bytes)
        let replay = try XCTUnwrap(VectorRenderer.snapshot(area).dataProvider?.data) as Data
        XCTAssertEqual(replay, reference)
        let retained = try XCTUnwrap(VectorRenderer.snapshot(original).dataProvider?.data) as Data
        XCTAssertEqual(retained, reference)
    }

    func testMultisampleOppositeWindingAcrossTiles() throws {
        let renderer = try VectorRenderer()
        var scene = Scene()
        // A reversed contour cancels the outer winding, including at tile seams.
        var path = VectorPath.rect(1, 1, 62, 62)
        path.move(to: Point(8.25, 8))
        path.line(to: Point(8.25, 56))
        path.line(to: Point(55.75, 56))
        path.line(to: Point(55.75, 8))
        path.close()
        scene.fill(path, with: .solid(.white), rule: .nonZero)
        for mode in [Antialiasing.singleSample, .msaa8, .msaa16] {
            let image = try renderer.render(scene, width: 64, height: 64, antialiasing: mode)
            for y in [15, 16, 31, 32, 47, 48] {
                XCTAssertEqual(pixel(image, 7, y), 0xffff_ffff)
                XCTAssertEqual(pixel(image, 8, y), mode == .singleSample ? 0 : 0x4040_4040)
                XCTAssertEqual(pixel(image, 32, y), 0)
                XCTAssertEqual(pixel(image, 55, y), mode == .singleSample ? 0 : 0x4040_4040)
                XCTAssertEqual(pixel(image, 56, y), 0xffff_ffff)
            }
        }
    }

    func testMultisampleClipAndWinding() throws {
        let renderer = try VectorRenderer()
        var shape = VectorPath.rect(1, 1, 48, 48)
        shape.append(.rect(9, 9, 32, 32))
        for mode in [Antialiasing.singleSample, .msaa8, .msaa16] {
            for rule in [FillRule.nonZero, .evenOdd] {
                var scene = Scene()
                scene.beginClip(.rect(4.25, 0, 40, 48))
                scene.fill(shape, with: .solid(.white), rule: rule)
                scene.endClip()
                let texture = try renderer.render(scene, width: 50, height: 50, antialiasing: mode)
                XCTAssertEqual(pixel(texture, 4, 20), mode == .singleSample ? 0xffff_ffff : 0xbfbf_bfbf)
                XCTAssertEqual(pixel(texture, 6, 20), 0xffff_ffff)
                XCTAssertEqual(pixel(texture, 25, 20), rule == .evenOdd ? 0 : 0xffff_ffff)
                XCTAssertEqual(pixel(texture, 46, 20), 0)
            }
        }
    }
}
