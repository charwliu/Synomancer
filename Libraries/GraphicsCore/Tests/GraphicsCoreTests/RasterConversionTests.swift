@_spi(PDFRendering) import GraphicsCore
import XCTest

final class RasterConversionTests: XCTestCase {
    func testJPEGDestinationGrowthAndValidation() throws {
        let bytes = (0..<(160 * 128 * 3)).map { UInt8(truncatingIfNeeded: $0 * 97) }
        let data = try RasterPixels.jpeg(rgb: bytes, width: 160, height: 128, quality: 0.9)
        XCTAssertGreaterThan(data.count, 4096)
        let image = try XCTUnwrap(ImageDecoder.decode(data, maxSize: 160)?.pixels)
        XCTAssertEqual(image.width, 160)
        XCTAssertEqual(image.height, 128)
        XCTAssertThrowsError(try RasterPixels.jpeg(rgb: bytes, width: 16, height: 128, quality: 1))
    }

    func testPaddedRowsAndInvisibleSamples() throws {
        let bytes = Data([100, 0, 0, 128, 1, 2, 3, 4, 99, 23, 6, 0, 5, 6, 7, 8])
        let image = try XCTUnwrap(RasterPixels(width: 1, height: 2, bytesPerRow: 8, bytes: bytes))
        let (colors, alpha) = try image.unassociatedSamples()
        XCTAssertEqual(colors, [199, 0, 0, 0, 0, 0])
        XCTAssertEqual(alpha, [128, 0])
        let gray = try RasterPixels.premultiplied(width: 2, height: 1, channels: 1,
                                                   samples: Data([255, 120]), alpha: Data([120, 0]))
        XCTAssertEqual(gray.bytes, Data([120, 120, 120, 120, 0, 0, 0, 0]))
        XCTAssertThrowsError(try RasterPixels.premultiplied(width: .max, height: 2, channels: 3,
                                                            samples: bytes, alpha: nil))
    }
}
