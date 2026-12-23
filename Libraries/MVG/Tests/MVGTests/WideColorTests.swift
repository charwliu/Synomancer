import GraphicsCore
import struct GraphicsCore.ImageResource
import Metal
import XCTest
@testable import MVG

@MainActor
final class WideColorTests: XCTestCase {
    private let bounds = Rect2D(x: 0, y: 0, width: 32, height: 32)

    private func sample(_ tile: RenderedTile, _ x: Int = 0, _ y: Int = 0) -> SIMD4<Float> {
        XCTAssertEqual(tile.texture.pixelFormat, .rgba16Float)
        var pixel = SIMD4<Float16>.zero
        withUnsafeMutableBytes(of: &pixel) {
            tile.texture.getBytes($0.baseAddress!, bytesPerRow: 8,
                                  from: MTLRegionMake2D(x, y, 1, 1), mipmapLevel: 0)
        }
        return SIMD4<Float>(pixel)
    }

    private func request(_ output: ColorSpace = .linearSRGB, _ sampling: MVGSampling = .analytic,
                         text: MVGTextMode = .automatic) throws -> RenderRequest {
        try RenderRequest(pageToPixels: .identity, region: .init(x: 0, y: 0, width: 32, height: 32),
                          sampling: sampling, text: text, output: output)
    }

    func testP3PrimarySurvivesMixedOutputAndClipSpill() async throws {
        let r = try MVGRecorder(bounds: bounds, resources: testResources())
        let red = try Brush.color(.init(.init(1, 0, 0, 1), in: .displayP3))
        try r.draw(path: bounds.mvgPath, paint: .init(fill: red))
        for _ in 0..<7 {
            try r.beginLayer(.init(bounds: bounds, opacity: 0.5))
            try r.draw(path: bounds.mvgPath, paint: .init(fill: red))
        }
        for _ in 0..<7 { try r.endLayer() }
        let renderer = try MVGRenderer()
        let scene = try await renderer.compile(r.finish())
        let small = try await renderer.render(scene, request: request(.sRGB))
        XCTAssertEqual(small.texture.pixelFormat, .bgra8Unorm)
        for aa in [MVGSampling.analytic, .msaa4] {
            let linear = sample(try await renderer.render(scene, request: request(.linearSRGB, aa)), 8, 8)
            // D65 Display P3 red expressed in extended linear sRGB.
            XCTAssertEqual(linear.x, 1.22494, accuracy: 0.001)
            XCTAssertEqual(linear.y, -0.04206, accuracy: 0.0003)
            XCTAssertEqual(linear.z, -0.01964, accuracy: 0.0003)
            let p3 = sample(try await renderer.render(scene, request: request(.displayP3, aa)), 8, 8)
            XCTAssertEqual(p3.x, 1, accuracy: 0.001)
            XCTAssertLessThan(max(p3.y, p3.z), 0.002)
        }
    }

    func testDisplayP3BitmapAndBrushAgreeAfterRotation() async throws {
        let image = try ImageResource(id: photo, width: 2, height: 1, rowBytes: 8, format: .rgba8,
            space: .displayP3, orientation: .right, bytes: [0, 255, 0, 255, 255, 0, 0, 255])
        let resources = try ResourceTable(scope: .zero, images: [image], fonts: nil, maxImageBytes: 8)
        let r = try MVGRecorder(bounds: bounds, resources: resources)
        try r.draw(image: photo, in: Rect2D(x: 0, y: 0, width: 1, height: 2))
        let green = try Brush.color(.init(.init(0, 1, 0, 1), in: .displayP3))
        try r.draw(path: Rect2D(x: 1, y: 0, width: 1, height: 1).mvgPath, paint: .init(fill: green))
        let renderer = try MVGRenderer()
        let scene = try await renderer.compile(r.finish())
        let linear = try await renderer.render(scene, request: request())
        for i in 0..<3 {
            XCTAssertEqual(sample(linear)[i], sample(linear, 1)[i], accuracy: 0.001)
        }
        XCTAssertEqual(sample(linear).x, -0.22494, accuracy: 0.001)
        let p3 = try await renderer.render(scene, request: request(.displayP3))
        XCTAssertEqual(sample(p3).y, 1, accuracy: 0.001)
        XCTAssertLessThan(max(sample(p3).x, sample(p3).z), 0.002)
        XCTAssertEqual(sample(p3, 0, 1).x, 1, accuracy: 0.001)
    }

    func testLinearLightCompositingAndSubByteDifferences() async throws {
        let r = try MVGRecorder(bounds: bounds, resources: testResources())
        try r.draw(path: bounds.mvgPath, paint: .init(fill: .solid(.init(0, 0, 0))))
        try r.draw(path: bounds.mvgPath, paint: .init(fill: .solid(.init(1, 1, 1, 0.5))))
        for (i, value) in [0.125, 0.1255].enumerated() {
            let c = try Brush.color(.init(.init(value, 0, 0, 1), in: .linearSRGB))
            try r.draw(path: Rect2D(x: Double(i), y: 0, width: 1, height: 32).mvgPath, paint: .init(fill: c))
        }
        let renderer = try MVGRenderer()
        let scene = try await renderer.compile(r.finish())
        let tile = try await renderer.render(scene, request: request())
        XCTAssertEqual(sample(tile, 8).x, 0.5, accuracy: 0.0003)
        XCTAssertEqual(sample(tile).x, 0.125, accuracy: 0.00015)
        XCTAssertEqual(sample(tile, 1).x, 0.1255, accuracy: 0.00015)
    }

    func testWideRampAndTransparentLayerTile() async throws {
        let r = try MVGRecorder(bounds: bounds, resources: testResources())
        let color = try ColorValue(.init(1.25, -0.125, 0.1255, 0.25), in: .linearSRGB)
        let brush = try Brush.gradient(.init(geometry: .linear(start: .zero, end: .init(32, 0)),
            stops: [.init(offset: 0, color: color), .init(offset: 1, color: color)],
            interpolation: .linearSRGB, spread: .pad, toUser: .identity))
        try r.beginLayer(.init(bounds: bounds, opacity: 0.5, mask: .alpha(photo)))
        try r.draw(path: bounds.mvgPath, paint: .init(fill: brush))
        try r.endLayer()
        let renderer = try MVGRenderer()
        let scene = try await renderer.compile(r.finish())
        let tile = try await renderer.render(scene, request: request())
        let crop = try RenderRequest(pageToPixels: .identity, region: .init(x: 6, y: 7, width: 9, height: 12),
                                     output: .linearSRGB)
        let pixel = sample(try await renderer.render(scene, request: crop))
        XCTAssertEqual(pixel, sample(tile, 6, 7))
        XCTAssertEqual(pixel.x, 0.15625, accuracy: 0.0002)
        XCTAssertEqual(pixel.y, -0.015625, accuracy: 0.00002)
        XCTAssertEqual(pixel.z, 0.0156875, accuracy: 0.00002)
        XCTAssertEqual(pixel.w, 0.125, accuracy: 0.0001)
    }

    func testHalfFloatBitmapUploadAndBatchContinuation() async throws {
        let values: [Float16] = [0.625, -0.0625, 0.1255, 0.5]
        let images = try (0...64).map { i in
            try ImageResource(id: ImageID(scope: .zero, key: String(i), revision: 0),
                width: 1, height: 1, rowBytes: 8, format: .premultipliedRGBA16Float,
                space: .linearSRGB, orientation: .up,
                bytes: i == 0 ? values.withUnsafeBytes { Array($0) } : Array(repeating: 0, count: 8))
        }
        let resources = try ResourceTable(scope: .zero, images: images, fonts: nil, maxImageBytes: 65 * 8)
        let r = try MVGRecorder(bounds: bounds, resources: resources)
        try r.setFillOpacity(0.5)
        for image in images { try r.draw(image: image.id, in: bounds) }
        let renderer = try MVGRenderer()
        let prepared = try await renderer.prepare(renderer.compile(r.finish()), request: request())
        XCTAssertTrue(prepared.work.plan.batches.contains { $0.previous != nil })
        XCTAssertEqual(prepared.work.plan.uploadBytes, 16)
        let pixel = sample(try await renderer.submit(prepared).result(), 16, 16)
        XCTAssertEqual(pixel.x, 0.3125, accuracy: 0.0003)
        XCTAssertEqual(pixel.y, -0.03125, accuracy: 0.0001)
        XCTAssertEqual(pixel.z, 0.06275, accuracy: 0.0001)
        XCTAssertEqual(pixel.w, 0.25, accuracy: 0.0002)
    }

    func testAtlasAndOutlineRetainWideTint() async throws {
        let r = try MVGRecorder(bounds: bounds, resources: testResources())
        let ink = try Brush.color(.init(.init(1.25, -0.125, 0.1255, 1), in: .linearSRGB))
        try r.draw(text: testText([1], [.zero]), paint: .init(fill: ink))
        let renderer = try MVGRenderer()
        let scene = try await renderer.compile(r.finish())
        for mode in [MVGTextMode.atlas, .outlines] {
            let prepared = try await renderer.prepare(scene, request: request(text: mode))
            if mode == .atlas { XCTAssertFalse(prepared.work.plan.atlases.isEmpty) }
            let pixel = sample(try await renderer.submit(prepared).result(), 4, 15)
            XCTAssertEqual(pixel.x, 1.25, accuracy: 0.001)
            XCTAssertEqual(pixel.y, -0.125, accuracy: 0.0002)
            XCTAssertEqual(pixel.z, 0.1255, accuracy: 0.0002)
        }
    }

    func testFractionalOffsetAndIdentityMatrixPreserveExtendedRGB() async throws {
        let layer = try MVGRecorder(bounds: bounds, resources: testResources())
        let c = try Brush.color(.init(.init(1.25, -0.125, 0.25, 1), in: .linearSRGB))
        try layer.draw(path: Rect2D(x: 0, y: 0, width: 16, height: 32).mvgPath, paint: .init(fill: c))
        let identity = (0..<20).map { $0 % 6 == 0 ? 1.0 : 0.0 }
        let r = try MVGRecorder(bounds: bounds, resources: testResources())
        try r.composite(layer.finish(), filters: [.matrix(identity), .offset(0.5, 0)],
                        clip: nil, mask: nil, mode: .alpha, opacity: 1)
        let renderer = try MVGRenderer()
        let scene = try await renderer.compile(r.finish())
        let result = try await renderer.render(scene, request: request())
        let edge = sample(result, 16, 16)
        XCTAssertEqual(edge.x, 0.625, accuracy: 0.001)
        XCTAssertEqual(edge.y, -0.0625, accuracy: 0.0001)
        XCTAssertEqual(edge.w, 0.5, accuracy: 0.0003)
    }

    func testSubSampleGradientHardEdgesAndNarrowTransition() async throws {
        let r = try MVGRecorder(bounds: bounds, resources: testResources())
        let black = try ColorValue(.init(0, 0, 0, 1), in: .linearSRGB)
        let red = try ColorValue(.init(1, 0, 0, 1), in: .linearSRGB)
        // Entire pulse lies between the first two samples of a 512-entry ramp.
        let stops = try [ColorStop(offset: 2.5 / 4096, color: black),
                         ColorStop(offset: 2.5 / 4096, color: red),
                         ColorStop(offset: 4.5 / 4096, color: red),
                         ColorStop(offset: 6.5 / 4096, color: black)]
        let brush = Brush.gradient(.init(geometry: .linear(start: .zero, end: .init(4096, 0)),
                                         stops: stops, interpolation: .linearSRGB, spread: .pad, toUser: .identity))
        try r.draw(path: bounds.mvgPath, paint: .init(fill: brush))
        let renderer = try MVGRenderer()
        let scene = try await renderer.compile(r.finish())
        for aa in [MVGSampling.analytic, .msaa4] {
            for x in [0, 1] {
                let region = try PixelRegion(x: x, y: 0, width: 32 - x, height: 32)
                let tile = try await renderer.render(scene, request: .init(pageToPixels: .identity,
                    region: region, sampling: aa, output: .linearSRGB))
                for (index, expected) in [Float(0), 1, 1, 1, 0.5, 0].enumerated() {
                    XCTAssertEqual(sample(tile, index + 1 - x, 12).x, expected, accuracy: 0.001)
                }
            }
        }
    }

    func testLongGradientResolvesAdjacentSamplesAndExternalTarget() async throws {
        let device = try XCTUnwrap(MTLCreateSystemDefaultDevice())
        let renderer = try MVGRenderer(device: device)
        let r = try MVGRecorder(bounds: bounds, resources: testResources())
        let gradient = try Brush.gradient(.init(geometry: .linear(start: .zero, end: .init(4096, 0)), stops: [
            .init(offset: 0, color: .init(.init(0, 0, 0, 1), in: .linearSRGB)),
            .init(offset: 1, color: .init(.init(1, 0, 0, 1), in: .linearSRGB))
        ], interpolation: .linearSRGB, spread: .pad, toUser: .identity))
        try r.draw(path: bounds.mvgPath, paint: .init(fill: gradient))
        let scene = try await renderer.compile(r.finish())
        let prepared = try await renderer.prepare(scene, request: request())
        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba16Float, width: 32,
                                                         height: 32, mipmapped: false)
        d.usage = .renderTarget
        d.storageMode = .shared
        let target = try XCTUnwrap(device.makeTexture(descriptor: d))
        let result = try await renderer.submit(prepared, target: target).result()
        XCTAssertTrue(result.texture === target)
        for i in 1..<32 {
            XCTAssertEqual(sample(result, i).x - sample(result, i - 1).x, 1 / 4096, accuracy: 0.00001)
        }
    }

    func testDenseHardStopsSurviveAndConsumeArenaBudget() async throws {
        let device = try XCTUnwrap(MTLCreateSystemDefaultDevice())
        let renderer = try MVGRenderer(device: device)
        let r = try MVGRecorder(bounds: bounds, resources: testResources())
        let black = try ColorValue(.init(0, 0, 0, 1), in: .linearSRGB)
        let white = try ColorValue(.init(repeating: 1), in: .linearSRGB)
        var stops = [ColorStop]()
        for i in 0..<1024 {
            let color = i.isMultiple(of: 2) ? black : white
            stops.append(try ColorStop(offset: Double(i) / 1024, color: color))
            stops.append(try ColorStop(offset: Double(i + 1) / 1024, color: color))
        }
        let brush = Brush.gradient(.init(geometry: .linear(start: .init(-992, 0), end: .init(32, 0)),
                                         stops: stops, interpolation: .linearSRGB, spread: .pad, toUser: .identity))
        try r.draw(path: bounds.mvgPath, paint: .init(fill: brush))
        let list = try r.finish()
        let scene = try await renderer.compile(list)
        let prepared = try await renderer.prepare(scene, request: request())
        let plan = prepared.work.plan
        let encoding = try XCTUnwrap(plan.batches.first?.encoding)
        XCTAssertEqual(encoding.knots.count, 1 + 5 * stops.count)
        XCTAssertGreaterThanOrEqual(plan.storageBytes, encoding.knots.count * 4)
        let allocation = try AllocationPlan(plan, device: device, growth: 1,
                                            external: false, request: prepared.request)
        let tile = try await renderer.submit(prepared).result()
        for x in 0..<32 {
            XCTAssertEqual(sample(tile, x, 16).x, Float(x % 2), accuracy: 0.001)
        }
        let capped = try MVGRenderer(device: device, budget: .init(cpuBytes: 8 << 20,
                                      gpuBytes: allocation.bytes - 1, inFlight: 1))
        do {
            _ = try await capped.render(capped.compile(list), request: request())
            XCTFail("Expected dense gradient budget rejection")
        } catch MVGError.capacityExceeded {}
        let usage = await capped.usage()
        XCTAssertEqual(usage.inFlight, 0)
        XCTAssertEqual(usage.gpuBytes, 0)
    }

    func testFloatingSurfacesAreBudgetedBeforeSubmission() async throws {
        let device = try XCTUnwrap(MTLCreateSystemDefaultDevice())
        let renderer = try MVGRenderer(device: device)
        let r = try MVGRecorder(bounds: bounds, resources: testResources())
        try r.draw(path: bounds.mvgPath, paint: .init(fill: .solid(.init(1, 1, 1))))
        let list = try r.finish()
        let scene = try await renderer.compile(list)
        let prepared = try await renderer.prepare(scene, request: request())
        let allocation = try AllocationPlan(prepared.work.plan, device: device, growth: 1,
                                            external: false, request: prepared.request)
        let capped = try MVGRenderer(device: device, budget: .init(cpuBytes: 8 << 20,
                                      gpuBytes: allocation.bytes - 1, inFlight: 1))
        do {
            _ = try await capped.render(capped.compile(list), request: request())
            XCTFail("Expected GPU budget rejection")
        } catch MVGError.capacityExceeded {}
        let usage = await capped.usage()
        XCTAssertEqual(usage.gpuBytes, 0)
        XCTAssertEqual(usage.inFlight, 0)
    }
}
