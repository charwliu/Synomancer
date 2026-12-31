@preconcurrency import Metal
import MetalKit
@_spi(Reader) import MVGPresentation
import XCTest

final class MetalCompositorTests: XCTestCase {
    private struct Frame: MVGTextureFrame {
        let size = CGSize(width: 9, height: 7)
        var layers: [(any MTLTexture, CGRect)] = []

        func forEachTexture(_ visit: (any MTLTexture, CGRect) throws -> Void) throws {
            for (texture, destination) in layers { try visit(texture, destination) }
        }
    }

    @MainActor func testReplacementAndClear() async throws {
        let device = try XCTUnwrap(MTLCreateSystemDefaultDevice())
        func texture(_ width: Int, _ height: Int, _ values: [UInt32]) throws -> any MTLTexture {
            let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm,
                width: width, height: height, mipmapped: false)
            d.storageMode = .shared
            d.usage = [.shaderRead, .shaderWrite, .renderTarget]
            let t = try XCTUnwrap(device.makeTexture(descriptor: d))
            values.withUnsafeBytes {
                t.replace(region: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0,
                          withBytes: $0.baseAddress!, bytesPerRow: width * 4)
            }
            return t
        }

        let target = try texture(9, 7, Array(repeating: 0xffff00ff, count: 63))
        let base = try texture(1, 1, [0xff2468ac])
        let patch = try texture(2, 2, [0x80704020, 0, 0x40302010, 0xff000000])
        let frame = Frame(layers: [
            (base, CGRect(x: -2, y: 1, width: 9, height: 4)),
            (patch, CGRect(x: 5, y: 3, width: 2, height: 2)),
            (base, CGRect(x: 8, y: 6, width: 4, height: 5))
        ])
        // Explicit pixel addresses, independent of the GPU's UV and edge calculations.
        var expected = [UInt32](repeating: 0, count: 63)
        for y in 1...4 {
            for x in 0...6 { expected[y * 9 + x] = 0xff2468ac }
        }
        expected[32] = 0x80704020
        expected[33] = 0
        expected[41] = 0x40302010
        expected[42] = 0xff000000
        expected[62] = 0xff2468ac
        for compute in [false, true] {
            let compositor = try MVGMetalCompositor(device: device, preferCompute: compute)
            for sample in [frame, Frame()] {
                let buffer = try compositor.encode(sample, into: target)
                let ok = await withCheckedContinuation { continuation in
                    buffer.addCompletedHandler { continuation.resume(returning: $0.status == .completed) }
                    buffer.commit()
                }
                XCTAssertTrue(ok)
                var pixels = [UInt32](repeating: 0, count: 63)
                pixels.withUnsafeMutableBytes {
                    target.getBytes($0.baseAddress!, bytesPerRow: 36, from: MTLRegionMake2D(0, 0, 9, 7),
                                    mipmapLevel: 0)
                }
                XCTAssertEqual(pixels, sample.layers.isEmpty ? Array(repeating: 0, count: 63) : expected)
            }
        }
    }

    @MainActor func testLinkTintAndPremultipliedLabelSharePageFrame() async throws {
        let device = try XCTUnwrap(MTLCreateSystemDefaultDevice())
        let targetDescriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm,
                                                                         width: 9, height: 7, mipmapped: false)
        targetDescriptor.storageMode = .shared
        targetDescriptor.usage = [.shaderRead, .shaderWrite, .renderTarget]
        let target = try XCTUnwrap(device.makeTexture(descriptor: targetDescriptor))
        let sample = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: 1, height: 1, mipmapped: false)
        sample.storageMode = .shared
        sample.usage = .shaderRead
        let paper = try XCTUnwrap(device.makeTexture(descriptor: sample))
        let glyph = try XCTUnwrap(device.makeTexture(descriptor: sample))
        var black: UInt32 = 0xff000000
        var halfWhite: UInt32 = 0x80808080
        paper.replace(region: MTLRegionMake2D(0, 0, 1, 1), mipmapLevel: 0, withBytes: &black, bytesPerRow: 4)
        glyph.replace(region: MTLRegionMake2D(0, 0, 1, 1), mipmapLevel: 0, withBytes: &halfWhite, bytesPerRow: 4)
        let frame = Frame(layers: [(paper, CGRect(x: 0, y: 0, width: 9, height: 7))])
        let tint = MVGFrameTint(rect: CGRect(x: 2, y: 1, width: 4, height: 4), color: SIMD4(0, 0, 1, 0.5))
        let label = MVGFrameLabel(rect: CGRect(x: 3, y: 2, width: 2, height: 2), texture: glyph)
        for compute in [false, true] {
            let engine = try MVGMetalCompositor(device: device, preferCompute: compute)
            let buffer = try engine.encode(frame, into: target, tints: [tint], labels: [label])
            let ok = await withCheckedContinuation { continuation in
                buffer.addCompletedHandler { continuation.resume(returning: $0.status == .completed) }
                buffer.commit()
            }
            XCTAssertTrue(ok)
            var pixels = [UInt32](repeating: 0, count: 63)
            pixels.withUnsafeMutableBytes {
                target.getBytes($0.baseAddress!, bytesPerRow: 36, from: MTLRegionMake2D(0, 0, 9, 7), mipmapLevel: 0)
            }
            XCTAssertEqual(pixels[0], black)
            XCTAssertEqual(pixels[1 * 9 + 2], 0xff000080)
            XCTAssertEqual(pixels[2 * 9 + 3], 0xff8080c0)
            XCTAssertEqual(pixels[4 * 9 + 6], black)

            // The clipped handle keeps its original center and rounded edge.
            let handle = MVGFrameTint(rect: CGRect(x: -4, y: 0, width: 8, height: 6),
                                      color: SIMD4(0, 1, 0, 1), isEllipse: true)
            let selected = try engine.encode(frame, into: target, tints: [handle])
            let handleRendered = await withCheckedContinuation { continuation in
                selected.addCompletedHandler { continuation.resume(returning: $0.status == .completed) }
                selected.commit()
            }
            XCTAssertTrue(handleRendered)
            pixels.withUnsafeMutableBytes {
                target.getBytes($0.baseAddress!, bytesPerRow: 36, from: MTLRegionMake2D(0, 0, 9, 7), mipmapLevel: 0)
            }
            XCTAssertEqual(pixels[3 * 9], 0xff00ff00)
            XCTAssertEqual(pixels[3], black)
        }
    }

    @MainActor func testInvalidPlacementRejectsEntireFrame() throws {
        let device = try XCTUnwrap(MTLCreateSystemDefaultDevice())
        let compositor = try MVGMetalCompositor(device: device)
        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm,
            width: 9, height: 7, mipmapped: false)
        d.usage = [.shaderRead, .shaderWrite, .renderTarget]
        let target = try XCTUnwrap(device.makeTexture(descriptor: d))
        let source = try XCTUnwrap(device.makeTexture(descriptor: d))
        let valid = CGRect(x: 0, y: 0, width: 9, height: 7)
        for invalid in [(target, valid), (source, CGRect.zero), (source, CGRect(x: CGFloat.nan, y: 0, width: 1, height: 1))] {
            let frame = Frame(layers: [(source, valid), invalid])
            XCTAssertThrowsError(try compositor.encode(frame, into: target))
        }
    }

    func testTextureBudgetCountsViewsOnceAndRollsBackOnOverflow() throws {
        let device = try XCTUnwrap(MTLCreateSystemDefaultDevice())
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm,
            width: 64, height: 64, mipmapped: false)
        descriptor.usage = [.shaderRead, .pixelFormatView]
        let a = try XCTUnwrap(device.makeTexture(descriptor: descriptor))
        let view = try XCTUnwrap(a.makeTextureView(pixelFormat: .bgra8Unorm_srgb))
        let b = try XCTUnwrap(device.makeTexture(descriptor: descriptor))
        let single = a.allocatedSize > 0 ? a.allocatedSize : device.heapTextureSizeAndAlign(descriptor: descriptor).size
        XCTAssertGreaterThan(single, 0)
        var budget = MVGTextureBudget()
        XCTAssertFalse(budget.admit([a, b], limit: single))
        XCTAssertEqual(budget.bytes, 0)
        XCTAssertTrue(budget.admit([a, view, a], limit: single))
        XCTAssertEqual(budget.bytes, single)
        XCTAssertFalse(budget.admit([b], limit: single))
        XCTAssertEqual(budget.bytes, single)
    }

    @MainActor func testManualHost() throws {
        let host = MVGMetalHost(device: try XCTUnwrap(MTLCreateSystemDefaultDevice()), delivery: .manual)
        let layer = try XCTUnwrap(host.layer as? CAMetalLayer)
        XCTAssertFalse(host.isHidden || host.enableSetNeedsDisplay || host.autoResizeDrawable)
        XCTAssertTrue(host.isPaused)
        XCTAssertFalse(layer.isOpaque)
        #if os(macOS)
        XCTAssertFalse(host.framebufferOnly)
        #else
        XCTAssertTrue(host.framebufferOnly)
        #endif
        XCTAssertEqual(layer.maximumDrawableCount, 3)
        XCTAssertEqual(layer.colorspace?.name, CGColorSpace.sRGB)
        #if os(macOS)
        XCTAssertNil(host.hitTest(.zero))
        #else
        XCTAssertFalse(host.isUserInteractionEnabled)
        #endif
    }

    @MainActor func testTransparentHost() throws {
        let host = MVGMetalHost(device: try XCTUnwrap(MTLCreateSystemDefaultDevice()))
        XCTAssertTrue(host.isHidden && host.isPaused && host.enableSetNeedsDisplay)
        XCTAssertFalse(host.autoResizeDrawable)
        XCTAssertEqual(host.colorPixelFormat, .bgra8Unorm)
        #if os(macOS)
        XCTAssertFalse(host.framebufferOnly)
        XCTAssertNil(host.hitTest(.zero))
        #else
        XCTAssertTrue(host.framebufferOnly)
        XCTAssertFalse(host.isOpaque || host.isUserInteractionEnabled)
        #endif
        host.retryWhenVisible()
        XCTAssertFalse(host.awaitingRefresh)
    }
}
