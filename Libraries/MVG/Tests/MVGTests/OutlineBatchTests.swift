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
}
