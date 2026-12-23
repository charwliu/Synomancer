import CoreGraphics
import GraphicsCore
import struct GraphicsCore.ImageResource
import Metal
import XCTest
@testable import MVG

@MainActor
final class InputColorTests: XCTestCase {
    private func pixels(_ recorder: MVGRecorder, _ renderer: MVGRenderer,
                        region: PixelRegion? = nil) async throws -> [SIMD4<UInt8>] {
        let list = try recorder.finish()
        let area = try region ?? PixelRegion(x: 0, y: 0, width: Int(list.bounds.width), height: Int(list.bounds.height))
        let scene = try await renderer.compile(list)
        let tile = try await renderer.render(scene, request: RenderRequest(pageToPixels: .identity, region: area))
        var data = [SIMD4<UInt8>](repeating: .zero, count: area.width * area.height)
        data.withUnsafeMutableBytes {
            tile.texture.getBytes($0.baseAddress!, bytesPerRow: area.width * 4,
                                  from: MTLRegionMake2D(0, 0, area.width, area.height), mipmapLevel: 0)
        }
        return data.map { .init($0.z, $0.y, $0.x, $0.w) }
    }

    private func recording(_ image: ImageResource, width: Int, height: Int) throws -> MVGRecorder {
        let page = Rect2D(x: 0, y: 0, width: Double(width), height: Double(height))
        let resources = try ResourceTable(scope: photo.scope, images: [image], fonts: nil, maxImageBytes: 1 << 20)
        let recorder = try MVGRecorder(bounds: page, resources: resources)
        try recorder.draw(image: photo, in: page)
        return recorder
    }

    func testEightOrientationsAndPaddedRows() async throws {
        let renderer = try MVGRenderer()
        let cases: [(ImageOrientation, Int, [UInt8])] = [
            (.up, 3, [1, 2, 3, 4, 5, 6]), (.down, 3, [6, 5, 4, 3, 2, 1]),
            (.upMirrored, 3, [3, 2, 1, 6, 5, 4]), (.downMirrored, 3, [4, 5, 6, 1, 2, 3]),
            (.left, 2, [3, 6, 2, 5, 1, 4]), (.right, 2, [4, 1, 5, 2, 6, 3]),
            (.leftMirrored, 2, [1, 4, 2, 5, 3, 6]), (.rightMirrored, 2, [6, 3, 5, 2, 4, 1])
        ]
        let row: [UInt8] = [1, 2, 3, 9, 4, 5, 6, 9].flatMap { [UInt8($0 * 24), 0, 0, 255] }
        for (orientation, width, values) in cases {
            let image = try ImageResource(id: photo, width: 3, height: 2, rowBytes: 16, format: .rgba8,
                space: .sRGB, orientation: orientation, bytes: row)
            let recorder = try recording(image, width: width, height: 6 / width)
            let result = try await pixels(recorder, renderer)
            XCTAssertEqual(result.map { $0.x }, values.map { $0 * 24 }, "\(orientation)")
        }
    }

    func testRotatedPatternPreservesTilePhase() async throws {
        let renderer = try MVGRenderer()
        let image = try ImageResource(id: photo, width: 2, height: 1, rowBytes: 8,
            format: .rgba8, space: .sRGB, orientation: .right, bytes: [255, 0, 0, 255, 0, 0, 255, 255])
        let page = Rect2D(x: 0, y: 0, width: 4, height: 8)
        let table = try ResourceTable(scope: photo.scope, images: [image], fonts: nil, maxImageBytes: 8)
        let recorder = try MVGRecorder(bounds: page, resources: table)
        let pattern = try Brush.pattern(.init(tile: photo, step: .init(width: 1, height: 2), toUser: .identity))
        try recorder.draw(path: page.mvgPath, paint: GraphicsCore.Paint(fill: pattern))
        let cropped = try await pixels(recorder, renderer, region: .init(x: 2, y: 3, width: 1, height: 4))
        XCTAssertEqual(cropped.map { $0.x }, [0, 255, 0, 255])
        XCTAssertEqual(cropped.map { $0.z }, [255, 0, 255, 0])
    }

    func testHalfFloatAndAlphaImages() async throws {
        let renderer = try MVGRenderer()
        let half: [UInt8] = [0, 0x34, 0, 0, 0, 0, 0, 0x38, 99] // (0.25, 0, 0, 0.5), padding
        let image = try ImageResource(id: photo, width: 1, height: 2, rowBytes: 9, format: .premultipliedRGBA16Float,
            space: .linearSRGB, orientation: .right, bytes: half + Array(repeating: 0, count: 9))
        let result = try await pixels(recording(image, width: 2, height: 1), renderer)
        XCTAssertEqual(result[0], .zero)
        XCTAssertEqual(Int(result[1].x), 94, accuracy: 2)
        XCTAssertEqual(Int(result[1].w), 128, accuracy: 1)
        let mask = try ImageResource(id: photo, width: 2, height: 1, rowBytes: 3, format: .alpha8,
            space: .displayP3, orientation: .left, bytes: [0, 128, 42])
        let coverage = try await pixels(recording(mask, width: 1, height: 2), renderer)
        XCTAssertEqual(coverage, [.init(repeating: 128), .zero])
    }

    func testRejectInvalidHalfPixelsAtSeal() throws {
        for bits: UInt8 in [0x7c, 0x7e, 0x40, 0xbc] {
            let image = try ImageResource(id: photo, width: 1, height: 1, rowBytes: 8,
                format: .premultipliedRGBA16Float, space: .sRGB, orientation: .up,
                bytes: [0, 0, 0, 0, 0, 0, 0, bits])
            let recorder = try recording(image, width: 1, height: 1)
            XCTAssertThrowsError(try recorder.finish()) { XCTAssertEqual($0 as? MVGError, .invalidResource) }
        }
    }

    func testSolidAndImageInputsAgree() async throws {
        let renderer = try MVGRenderer()
        let profile = try XCTUnwrap(CGColorSpace(name: CGColorSpace.displayP3)?.copyICCData()) as Data
        for space in [ColorSpace.displayP3, .icc(profile: Array(profile)), .linearSRGB] {
            let image = try ImageResource(id: photo, width: 1, height: 1, rowBytes: 4, format: .premultipliedRGBA8,
                space: space, orientation: .up, bytes: [192, 96, 64, 255])
            let recorder = try recording(image, width: 2, height: 1)
            let color = try ColorValue(.init(192/255, 96/255, 64/255, 1), in: space)
            try recorder.draw(path: Rect2D(x: 1, y: 0, width: 1, height: 1).mvgPath, paint: GraphicsCore.Paint(fill: .color(color)))
            let result = try await pixels(recorder, renderer)
            for c in 0..<4 { XCTAssertEqual(Int(result[0][c]), Int(result[1][c]), accuracy: 2) }
            XCTAssertEqual(Int(result[1].x), space == .linearSRGB ? 225 : 206, accuracy: 2)
        }
    }

    func testSharedGradientLowersToScenePaint() throws {
        let map = Affine2D(translationX: 4, y: 8)
        let definition = try GraphicsCore.Gradient(
            geometry: .linear(start: .zero, end: .init(10, 0)),
            stops: [
                .init(offset: 0, color: .init(.init(0, 0, 0, 1), in: .displayP3)),
                .init(offset: 1, color: .init(.init(1, 1, 1, 1), in: .displayP3))
            ], interpolation: .displayP3, spread: .reflect, toUser: map)
        let paint = try GraphicsCore.Paint(fill: .gradient(definition))
        let ink = try Ink(XCTUnwrap(paint.fill))
        guard case let .linear(ramp, start, end) = ink.brush else { return XCTFail("Expected linear gradient") }
        XCTAssertEqual(ink.placement, map)
        XCTAssertEqual(start, .zero)
        XCTAssertEqual(end, .init(10, 0))
        let gradient: MVG.Gradient = ramp
        XCTAssertEqual(gradient.extend, .reflect)
        XCTAssertEqual(gradient.interpolation, .displayP3)
        let source: MVG.Paint = .linear(gradient, from: .zero, to: .init(10, 0))
        var scene = Scene()
        scene.fill(VectorPath(), with: source)
        guard case .paint(.linear(let recorded, _, _)) = scene.draws.first?.operation else {
            return XCTFail("Expected scene gradient")
        }
        XCTAssertEqual(recorded, gradient)
    }

    func testWideStopsInterpolateBeforeGamutClipping() async throws {
        let renderer = try MVGRenderer()
        let page = Rect2D(x: 0, y: 0, width: 101, height: 2)
        let recorder = try MVGRecorder(bounds: page, resources: testResources())
        let profile = try XCTUnwrap(CGColorSpace(name: CGColorSpace.displayP3)?.copyICCData()) as Data
        for (index, space) in [ColorSpace.displayP3, .icc(profile: Array(profile))].enumerated() {
            let brush = try Brush.gradient(.init(geometry: .linear(start: .zero, end: .init(101, 0)), stops: [
                .init(offset: 0, color: .init(.init(1, 0, 0, 1), in: space)),
                .init(offset: 1, color: .init(.init(0, 0, 1, 1), in: space))
            ], interpolation: space, spread: .pad, toUser: .identity))
            try recorder.draw(path: Rect2D(x: 0, y: Double(index), width: 101, height: 1).mvgPath,
                              paint: GraphicsCore.Paint(fill: brush))
        }
        let result = try await pixels(recorder, renderer)
        // D65 P3 (0.5, 0, 0.5) maps to sRGB (0.549, 0, 0.518) after clipping.
        for index in [50, 151] {
            XCTAssertEqual(Int(result[index].x), 140, accuracy: 2)
            XCTAssertEqual(result[index].y, 0)
            XCTAssertEqual(Int(result[index].z), 132, accuracy: 2)
        }
    }

    func testGradientSpacesAndTransparentStops() async throws {
        let renderer = try MVGRenderer()
        let page = Rect2D(x: 0, y: 0, width: 101, height: 4)
        let recorder = try MVGRecorder(bounds: page, resources: testResources())
        let spaces: [ColorSpace] = [.sRGB, .linearSRGB, .displayP3, .sRGB]
        for (index, space) in spaces.enumerated() {
            let a = try ColorValue(index == 3 ? .init(1, 0, 0, 0) : .init(0, 0, 0, 1), in: .displayP3)
            let b = try ColorValue(index == 3 ? .init(0, 0, 1, 1) : .init(repeating: 1), in: .sRGB)
            let brush = try Brush.gradient(.init(geometry: .linear(start: .zero, end: .init(101, 0)),
                stops: [.init(offset: 0, color: a), .init(offset: 1, color: b)],
                interpolation: space, spread: .pad, toUser: .identity))
            try recorder.draw(path: Rect2D(x: 0, y: Double(index), width: 101, height: 1).mvgPath,
                              paint: GraphicsCore.Paint(fill: brush))
        }
        let mid = try await pixels(recorder, renderer, region: .init(x: 50, y: 0, width: 1, height: 4))
        for i in 0..<3 { XCTAssertEqual(Int(mid[i].x), i == 1 ? 188 : 128, accuracy: 2) }
        XCTAssertEqual(mid[3].x, 0)
        XCTAssertEqual(Int(mid[3].z), 128, accuracy: 2)
        XCTAssertEqual(mid[3].z, mid[3].w)
    }
}
