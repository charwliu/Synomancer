import CoreText
import ImageIO
import Metal
import XCTest

@testable import MVG

final class PathTests: XCTestCase {
    func testText() throws {
        let font = CTFontCreateWithName("Helvetica" as CFString, 32, nil)
        let glyphs = VectorPath.text("Metal 中文", font: font)
        XCTAssertFalse(glyphs.commands.isEmpty)
        var scene = Scene()
        scene.fill(glyphs, with: .solid(.white), transform: .translation(2, 38))
        let texture = try VectorRenderer().render(scene, width: 256, height: 48)
        let image = try VectorRenderer.snapshot(texture)
        let bytes = try XCTUnwrap(image.dataProvider?.data)
        XCTAssertTrue((bytes as Data).contains(255))
    }
}
