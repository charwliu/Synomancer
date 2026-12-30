import Foundation
import Metal
import ObjectiveC

/// Metal owns this attachment, not the ticket. Dropping an uncommitted
/// buffer must release its reservation even when the caller keeps a ticket.
private final class Attachment: @unchecked Sendable {
    let record: Submission
    init(_ record: Submission) { self.record = record }
    deinit { record.dropped() }
}

final class Submission: @unchecked Sendable {
    nonisolated(unsafe) private static var key: UInt8 = 0
    private weak var buffer: (any MTLCommandBuffer)?
    private let lock = NSLock()
    let pool: ResourcePool
    private var work = [MetalWork]()
    private var state = SubmissionState.encoded
    private var failure: MVGError?
    private var waiters = [UUID: CheckedContinuation<Void, Error>]()

    private init(_ command: any MTLCommandBuffer, pool: ResourcePool) {
        self.pool = pool
        buffer = command
    }

    static func existing(_ command: any MTLCommandBuffer) -> Submission? {
        (objc_getAssociatedObject(command, &key) as? Attachment)?.record
    }

    static func attach(_ command: any MTLCommandBuffer, pool: ResourcePool) -> Submission {
        let record = Submission(command, pool: pool)
        objc_setAssociatedObject(command, &key, Attachment(record), .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        command.addScheduledHandler { scheduled in
            if scheduled.status.rawValue >= MTLCommandBufferStatus.committed.rawValue { record.submitted() }
        }
        let trace = MVGFrameTrace.current
        command.addCompletedHandler { completed in
            // Capture entry before taking the submission lock or publishing glyphs.
            let callback = trace == nil ? 0 : Double(DispatchTime.now().uptimeNanoseconds) / 1e9
            // Some Metal drivers invoke callbacks while disposing an uncommitted buffer.
            if completed.status == .notEnqueued { record.dropped() }
            else { record.complete(completed, trace: trace, callback: callback) }
        }
        return record
    }

    func check(_ target: any MTLTexture, pool: ResourcePool) throws {
        try lock.withLock {
            guard self.pool === pool, state == .encoded else { throw MVGError.invalidSubmission }
            // Views can refer to the same pixels even when their objects differ.
            func backing(_ texture: any MTLTexture) -> ObjectIdentifier {
                var root = texture
                while let parent = root.parent { root = parent }
                if let buffer = root.buffer { return ObjectIdentifier(buffer) }
                return ObjectIdentifier(root)
            }
            let storage = backing(target)
            guard !work.contains(where: { backing($0.output) == storage }) else { throw MVGError.invalidTarget }
        }
    }

    func append(_ item: MetalWork) { lock.withLock { work.append(item) } }

    private func observe() {
        if state == .encoded, let buffer, buffer.status.rawValue >= MTLCommandBufferStatus.committed.rawValue {
            markSubmitted()
        }
    }

    private func markSubmitted() {
        guard state == .encoded else { return }
        state = .submitted
        pool.submitted(work.reduce(0) { $0 + $1.temporary }, count: work.count)
    }

    func submitted() { lock.withLock { markSubmitted() } }

    private func finish(_ result: SubmissionState, error: MVGError?) {
        let committed = state == .submitted
        guard state == .encoded || committed else { return }
        state = result
        failure = error
        let count = work.count
        let bytes = work.reduce(0) { $0 + $1.temporary }
        work.removeAll()
        pool.finish(bytes, submitted: committed, count: count)
        for waiter in waiters.values {
            if let error { waiter.resume(throwing: error) } else { waiter.resume() }
        }
        waiters.removeAll()
    }

    private func complete(_ command: any MTLCommandBuffer, trace: MVGFrameTrace?, callback: Double) {
        let success = command.status == .completed
        lock.withLock {
            guard state == .encoded || state == .submitted else { return }
            markSubmitted()
            let failed = success ? work.reduce(UInt32(0)) { $0 | $1.overflowMask } : 0
            if success {
                for item in work { item.publishGlyphs() }
                trace?.completed(start: command.gpuStartTime, end: command.gpuEndTime, callback: callback, overflow: failed)
            }
            if !success { finish(.failed, error: .gpuFailure) }
            else if failed != 0 { finish(.failed, error: .capacityExceeded) }
            else { finish(.completed, error: nil) }
        }
    }

    func invalidate() { lock.withLock { finish(.failed, error: .invalidSubmission) } }
    fileprivate func dropped() {
        lock.withLock { if state == .encoded { finish(.abandoned, error: .abandoned) } }
    }
    func abandon() throws {
        try lock.withLock {
            observe()
            if state == .abandoned { return }
            guard state == .encoded, buffer?.status == .notEnqueued || buffer == nil else {
                throw MVGError.invalidSubmission
            }
            finish(.abandoned, error: .abandoned)
        }
    }

    var ticket: EncodedRender {
        EncodedRender(readState: { self.lock.withLock { self.observe(); return self.state } },
                      discard: { try self.abandon() }, wait: { try await self.wait(cancellable: true) })
    }

    func wait(cancellable: Bool, isolation: isolated (any Actor)? = #isolation) async throws {
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                lock.withLock {
                    observe()
                    if cancellable && Task.isCancelled { continuation.resume(throwing: CancellationError()) }
                    else if let failure { continuation.resume(throwing: failure) }
                    else if state == .encoded { continuation.resume(throwing: MVGError.invalidSubmission) }
                    else if state == .completed { continuation.resume() }
                    else { waiters[id] = continuation }
                }
            }
        } onCancel: {
            if cancellable {
                self.lock.withLock { self.waiters.removeValue(forKey: id)?.resume(throwing: CancellationError()) }
            }
        }
        try Task.checkCancellation()
    }
}
