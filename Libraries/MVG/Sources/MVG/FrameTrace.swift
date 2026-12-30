import Dispatch
import os

/// Opt-in diagnostics for one sequential render. GPU and detail intervals
/// overlap wall stages and must not be added to the frame elapsed time.
@_spi(PDFReplay) @_spi(EBook) public final class MVGFrameTrace: Sendable {
    @TaskLocal public static var current: MVGFrameTrace?
    public enum Stage: String, CaseIterable, Sendable {
        case dispatch, record, compile, prepare, allocation, admission, resources, encode, wait, pixels, readback, image
        case gpu, glyphs, packing, warm, upload
        case commitCPU, submitToGPU, gpuToCallback, resume
    }

    /// System uptime in seconds, comparable with MTLDrawable.presentedTime.
    /// Only a single, internally timed submission describes one GPU interval.
    package struct SubmissionTiming: Sendable {
        package let commit, start, end, callback: Double
        package enum Phase: String, Sendable { case before, crossing, after }

        package func phase(at presentation: Double) -> Phase? {
            guard presentation.isFinite, presentation > 0 else { return nil }
            if end <= presentation { return .before }
            return start >= presentation ? .after : .crossing
        }
    }

    package var singleSubmission: SubmissionTiming? {
        state.withLock { $0.submissions == 1 ? $0.timing : nil }
    }

    // Separate completion on the document actor from scheduling the caller.
    // A group of tiles has no unique ticket-to-viewport interval.
    package var viewportReturn: (ticket: Double, ready: Double)? {
        state.withLock {
            guard $0.submissions == 1, let ticket = $0.ticket, let ready = $0.ready else { return nil }
            return (ticket, ready)
        }
    }

    package func ticketReturned() {
        state.withLock {
            guard $0.submissions == 1, $0.timing != nil else { return }
            $0.ticket = Double(DispatchTime.now().uptimeNanoseconds) / 1e9
        }
    }

    package func viewportReady() {
        state.withLock {
            guard $0.submissions == 1, $0.ticket != nil, $0.ready == nil else { return }
            $0.ready = Double(DispatchTime.now().uptimeNanoseconds) / 1e9
        }
    }

    private struct State {
        var timing: SubmissionTiming?
        var ticket, ready: Double?
        var twoStripCount = 0
        var rasterized = 0
        var direct = 0
        var queueStarts = 0
        var commitTime: Double?
        var callbackTime: Double?
        var overflowMasks = [UInt32]()
        var retryGPU = 0.0
        var last = DispatchTime.now().uptimeNanoseconds
        var milliseconds = [Stage: Double]()
        var positioned = 0, buffered = 0, boundsQueries = 0
        var hits = 0, misses = 0, atlasBytes = 0, submissions = 0
        var compiled = 0, reusedPlans = 0, prepared = 0, reusedGroups = 0
    }
    private let state = OSAllocatedUnfairLock(initialState: State())
    public init() {}

    public func mark(_ stage: Stage) {
        state.withLock {
            let now = DispatchTime.now().uptimeNanoseconds
            $0.milliseconds[stage, default: 0] += Double(now - $0.last) / 1e6
            if stage == .wait, let callback = $0.callbackTime {
                $0.milliseconds[.resume, default: 0] += max(0, Double(now) / 1e9 - callback) * 1000
                $0.callbackTime = nil
            }
            $0.last = now
        }
    }

    static func measure<T>(_ stage: Stage, _ body: () throws -> T) rethrows -> T {
        guard let trace = current else { return try body() }
        let start = DispatchTime.now().uptimeNanoseconds
        defer {
            let ms = Double(DispatchTime.now().uptimeNanoseconds - start) / 1e6
            trace.state.withLock { $0.milliseconds[stage, default: 0] += ms }
        }
        return try body()
    }

    // MTLCommandBuffer timestamps use the system uptime clock. Only internal
    // submissions have a known commit boundary. commitCPU overlaps submitToGPU.
    func committing() {
        state.withLock { $0.commitTime = Double(DispatchTime.now().uptimeNanoseconds) / 1e9 }
    }

    func completed(start: Double, end: Double, callback: Double, overflow: UInt32) {
        state.withLock {
            $0.submissions += 1
            if let commit = $0.commitTime {
                $0.commitTime = nil
                $0.callbackTime = callback
                if start >= commit, end > start, end <= callback {
                    if $0.submissions == 1 && callback.isFinite {
                        $0.timing = SubmissionTiming(commit: commit, start: start, end: end, callback: callback)
                    }
                    $0.milliseconds[.submitToGPU, default: 0] += (start - commit) * 1000
                    $0.milliseconds[.gpuToCallback, default: 0] += (callback - end) * 1000
                }
            }
            if overflow != 0 { $0.overflowMasks.append(overflow) }
            if start > 0 && end > start {
                let elapsed = (end - start) * 1000
                $0.milliseconds[.gpu, default: 0] += elapsed
                if overflow != 0 { $0.retryGPU += elapsed }
            }
        }
    }

    /// Number of freshly rasterized glyphs spanning two 32-column strips.
    public var twoStripGlyphs: Int { state.withLock { $0.twoStripCount } }
    func twoStrips(_ count: Int) { state.withLock { $0.twoStripCount += count } }

    public var computedGlyphs: Int { state.withLock { $0.rasterized } }
    func rasterized(_ count: Int) { state.withLock { $0.rasterized += count } }

    func atlas(hits: Int, misses: Int, bytes: Int) {
        state.withLock {
            $0.hits += hits
            $0.misses += misses
            $0.atlasBytes += bytes
        }
    }

    func instances(positioned: Int = 0, buffered: Int = 0, queries: Int = 0) {
        state.withLock {
            $0.positioned += positioned
            $0.buffered += buffered
            $0.boundsQueries += queries
        }
    }

    public var instanceCounters: (positioned: Int, buffered: Int, boundsQueries: Int) {
        state.withLock { ($0.positioned, $0.buffered, $0.boundsQueries) }
    }

    func reuse(compiled: Int = 0, plans: Int = 0, prepared: Int = 0, groups: Int = 0) {
        state.withLock {
            $0.compiled += compiled
            $0.reusedPlans += plans
            $0.prepared += prepared
            $0.reusedGroups += groups
        }
    }

    public var reuseCounters: (compiled: Int, plans: Int, prepared: Int, groups: Int) {
        state.withLock { ($0.compiled, $0.reusedPlans, $0.prepared, $0.reusedGroups) }
    }

    // Queue initialization is independent of page submissions and retries.
    func queueStarted() { state.withLock { $0.queueStarts += 1 } }
    public var queueStarts: Int { state.withLock { $0.queueStarts } }

    func directDraws(_ count: Int) { state.withLock { $0.direct = count } }
    public var directGlyphBatches: Int { state.withLock { $0.direct } }

    public var overflows: [UInt32] { state.withLock { $0.overflowMasks } }
    public var discardedGPUTimeMS: Double { state.withLock { $0.retryGPU } }
    public var milliseconds: [Stage: Double] { state.withLock { $0.milliseconds } }
    public var counters: (hits: Int, misses: Int, atlasBytes: Int, submissions: Int) {
        state.withLock { ($0.hits, $0.misses, $0.atlasBytes, $0.submissions) }
    }
}
