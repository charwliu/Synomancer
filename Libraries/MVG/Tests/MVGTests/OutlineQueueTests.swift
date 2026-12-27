import Metal
import XCTest
@_spi(EBook) @testable import MVG

final class OutlineQueueTests: XCTestCase, @unchecked Sendable {
    func testQueueStartOnceAndReturnBudget() async throws {
        let device = try XCTUnwrap(MTLCreateSystemDefaultDevice())
        let renderer = try MVGRenderer(device: device)
        let pool = renderer.backend.pool
        let trace = MVGFrameTrace()
        MVGFrameTrace.$current.withValue(trace) {
            renderer.startOutlineQueue()
            renderer.startOutlineQueue()
        }
        XCTAssertEqual(trace.queueStarts, 1)
        XCTAssertEqual(trace.counters.submissions, 0)
        XCTAssertGreaterThan(pool.snapshot.peakGPUBytes, 0)
        // Requesting the full budget synchronizes with the temporary pass
        // without sleeping or retaining its command buffer.
        try await pool.acquire(pool.budget.gpuBytes, priority: .visible)
        pool.finish(pool.budget.gpuBytes, submitted: false)
        XCTAssertEqual(pool.snapshot.gpuBytes, 0)
        XCTAssertEqual(pool.snapshot.inFlight, 0)
        await renderer.trim()
        MVGFrameTrace.$current.withValue(trace) { renderer.startOutlineQueue() }
        XCTAssertEqual(trace.queueStarts, 1)
    }

    func testQueueStartSkipsRestrictedBudgetsAndCancellation() async throws {
        let device = try XCTUnwrap(MTLCreateSystemDefaultDevice())
        for (bytes, slots) in [(1, 3), (1 << 20, 1)] {
            let budget = try MVGBudget(cpuBytes: 1 << 20, gpuBytes: bytes, inFlight: slots)
            let renderer = try MVGRenderer(device: device, budget: budget)
            renderer.startOutlineQueue()
            XCTAssertEqual(renderer.backend.pool.snapshot.peakGPUBytes, 0)
            XCTAssertEqual(renderer.backend.pool.snapshot.inFlight, 0)
        }
        let renderer = try MVGRenderer(device: device)
        await Task {
            withUnsafeCurrentTask { $0?.cancel() }
            renderer.startOutlineQueue()
        }.value
        XCTAssertEqual(renderer.backend.pool.snapshot.peakGPUBytes, 0)
    }
}
