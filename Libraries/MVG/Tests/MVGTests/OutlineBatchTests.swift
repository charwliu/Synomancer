import Foundation
import GraphicsCore
import Metal
import XCTest
@testable import MVG

final class OutlineBatchTests: XCTestCase {
    func testPartialAtlasUploadPreservesResidentSlotAndPadding() throws {
        let device = try XCTUnwrap(MTLCreateSystemDefaultDevice())
        let queue = try XCTUnwrap(device.makeCommandQueue())
        let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .r8Unorm, width: 18, height: 12, mipmapped: false)
        desc.storageMode = .shared
        desc.usage = .shaderWrite
        let atlas = try XCTUnwrap(device.makeTexture(descriptor: desc))
        let region = MTLRegionMake2D(0, 0, 18, 12)
        var pixels = [UInt8](repeating: 37, count: 18 * 12)
        atlas.replace(region: region, mipmapLevel: 0, withBytes: pixels, bytesPerRow: 18)
        func bar(_ left: Float, _ height: Int) -> Stamp {
            Stamp(box: .init(x: 0, y: 0, width: 4, height: Double(height)), pixels: [], color: false,
                  edges: [.init(left, 0, left, Float(height)), .init(3, Float(height), 3, 0)])
        }
        // The diagonal crosses a different column in the last unpaired row.
        let wedge = Stamp(box: .init(x: 0, y: 0, width: 4, height: 3), pixels: [], color: false,
                          edges: [.init(0.75, 0, 0.75, 3), .init(1.5, 3, 3, 0)])
        let page = AtlasPage(id: UUID(), generation: 0, width: 18, height: 12,
                             stamps: [bar(0.25, 9), bar(0, 9), bar(1.75, 3), wedge], indices: [], instances: [],
                             bounds: .init(x: 0, y: 0, width: 18, height: 12), color: false)
        // Upload in reverse order, skipping a resident slot. The last
        // band has only one valid row in the taller glyph.
        let binding = AtlasBinding(texture: atlas, positions: [.init(1, 1), .init(6, 1), .init(11, 2), .init(11, 7)],
                                   owner: nil, jobs: [3, 2, 0])
        XCTAssertEqual(page.computeLength, 4 * 32 + 8 * 16)
        let batch = try GlyphCompute(device: device, page: page, binding: binding)
        XCTAssertEqual(batch.buffer.length, 3 * 32 + 6 * 16)
        let command = try XCTUnwrap(queue.makeCommandBuffer())
        let encoder = try XCTUnwrap(command.makeComputeCommandEncoder())
        var pipelines = try Pipelines(device: device, glyphOnly: true)
        encoder.setComputePipelineState(try pipelines.coverageState())
        batch.encode(encoder)
        encoder.endEncoding()
        command.commit()
        command.waitUntilCompleted()
        XCTAssertEqual(command.status, .completed)
        atlas.getBytes(&pixels, bytesPerRow: 18, from: region, mipmapLevel: 0)
        var expected = [UInt8](repeating: 37, count: 18 * 12)
        for y in 1...9 { expected.replaceSubrange((18 * y + 1)...(18 * y + 4), with: [191, 255, 255, 0]) }
        for y in 2...4 { expected.replaceSubrange((18 * y + 11)...(18 * y + 14), with: [0, 64, 255, 0]) }
        expected.replaceSubrange((18 * 7 + 11)...(18 * 7 + 14), with: [64, 255, 191, 0])
        expected.replaceSubrange((18 * 8 + 11)...(18 * 8 + 14), with: [64, 255, 64, 0])
        expected.replaceSubrange((18 * 9 + 11)...(18 * 9 + 14), with: [64, 191, 0, 0])
        XCTAssertEqual(pixels, expected)
    }

    func testFractionalCoverageAndHoleInTransientAtlas() throws {
        let device = try XCTUnwrap(MTLCreateSystemDefaultDevice())
        let queue = try XCTUnwrap(device.makeCommandQueue())
        let command = try XCTUnwrap(queue.makeCommandBuffer())
        let box = Rect2D(x: 0, y: 0, width: 40, height: 12)
        let path = try RecordedPath([
            .move(.init(1, 1)), .line(.init(38, 1)), .line(.init(38, 10)), .line(.init(1, 10)),
            .move(.init(3, 3)), .line(.init(3, 7)), .line(.init(7, 7)), .line(.init(7, 3)), .close,
            // Opposite vertical edges cross just half a scanline.
            .move(.init(12.125, 4.25)), .line(.init(12.125, 4.75)),
            .line(.init(14.125, 4.75)), .line(.init(14.125, 4.25)), .close,
            // The sloping side ends exactly at the SIMD strip boundary before translation.
            .move(.init(30, 4)), .line(.init(30, 5)), .line(.init(32, 5)), .line(.init(31.5, 4)), .close
        ])
        let stamps = try (0..<4).map {
            try Stamp.vector(path, box: box, local: .init(translationX: Double($0) / 4, y: 0))
        }
        let page = AtlasPage(id: UUID(), generation: 0, width: 80, height: 24, stamps: stamps,
                             indices: [], instances: [], bounds: box, color: false)
        let texture = try XCTUnwrap(device.makeTexture(descriptor: Surface(width: 80, height: 24,
                                                                          coverageOnly: true).descriptor))
        let binding = try AtlasBinding.transient(page, texture: texture)
        let batch = try GlyphCompute(device: device, page: page, binding: binding)
        var pipelines = try Pipelines(device: device, glyphOnly: true)
        let encoder = try XCTUnwrap(command.makeComputeCommandEncoder())
        encoder.setComputePipelineState(try pipelines.coverageState())
        batch.encode(encoder)
        encoder.endEncoding()
        command.commit()
        command.waitUntilCompleted()
        XCTAssertEqual(command.status, .completed)
        var values = [UInt8](repeating: 42, count: 80 * 24)
        texture.getBytes(&values, bytesPerRow: 80, from: MTLRegionMake2D(0, 0, 80, 24), mipmapLevel: 0)
        for i in 0..<4 {
            let start = (i / 2) * 12 * 80 + (i % 2) * 40 + 4 * 80
            XCTAssertEqual(values[start], 0)
            XCTAssertEqual(Int(values[start + 1]), 255 - 64 * i, accuracy: 1)
            XCTAssertEqual(values[start + 4], 0)
            // Remaining coverage is 1 - 1/2 times the horizontal overlap.
            XCTAssertEqual(Int(values[start + 12]), [143, 175, 207, 239][i])
            XCTAssertEqual(values[start + 13], 128)
            XCTAssertEqual(Int(values[start + 14]), [239, 207, 175, 143][i])
            // Subtract the hole by integrating its linear edge over row 4.
            // At 1/4 px translation each strip contains a triangle of area 1/16.
            XCTAssertEqual(Int(values[start + 31]), [64, 16, 0, 0][i])
            XCTAssertEqual(Int(values[start + 32]), [255, 239, 191, 128][i])
            XCTAssertEqual(values[start + 35], 255)
            XCTAssertEqual(Int(values[start + 38]), 64 * i, accuracy: 1)
        }
    }

    func testAxisAlignedGlyphValidation() throws {
        let flipped = Affine2D(a: 12, b: 0, c: 0, d: -12, tx: 3.5, ty: 24)
        XCTAssertEqual(try flipped.checkedGlyphPlacement(), flipped)
        let small = Affine2D(scaleX: 1e-14, y: 2)
        XCTAssertEqual(try small.checkedGlyphPlacement(), small)
        XCTAssertThrowsError(try Affine2D(scaleX: 0, y: 2).checkedGlyphPlacement())
        XCTAssertThrowsError(try Affine2D(translationX: .infinity, y: 2).checkedGlyphPlacement())
        XCTAssertThrowsError(try Affine2D(a: 1, b: 2, c: 2, d: 4, tx: 0, ty: 0).checkedGlyphPlacement())
    }

    func testPageLocalBatchesPreserveSlotOrderAndErrors() throws {
        let path = try RecordedPath([.move(.init(1, 1)), .cubic(.init(2, 8), .init(3, 4), .init(7, 1)), .close])
        let box = Rect2D(x: 0, y: 0, width: 10, height: 10)
        var jobs = (0..<131).map {
            AtlasOutline(path: path, box: box, local: .init(translationX: Double($0) / 131, y: 0))
        }
        var stamps = jobs.map { Stamp(box: $0.box, pixels: [], color: false) }
        try AtlasOutline.expand(jobs, into: &stamps)
        XCTAssertEqual(Set(stamps.map { $0.id }).count, jobs.count)
        for (job, stamp) in zip(jobs, stamps) {
            XCTAssertEqual(stamp.edges, try Stamp.vector(path, box: box, local: job.local).edges)
        }
        jobs[74] = AtlasOutline(path: path, box: .init(x: 0, y: 0, width: 1025, height: 10), local: .identity)
        XCTAssertThrowsError(try AtlasOutline.expand(jobs, into: &stamps))
    }

    func testCurveSubdivisionAndLimits() throws {
        let outline = try RecordedPath([.move(.init(1, 1)), .quad(.init(2, 8), .init(6, 1)),
                                        .cubic(.init(4, 2), .init(3, 4), .init(1, 1)), .close])
        let stamp = try Stamp.vector(outline, box: .init(x: 0, y: 0, width: 10, height: 10), local: .identity)
        XCTAssertGreaterThan(stamp.edges.count, 8)
        XCTAssertTrue(stamp.pixels.isEmpty)
        XCTAssertGreaterThanOrEqual(stamp.storageBytes, stamp.edges.count * 16)
        XCTAssertThrowsError(try Stamp.vector(outline, box: .init(x: 0, y: 0, width: 1025, height: 10),
                                              local: .identity))
    }
}
