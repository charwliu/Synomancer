import Foundation
@testable import GraphicsCoreHB
import XCTest

final class GlyphPNGTests: XCTestCase {
    func testPremultiplicationAndSubFilter() throws {
        // Two pixels, Sub-filtered RGBA. The second pixel wraps in the red channel.
        let data = try XCTUnwrap(Data(base64Encoded:
            "iVBORw0KGgoAAAANSUhEUgAAAAIAAAABCAYAAAD0In+KAAAAEUlEQVR4nGP838DQwMTwvx4AEI8DganVtS4AAAAASUVORK5CYII="))
        let decoded = try GlyphPNG.decode(data)
        XCTAssertEqual(decoded.width, 2)
        XCTAssertEqual(decoded.height, 1)
        XCTAssertEqual(decoded.pixels, [128, 64, 0, 128, 1, 128, 255, 255])
        for end in 0..<data.count {
            XCTAssertThrowsError(try GlyphPNG.decode(data.prefix(end)))
        }
        var corrupt = data
        corrupt[42] ^= 1
        XCTAssertThrowsError(try GlyphPNG.decode(corrupt))
    }

    func testInvalidFilter() throws {
        let data = try XCTUnwrap(Data(base64Encoded:
            "iVBORw0KGgoAAAANSUhEUgAAAAIAAAABCAYAAAD0In+KAAAAC0lEQVR4nGNlgAIAADYABgLhgcMAAAAASUVORK5CYII="))
        XCTAssertThrowsError(try GlyphPNG.decode(data))
    }
}
