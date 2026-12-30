import XCTest
@_spi(Reader) import MVGPresentation

final class FrameSchedulerTests: XCTestCase {
    func testDetachKeepsLateCallbacksOutOfTheNewWindow() {
        var scheduler = MVGFrameScheduler()
        let old = scheduler.begin(previewGeneration: 1)
        scheduler.detach()
        XCTAssertTrue(scheduler.allows(generation: 2, preview: false, drawableCount: 2))
        let current = scheduler.begin(previewGeneration: nil)
        XCTAssertNotEqual(current, old)
        XCTAssertEqual(scheduler.retire(old, presentedTime: 0), .duplicate)
        XCTAssertEqual(scheduler.retire(old, presentedTime: nil), .duplicate)
        XCTAssertTrue(scheduler.busy)
        XCTAssertEqual(scheduler.retire(current, presentedTime: 2), .displayed(2))
    }

    func testDrawableCapacityAndSameGenerationFinal() {
        var queue = MVGFrameScheduler()
        XCTAssertFalse(queue.allows(generation: 1, preview: true, drawableCount: 1))
        XCTAssertTrue(queue.allows(generation: 1, preview: true, drawableCount: 2))
        let preview = queue.begin(previewGeneration: 1)
        XCTAssertFalse(queue.allows(generation: 1, preview: false, drawableCount: 2, stream: true))
        XCTAssertFalse(queue.allows(generation: 2, preview: false, drawableCount: 3))
        XCTAssertTrue(queue.allows(generation: 1, preview: false, drawableCount: 3))
        let final = queue.begin(previewGeneration: nil)
        XCTAssertFalse(queue.allows(generation: 2, preview: true, drawableCount: 3, stream: true))
        XCTAssertEqual(queue.retire(final, presentedTime: 7), .displayed(7))
        XCTAssertFalse(queue.allows(generation: 2, preview: true, drawableCount: 3, stream: true))
        XCTAssertEqual(queue.retire(preview, presentedTime: 0), .superseded)
        XCTAssertFalse(queue.busy)
    }

    func testErrorAndMissRetireExactlyOnce() {
        for errorFirst in [true, false] {
            var queue = MVGFrameScheduler()
            let id = queue.begin(previewGeneration: nil)
            XCTAssertEqual(queue.retire(id, presentedTime: errorFirst ? nil : 0), .retry)
            let retry = queue.begin(previewGeneration: nil)
            XCTAssertEqual(queue.retire(id, presentedTime: errorFirst ? 0 : nil), .duplicate)
            XCTAssertTrue(queue.busy)
            XCTAssertEqual(queue.retire(retry, presentedTime: 1), .displayed(1))
            XCTAssertFalse(queue.busy)
        }
    }

    func testRecoveryOnlyOverlapsCoveredMotion() {
        var queue = MVGFrameScheduler()
        let initial = queue.begin(previewGeneration: nil, time: 0)
        XCTAssertEqual(queue.retire(initial, presentedTime: 0.1), .displayed(0.1))
        let resumed = queue.begin(previewGeneration: nil, time: 1, continuous: true, recoveryDelay: 0.02)
        XCTAssertFalse(queue.allows(generation: 3, preview: false, drawableCount: 3, stream: true))
        XCTAssertFalse(queue.allows(generation: 3, preview: false, drawableCount: 3, stream: true, coveredTime: 1.01))
        XCTAssertTrue(queue.allows(generation: 3, preview: false, drawableCount: 3, stream: true, coveredTime: 1.03))
        let next = queue.begin(previewGeneration: nil, time: 1.03, continuous: true)
        XCTAssertEqual(queue.retire(resumed, presentedTime: nil), .superseded)
        XCTAssertTrue(queue.allows(generation: 4, preview: true, drawableCount: 3, stream: true))
        XCTAssertEqual(queue.retire(next, presentedTime: 0), .retry)
    }
}

extension FrameSchedulerTests {
    func testStreamingFinalAfterDrawableReturn() {
        for newestFirst in [false, true] {
            var queue = MVGFrameScheduler()
            let first = queue.begin(previewGeneration: nil)
            let second = queue.begin(previewGeneration: nil)
            XCTAssertFalse(queue.allows(generation: 3, preview: false, drawableCount: 3, stream: true))
            _ = queue.retire(newestFirst ? second : first, presentedTime: 1)
            XCTAssertEqual(queue.allows(generation: 3, preview: false, drawableCount: 3, stream: true),
                           !newestFirst)
            XCTAssertFalse(queue.allows(generation: 3, preview: false, drawableCount: 2, stream: true))
            _ = queue.retire(newestFirst ? first : second, presentedTime: 2)
            XCTAssertTrue(queue.allows(generation: 3, preview: false, drawableCount: 3, stream: true))
        }
    }
}
