import Metal
import XCTest
@_spi(EBook) @testable import MVG

final class OutlineQueueTests: XCTestCase, @unchecked Sendable {
    func testViewportReturnRequiresOneTimedSubmission() throws {
        let trace = MVGFrameTrace()
        trace.ticketReturned()
        trace.viewportReady()
        XCTAssertNil(trace.viewportReturn)
        trace.committing()
        let start = Double(DispatchTime.now().uptimeNanoseconds) / 1e9
        trace.completed(start: start, end: start.nextUp, callback: start.nextUp, overflow: 0)
        trace.viewportReady()
        XCTAssertNil(trace.viewportReturn)
        trace.ticketReturned()
        XCTAssertNil(trace.viewportReturn)
        trace.viewportReady()
        let result = try XCTUnwrap(trace.viewportReturn)
        XCTAssertGreaterThanOrEqual(result.ticket, start.nextUp)
        XCTAssertGreaterThanOrEqual(result.ready, result.ticket)
        trace.completed(start: start, end: start.nextUp, callback: start.nextUp, overflow: 0)
        XCTAssertNil(trace.viewportReturn)
    }

    func testSingleSubmissionAcrossDrawablePresentation() throws {
        let trace = MVGFrameTrace()
        XCTAssertNil(trace.singleSubmission)
        trace.committing()
        let start = Double(DispatchTime.now().uptimeNanoseconds) / 1e9 + 1
        trace.completed(start: start, end: start + 2, callback: start + 3, overflow: 0)
        let interval = try XCTUnwrap(trace.singleSubmission)
        XCTAssertEqual(interval.phase(at: start), .after)
        XCTAssertEqual(interval.phase(at: start + 1), .crossing)
        XCTAssertEqual(interval.phase(at: start + 2), .before)
        XCTAssertNil(interval.phase(at: 0))
        XCTAssertNil(interval.phase(at: .nan))
        trace.completed(start: start + 4, end: start + 5, callback: start + 6, overflow: 0)
        XCTAssertNil(trace.singleSubmission)

        let invalid = MVGFrameTrace()
        invalid.committing()
        invalid.completed(start: start, end: start + 2, callback: start + 1, overflow: 0)
        XCTAssertNil(invalid.singleSubmission)
    }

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
