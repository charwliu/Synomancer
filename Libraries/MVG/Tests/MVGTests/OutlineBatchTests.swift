import Foundation
import GraphicsCore
import XCTest
@testable import MVG

final class OutlineBatchTests: XCTestCase {
    func testParallelCoverageOrderAndBudget() throws {
        let path = try RecordedPath([.move(.init(1, 2)), .line(.init(4, 10)),
                                     .line(.init(9, 3)), .close])
        let jobs = (0..<OutlineBatch.limit).map { i in
            OutlineBatch.Job(path: path, box: .init(x: 0, y: 0, width: 16, height: 16),
                             local: .init(a: 1, b: 0, c: 0, d: 1,
                                          tx: Double(i % 4) / 4, ty: Double(i / 4 % 4)))
        }
        let area = jobs.count * 256
        let tight = try ResourcePool(.init(cpuBytes: area, gpuBytes: 1024, inFlight: 1))
        XCTAssertNil(try OutlineBatch.render(jobs, area: area, pool: tight))
        XCTAssertEqual(tight.snapshot.cpuBytes, 0)
        let pool = try ResourcePool(.init(cpuBytes: 1 << 20, gpuBytes: 1024, inFlight: 1))
        XCTAssertNil(try OutlineBatch.render([jobs[0]], area: 256, pool: pool))
        guard ProcessInfo.processInfo.activeProcessorCount > 1 else { throw XCTSkip("Requires two CPUs") }
        do {
            let batch = try XCTUnwrap(OutlineBatch.render(jobs, area: area, pool: pool))
            XCTAssertGreaterThanOrEqual(pool.snapshot.cpuBytes, area)
            XCTAssertEqual(batch.stamps.count, jobs.count)
            for (job, stamp) in zip(jobs, batch.stamps) {
                XCTAssertEqual(stamp.pixels, try job.render().pixels)
                XCTAssertTrue(stamp.pixels.contains { $0 > 0 })
            }
            withExtendedLifetime(batch.lease) {}
        }
        XCTAssertEqual(pool.snapshot.cpuBytes, 0)
    }

    func testUnevenOutlineChunksPreservePlacementOrder() throws {
        guard ProcessInfo.processInfo.activeProcessorCount > 1 else { throw XCTSkip("Requires two CPUs") }
        let pool = try ResourcePool(.init(cpuBytes: 4 << 20, gpuBytes: 1024, inFlight: 1))
        let contour: [PathElement2D] = [.move(.init(1, 1)), .quad(.init(7, 15), .init(13, 1)), .close]
        let simple = try RecordedPath(contour)
        let complex = try RecordedPath(Array(repeating: contour, count: 24).flatMap { $0 })
        // Cluster expensive outlines at the start. Neither the chunk count nor
        // the worker count divides this batch evenly.
        var jobs = [OutlineBatch.Job]()
        for i in 0..<251 {
            let box = Rect2D(x: Double(i % 5) - 4, y: 0, width: 20, height: 20)
            let x = Double(i % 4) / 4
            let y = Double(i / 4 % 4) / 4
            jobs.append(.init(path: i < 37 ? complex : simple, box: box,
                              local: .init(a: 1, b: 0, c: 0, d: 1, tx: x, ty: y)))
        }
        do {
            let result = try XCTUnwrap(OutlineBatch.render(jobs, area: jobs.count * 400, pool: pool))
            XCTAssertEqual(result.stamps.count, jobs.count)
            for (job, stamp) in zip(jobs, result.stamps) {
                XCTAssertEqual(job.box, stamp.box)
                XCTAssertEqual(try job.render().pixels, stamp.pixels)
            }
        }
        XCTAssertEqual(pool.snapshot.cpuBytes, 0)
    }

    func testPhaseCoverageSharesOnlyMatchingOutlines() throws {
        let pool = try ResourcePool(.init(cpuBytes: 4 << 20, gpuBytes: 1024, inFlight: 1))
        let path = try RecordedPath([.move(.init(-2, 0)), .quad(.init(3, 13), .init(8, 0)),
                                     .line(.init(4, 2)), .close])
        let font = FontID(scope: .zero, instance: .init(1, 2))
        let domain = UUID()
        func key(_ id: UUID, _ glyph: UInt32, _ x: Double, _ y: Double) -> StampKey {
            StampKey(domain: id, glyph: .init(font: font, glyph: glyph), linear: .init(1, 0, 0, 1),
                     phase: .init(x, y), raster: .quarterPixelAtlas, aa: .grayscale)
        }
        do {
            var batch = OutlineBatch()
            let limited = try ResourcePool(.init(cpuBytes: 512, gpuBytes: 1024, inFlight: 1))
            XCTAssertNil(batch.shape(for: key(domain, 1, 0, 0), path: path, pool: limited))
            XCTAssertEqual(limited.snapshot.cpuBytes, 0)
            let first = try XCTUnwrap(batch.shape(for: key(domain, 1, 0, 0), path: path, pool: pool))
            var jobs = [OutlineBatch.Job]()
            for i in 0..<64 {
                let x = Double(i % 4) / 4, y = Double(i / 4 % 4) / 4
                let shape = batch.shape(for: key(domain, 1, x, y), path: path, pool: pool)
                XCTAssertTrue(first === shape)
                let box = Rect2D(x: -4, y: -2, width: i.isMultiple(of: 2) ? 16 : 24, height: i % 3 == 0 ? 18 : 21)
                jobs.append(.init(path: path, box: box,
                                  local: .init(a: 1, b: 0, c: 0, d: 1, tx: x, ty: y), shape: shape))
            }
            let area = jobs.reduce(0) { $0 + Int($1.box.width * $1.box.height) }
            guard ProcessInfo.processInfo.activeProcessorCount > 1 else { throw XCTSkip("Requires two CPUs") }
            let result = try XCTUnwrap(OutlineBatch.render(jobs, area: area, pool: pool))
            XCTAssertEqual(result.stamps.count, jobs.count)
            XCTAssertNotEqual(result.stamps[0].pixels, result.stamps[12].pixels)
            for (job, stamp) in zip(jobs, result.stamps) {
                XCTAssertEqual(try job.render().pixels, stamp.pixels)
            }
            XCTAssertFalse(first === batch.shape(for: key(domain, 2, 0, 0), path: path, pool: pool))
            XCTAssertFalse(first === batch.shape(for: key(UUID(), 1, 0, 0), path: path, pool: pool))
        }
        XCTAssertEqual(pool.snapshot.cpuBytes, 0)
    }
}
