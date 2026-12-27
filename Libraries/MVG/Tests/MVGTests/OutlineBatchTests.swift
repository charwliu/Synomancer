import Foundation
import GraphicsCore
import Metal
import XCTest
@testable import MVG

final class OutlineBatchTests: XCTestCase {
    func testFractionalCoverageAndHoleInTransientAtlas() throws {
        let device = try XCTUnwrap(MTLCreateSystemDefaultDevice())
        let queue = try XCTUnwrap(device.makeCommandQueue())
        let command = try XCTUnwrap(queue.makeCommandBuffer())
        let box = Rect2D(x: 0, y: 0, width: 40, height: 12)
        let path = try RecordedPath([
            .move(.init(1, 1)), .line(.init(38, 1)), .line(.init(38, 10)), .line(.init(1, 10)),
            .move(.init(3, 3)), .line(.init(3, 7)), .line(.init(7, 7)), .line(.init(7, 3)), .close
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
