@_spi(PDFRendering) import GraphicsCore
import XCTest

final class RasterPaintTests: XCTestCase {
    func testClippedTileAndPadding() throws {
        let input: [UInt8] = [1,2,3,0, 4,5,6,0, 99,99, 7,8,9,0, 10,11,12,0, 99,99]
        let output = try input.withUnsafeBytes {
            try RasterPixels.opaqueRGB(width: 2, height: 2, rgbx: $0, stride: 10,
                origin: .init(x: 10, y: 20),
                masks: [.init(origin: .init(x: 9, y: 21.1), size: .init(width: 1.7, height: 3))], gray: 255)
        }
        XCTAssertEqual(output, [1,2,3,4,5,6,255,255,255,10,11,12])
    }

    func testRampCoverageAndOrientation() throws {
        let stops = try [ColorStop(offset: 0, color: ColorValue(.init(0,0,0,1), in: .sRGB)),
                         ColorStop(offset: 1, color: ColorValue(.init(1,1,1,1), in: .sRGB))]
        let grid = Affine2D(a: 1, b: 0, c: 0, d: -1, tx: 0, ty: 2)
        let identity = Affine2D(a: 1, b: 0, c: 0, d: 1, tx: 0, ty: 0)
        let ramp = Gradient(geometry: .linear(start: .init(x: 0, y: 0), end: .init(x: 0, y: 2)),
                            stops: stops, interpolation: .sRGB, spread: .pad, toUser: identity)
        XCTAssertEqual(try ramp.raster(width: 1, height: 2, pixelsToUser: grid, luminosity: 0.5).bytes, Data([96,32]))
        let center = Point2D(x: 0.5, y: 0.5)
        let radial = Gradient(geometry: .radial(center: center, radius: 2, focus: center, focalRadius: 0),
                              stops: stops, interpolation: .sRGB, spread: .pad, toUser: identity)
        XCTAssertEqual(try radial.raster(width: 2, height: 1, pixelsToUser: grid).bytes.prefix(4), Data([128,128,128,255]))
    }

    func testCalibrationAndMalformedSamples() throws {
        let gray = try XCTUnwrap(RasterProfile(white: [0.95047,1,1.08883], black: [0,0,0], gamma: [1]))
        XCTAssertEqual(try gray.rgba(Data([128]), intent: .perceptual), [188,188,188,255])
        XCTAssertNil(RasterProfile(iccData: Data(repeating: 0, count: 256), channels: 3))
        XCTAssertThrowsError(try RasterProfile.deviceCMYK.rgba(Data([1,2,3]), intent: .saturation))
    }
}
