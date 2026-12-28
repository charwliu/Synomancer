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

    func testAdam7IndexedAndPackedGray() throws {
        // Odd dimensions, Up filter, per-pass row padding, translucent blue and opaque red.
        let image = try GlyphPNG.decode(XCTUnwrap(Data(base64Encoded:
            "iVBORw0KGgoAAAANSUhEUgAAAAkAAAAJAQMAAAGtWKTFAAAABlBMVEUAAP//AADF+ovTAAAAAXRSTlOArV5bRgAAACpJREFUeJxjamA6wMQAhA5AeICpgckDCB2YHjAVMG0Akp4MIDSpgUm1AQC0PQkgEubNYgAAAABJRU5ErkJggg==")))
        var expected = [UInt8]()
        for y in 0..<9 {
            for x in 0..<9 {
                expected += (x + 2 * y) % 3 == 0 ? [255, 0, 0, 255] : [0, 0, 128, 128]
            }
        }
        XCTAssertEqual(image.pixels, expected)
        let single = try GlyphPNG.decode(XCTUnwrap(Data(base64Encoded:
            "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABBAAAAAGIiUbCAAAACklEQVR4nGNYAAAAogCh3I2xzAAAAABJRU5ErkJggg==")))
        XCTAssertEqual(single.pixels, [170, 170, 170, 255])
        let packed = try GlyphPNG.decode(XCTUnwrap(Data(base64Encoded:
            "iVBORw0KGgoAAAANSUhEUgAAAAUAAAABAgAAAAB5JSOOAAAAAnRSTlMAAQGU/a4AAAALSURBVHicY5ROBQAAoQCCoo6oNQAAAABJRU5ErkJggg==")))
        XCTAssertEqual(packed.pixels, [0,0,0,255, 0,0,0,0, 170,170,170,255, 255,255,255,255, 170,170,170,255])
    }

    func testFullDepthTransparency() throws {
        // The RGB samples differ only in a low bit. Only the first matches tRNS.
        let rgb = try GlyphPNG.decode(XCTUnwrap(Data(base64Encoded:
            "iVBORw0KGgoAAAANSUhEUgAAAAIAAAABEAIAAAAr0DSeAAAABnRSTlP//4AAAAHaWO18AAAAEklEQVR4nGP4/7+BgYERTDIAACjyBP5QdVZwAAAAAElFTkSuQmCC")))
        XCTAssertEqual(rgb.pixels, [0, 0, 0, 0, 255, 128, 0, 255])
        let rgba = try GlyphPNG.decode(XCTUnwrap(Data(base64Encoded:
            "iVBORw0KGgoAAAANSUhEUgAAAAIAAAABEAYAAACksqPJAAAAEklEQVR4nGP8/7+BgYEBhCEAACsDAwA6S1RmAAAAAElFTkSuQmCC")))
        XCTAssertEqual(rgba.pixels, [128, 64, 0, 128, 128, 64, 0, 128])
    }

    func testShortAdam7Rows() throws {
        // Valid CRC and deflate stream, but the ninth pixel is missing from every final-pass row.
        let data = try XCTUnwrap(Data(base64Encoded:
            "iVBORw0KGgoAAAANSUhEUgAAAAkAAAAJAQMAAAGtWKTFAAAABlBMVEUAAP//AADF+ovTAAAAAXRSTlOArV5bRgAAACdJREFUeJxjamA6wMQAhA5AeICpgckDCB2YHjAVMG0Akp5AOIlJFQCTJQgg6tBNnQAAAABJRU5ErkJggg=="))
        XCTAssertThrowsError(try GlyphPNG.decode(data))
    }

    func testInvalidFilter() throws {
        let data = try XCTUnwrap(Data(base64Encoded:
            "iVBORw0KGgoAAAANSUhEUgAAAAIAAAABCAYAAAD0In+KAAAAC0lEQVR4nGNlgAIAADYABgLhgcMAAAAASUVORK5CYII="))
        XCTAssertThrowsError(try GlyphPNG.decode(data))
    }
}
