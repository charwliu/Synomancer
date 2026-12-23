import CoreGraphics
import XCTest
import GraphicsCore

final class PaintTests: XCTestCase {
    let identity = Affine2D(a: 1, b: 0, c: 0, d: 1, tx: 0, ty: 0)
    let singular = Affine2D(a: 1, b: 1, c: 1, d: 1, tx: 0, ty: 0)
    let zero = Point2D(x: 0, y: 0)

    func testSharedColorSpace() throws {
        for space in [ColorSpace.sRGB, .linearSRGB, .displayP3] {
            let color = try ColorValue(.init(1, 0, 0, 1), in: space)
            let image = try ImageResource(id: ImageID(scope: .zero, key: "red", revision: 1),
                width: 1, height: 1, rowBytes: 4, format: .rgba8, space: color.space,
                orientation: .up, bytes: [255, 0, 0, 255])
            XCTAssertEqual(image.space, space)
        }
    }

    func testPremultipliedInterpolation() throws {
        let red = try SRGBA(1, 0, 0, 0), blue = try SRGBA(0, 0, 1)
        XCTAssertEqual(try red.interpolated(to: blue, fraction: 0.5).components, SIMD4(0, 0, 1, 0.5))
        XCTAssertEqual(try red.interpolated(to: red, fraction: 0).components, .zero)
        XCTAssertThrowsError(try red.interpolated(to: blue, fraction: 1.01))
        XCTAssertThrowsError(try SRGBA(.nan, 0, 0)) { XCTAssertEqual($0 as? GraphicsValueError, .nonFinite) }
        XCTAssertThrowsError(try SRGBA(1.1, 0, 0)) { XCTAssertEqual($0 as? GraphicsValueError, .outOfRange) }
        let extended = SIMD4(-0.3, 1.4, 0, 0.8)
        XCTAssertEqual(try ColorValue(extended, in: .displayP3).channels, extended)
        XCTAssertThrowsError(try ColorValue(SIMD4(0, 0, 0, 2), in: .linearSRGB))
    }

    func testUnequalAlphaIsSymmetric() throws {
        let faint = try SRGBA(1, 0, 0, 1e-20)
        let opaque = try SRGBA(0, 0, 1)
        let result = try faint.interpolated(to: opaque, fraction: 0.5)
        XCTAssertEqual(result.components.x, 1e-20, accuracy: 1e-34)
        XCTAssertEqual(result, try opaque.interpolated(to: faint, fraction: 0.5))
    }

    func testICCProfiles() throws {
        for space in [CGColorSpace.sRGB, CGColorSpace.displayP3] {
            let profile = try XCTUnwrap(CGColorSpace(name: space)?.copyICCData()) as Data
            let bytes = Array(profile)
            let value = try ColorValue(.zero, in: .icc(profile: bytes))
            XCTAssertEqual(value.space, .icc(profile: bytes))
            for n in [0, 12, 128, bytes.count - 1] {
                XCTAssertThrowsError(try ColorValue(.zero, in: .icc(profile: Array(bytes.prefix(n)))))
            }
            var corrupt = bytes
            corrupt[136] = 255
            XCTAssertThrowsError(try ColorValue(.zero, in: .icc(profile: corrupt)))
            corrupt = bytes
            corrupt[16] = 0
            XCTAssertThrowsError(try ColorValue(.zero, in: .icc(profile: corrupt)))
        }
    }

    func testBrushValidationAppliesToBothOperations() throws {
        let a = try ColorStop(offset: 0, color: ColorValue(.zero, in: .linearSRGB))
        let b = try ColorStop(offset: 1, color: ColorValue(SIMD4(repeating: 1), in: .linearSRGB))
        let geometry = GraphicsCore.Gradient.Geometry.sweep(center: zero, startRadians: 2, endRadians: -2)
        let stroke = Brush.gradient(.init(geometry: geometry, stops: [a, b], interpolation: .displayP3,
                                    spread: .repeatPattern, toUser: singular))
        XCTAssertThrowsError(try Paint(fill: .color(a.color), stroke: stroke, style: StrokeStyle(width: 1))) {
            XCTAssertEqual($0 as? GraphicsValueError, .singular)
        }
        XCTAssertThrowsError(try Paint(fill: .gradient(.init(geometry: geometry, stops: [a, b],
            interpolation: .icc(profile: []), spread: .pad, toUser: identity))))
        XCTAssertNoThrow(try Paint(fill: .gradient(.init(geometry: geometry, stops: [a, b],
            interpolation: .linearSRGB, spread: .pad, toUser: identity))))
    }

    func testStroke() throws {
        let style = try StrokeStyle(width: 2, startCap: .round, endCap: .square, dash: [1, 0, 3], phase: -9)
        XCTAssertEqual(style.phase, 7)
        XCTAssertEqual(style.dash, [1, 0, 3, 1, 0, 3])
        XCTAssertEqual(style.startCap, .round)
        XCTAssertEqual(style.endCap, .square)
        XCTAssertThrowsError(try StrokeStyle(width: 0))
        XCTAssertThrowsError(try StrokeStyle(width: 1, miterLimit: 0.9))
        for invalid in [[0.0, 0], [1, -1], [.greatestFiniteMagnitude], [.infinity]] {
            XCTAssertThrowsError(try StrokeStyle(width: 1, dash: invalid))
        }
        let ink = try Brush.solid(SRGBA(0, 0, 0))
        XCTAssertThrowsError(try Paint(fill: nil))
        XCTAssertThrowsError(try Paint(fill: ink, style: style))
        XCTAssertThrowsError(try Paint(fill: nil, stroke: ink))
        XCTAssertNoThrow(try Paint(fill: nil, stroke: ink, style: style))
    }

    func testGradientValidationAndHardEdges() throws {
        let a = try ColorStop(offset: 0.5, color: ColorValue(SIMD4(1, 0, 0, 1), in: .sRGB))
        let b = try ColorStop(offset: 0.5, color: ColorValue(SIMD4(0, 0, 1, 1), in: .displayP3))
        let c = try ColorStop(offset: 1, color: b.color)
        let line = GraphicsCore.Gradient.Geometry.linear(start: zero, end: Point2D(x: 1, y: 0))
        func paint(_ geometry: GraphicsCore.Gradient.Geometry, _ stops: [ColorStop]) throws -> Paint {
            try Paint(fill: .gradient(.init(geometry: geometry, stops: stops, interpolation: .linearSRGB,
                                      spread: .reflect, toUser: identity)))
        }
        guard case let .gradient(gradient) = try paint(line, [a, b, c]).fill else {
            return XCTFail("Missing gradient")
        }
        XCTAssertEqual(gradient.stops.map(\.color), [a.color, b.color, c.color])
        XCTAssertThrowsError(try paint(line, [a]))
        XCTAssertThrowsError(try paint(line, [c, b]))
        XCTAssertThrowsError(try paint(.linear(start: zero, end: zero), [a, c]))
        XCTAssertThrowsError(try paint(.radial(center: zero, radius: 1, focus: zero, focalRadius: -1), [a, c]))
        XCTAssertThrowsError(try paint(.sweep(center: zero, startRadians: 1, endRadians: 1), [a, c]))
        XCTAssertThrowsError(try ColorStop(offset: -0.1, color: a.color))
    }

    func testImageAndPattern() throws {
        let id = try ImageID(scope: SIMD2(1, 2), key: "tile", revision: 0)
        let step = Size2D(width: 4, height: 2)
        XCTAssertNoThrow(try Paint(fill: .pattern(Pattern(tile: id, step: step, toUser: identity))))
        XCTAssertThrowsError(try Pattern(tile: id, step: step, toUser: singular))
        XCTAssertThrowsError(try Pattern(tile: id, step: Size2D(width: 0, height: 1), toUser: identity))
        XCTAssertThrowsError(try Paint(fill: .image(id, toUser: singular)))
    }
}
