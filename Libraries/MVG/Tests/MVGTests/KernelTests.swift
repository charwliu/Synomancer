import Metal
import XCTest

@_spi(PDFReplay) @testable import MVG

final class KernelTests: XCTestCase {
    func testGlyphCoverageAcrossSIMDStrips() throws {
        let device = try XCTUnwrap(MTLCreateSystemDefaultDevice())
        let queue = try XCTUnwrap(device.makeCommandQueue())
        var pipelines = try Pipelines.pdf(device: device, glyphOnly: true)
        let state = try pipelines.coverageState()
        for width in [32, 33, 40, 64, 65] {
            let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .r8Unorm, width: 100, height: 1, mipmapped: false)
            desc.storageMode = .shared
            desc.usage = .shaderWrite
            let atlas = try XCTUnwrap(device.makeTexture(descriptor: desc))
            var pixels = [UInt8](repeating: 37, count: 100)
            let region = MTLRegionMake2D(0, 0, 100, 1)
            atlas.replace(region: region, mipmapLevel: 0, withBytes: pixels, bytesPerRow: 100)
            // Opposite sides of a trapezoid in consecutive edge batches.
            let left = min(30.5, Float(width) - 3.5)
            let right = Float(width) - 0.25
            var data = [SIMD4<UInt32>](repeating: .zero, count: 35)
            data[0] = SIMD4(1, 0, UInt32(width), 1)
            data[1] = SIMD4(2, 33, 0, 0)
            data[33] = SIMD4(left.bitPattern, 0, (left + 2).bitPattern, Float(1).bitPattern)
            data[34] = SIMD4(right.bitPattern, Float(1).bitPattern, right.bitPattern, 0)
            let command = try XCTUnwrap(queue.makeCommandBuffer())
            let encoder = try XCTUnwrap(command.makeComputeCommandEncoder())
            encoder.setComputePipelineState(state)
            encoder.setBytes(data, length: data.count * MemoryLayout<SIMD4<UInt32>>.stride, index: 0)
            encoder.setTexture(atlas, index: 0)
            encoder.dispatchThreadgroups(.init(width: 1, height: 1, depth: 1),
                                         threadsPerThreadgroup: .init(width: 32, height: 4, depth: 1))
            encoder.endEncoding()
            command.commit()
            command.waitUntilCompleted()
            XCTAssertEqual(command.status, .completed)
            atlas.getBytes(&pixels, bytesPerRow: 100, from: region, mipmapLevel: 0)
            // Integrate the filled height from the left edge to x.
            func area(_ x: Int) -> Float {
                let d = max(0, min(Float(x), right) - left)
                return d < 2 ? d * d / 4 : d - 1
            }
            for i in pixels.indices {
                let expected = (1...width).contains(i) ? UInt8(((area(i) - area(i - 1)) * 255).rounded()) : 37
                XCTAssertEqual(pixels[i], expected, "width \(width), pixel \(i)")
            }
        }
    }

    func testGlyphCoverageBroadcastsDenseSparseAndPartialEdgeBatches() throws {
        let device = try XCTUnwrap(MTLCreateSystemDefaultDevice())
        let queue = try XCTUnwrap(device.makeCommandQueue())
        var pipelines = try Pipelines.pdf(device: device, glyphOnly: true)
        let state = try pipelines.coverageState()
        let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .r8Unorm, width: 72, height: 5, mipmapped: false)
        desc.storageMode = .shared
        desc.usage = .shaderWrite
        let atlas = try XCTUnwrap(device.makeTexture(descriptor: desc))
        let region = MTLRegionMake2D(0, 0, 72, 5)
        for width in [32, 33, 34, 63, 64, 65] {
            // Cross a batch boundary with only lane 31 voting in one
            // group and only lane 0 in the next, including padding lanes.
            let tail = width == 34 || width == 63 ? 95 : 64
            var pixels = [UInt8](repeating: 37, count: 72 * 5)
            atlas.replace(region: region, mipmapLevel: 0, withBytes: pixels, bytesPerRow: 72)
            var data = [SIMD4<UInt32>](repeating: .zero, count: 2 + tail + 2)
            data[0] = SIMD4(1, 0, UInt32(width), 5)
            data[1] = SIMD4(2, UInt32(tail + 2), 0, 0)
            // Sixteen narrow bars occupy all 32 lanes. A final pair in
            // lanes 0 and 31 spans a sparse batch, then two tail edges.
            func bar(_ x: Int, _ first: Int, _ last: Int) {
                data[2 + first] = SIMD4((Float(x) + 0.25).bitPattern, 0, (Float(x) + 0.25).bitPattern, Float(5).bitPattern)
                data[2 + last] = SIMD4(Float(x + 1).bitPattern, Float(5).bitPattern, Float(x + 1).bitPattern, 0)
            }
            for i in 0..<16 { bar(2 * i, 2 * i, 2 * i + 1) }
            if width > 33 { bar(32, 32, 63) }
            bar(width - 1, tail, tail + 1)
            let command = try XCTUnwrap(queue.makeCommandBuffer())
            let encoder = try XCTUnwrap(command.makeComputeCommandEncoder())
            encoder.setComputePipelineState(state)
            encoder.setBytes(data, length: data.count * MemoryLayout<SIMD4<UInt32>>.stride, index: 0)
            encoder.setTexture(atlas, index: 0)
            encoder.dispatchThreadgroups(.init(width: 1, height: 2, depth: 1),
                                         threadsPerThreadgroup: .init(width: 32, height: 4, depth: 1))
            encoder.endEncoding()
            command.commit()
            command.waitUntilCompleted()
            XCTAssertEqual(command.status, .completed)
            atlas.getBytes(&pixels, bytesPerRow: 72, from: region, mipmapLevel: 0)
            for i in pixels.indices {
                let x = i % 72 - 1
                let filled = (x <= 32 && x.isMultiple(of: 2)) || x == width - 1
                let expected: UInt8 = (0..<width).contains(x) ? (filled ? 191 : 0) : 37
                XCTAssertEqual(pixels[i], expected, "width \(width), pixel \(i)")
            }
        }
    }

    func testStartupSharesTextStatesWithoutVectorPromotion() throws {
        let device = try XCTUnwrap(MTLCreateSystemDefaultDevice())
        try MVGRenderer.preparePDFTextPipelines(device: device)
        var first = try Pipelines.pdf(device: device, glyphOnly: true)
        try MVGRenderer.preparePDFTextPipelines(device: device)
        var next = try Pipelines.pdf(device: device, glyphOnly: true)
        XCTAssertTrue(try first.coverageState() === next.coverageState())
        XCTAssertTrue(try first.atlasState(format: .bgra8Unorm) === next.atlasState(format: .bgra8Unorm))
        #if os(macOS)
        XCTAssertTrue(try first.glyphCompute("pdf_mono_tile") === next.glyphCompute("pdf_mono_tile"))
        XCTAssertTrue(try first.pdfPageState() === next.pdfPageState())
        #endif
        XCTAssertFalse(first.hasVectorKernels)
        XCTAssertFalse(next.hasVectorKernels)
    }

    func testFirstVectorPageRetainsAtlasAndAllPipelineGroups() throws {
        let device = try XCTUnwrap(MTLCreateSystemDefaultDevice())
        var pipelines = try Pipelines(device: device, glyphOnly: true)
        let coverage = try pipelines.coverageState()
        XCTAssertFalse(pipelines.hasVectorKernels)
        let names = ["bbox_clear", "binning", "clip_leaf", "clip_reduce", "coarse", "flatten",
                     "path_count", "path_count_setup", "path_tiling", "path_tiling_setup",
                     "draw_reduce", "draw_leaf", "tile_alloc", "backdrop_dyn", "pathtag_reduce",
                     "pathtag_reduce2", "pathtag_scan", "pathtag_scan1", "pathtag_scan_small",
                     "compensated_prefix", "layer_effect", "turbulence_effect"]
        for name in names + CoverageSampling.allCases.map(\.kernel) {
            let state = try pipelines.state(for: name)
            XCTAssertTrue(try pipelines.state(for: name) === state, name)
        }
        XCTAssertTrue(try pipelines.coverageState() === coverage)
        XCTAssertTrue(pipelines.hasVectorKernels)
    }

    func testPDFSharesCompiledStatesWithoutPromotingGlyphOnlyRequests() throws {
        let device = try XCTUnwrap(MTLCreateSystemDefaultDevice())
        var first = try Pipelines.pdf(device: device, glyphOnly: false)
        var second = try Pipelines.pdf(device: device, glyphOnly: false)
        var text = try Pipelines.pdf(device: device, glyphOnly: true)
        XCTAssertTrue(try first.coverageState() === text.coverageState())
        XCTAssertTrue(try first.atlasState(format: .rgba8Unorm) === second.atlasState(format: .rgba8Unorm))
        XCTAssertTrue(try first.state(for: "fine_area") === second.state(for: "fine_area"))
        XCTAssertFalse(text.hasVectorKernels)
    }

    func testComputePipelines() throws {
        let device = try XCTUnwrap(MTLCreateSystemDefaultDevice())
        var pipelines = try Pipelines(device: device)
        for name in ["flatten", "path_tiling"] + CoverageSampling.allCases.map(\.kernel) {
            let first = try pipelines.state(for: name)
            XCTAssertTrue(try pipelines.state(for: name) === first)
        }
    }
}
