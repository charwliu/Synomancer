import Foundation

/// Only a submitted command can independently free transient bytes. An output
/// returned to a caller stays pinned even after its command has completed.
final class ResourcePool: @unchecked Sendable {
    struct Usage {
        var pinned = 0, transient = 0, peak = 0
        var inFlight = 0, submitted = 0
        var resident: Int { pinned + transient }
    }
    private struct Waiter {
        let id: UUID
        let bytes: Int
        let priority: RenderPriority
        let continuation: CheckedContinuation<Void, Error>
    }
    let budget: ResourceBudget
    private let lock = NSLock()
    private var used = Usage()
    private var waiting = [Waiter]()
    var usage: Usage { lock.withLock { used } }
    var waiterCount: Int { lock.withLock { waiting.count } }

    init(_ budget: ResourceBudget) throws {
        guard budget.maxInFlight > 0, budget.residentBytes > 0, budget.maxRetries >= 0 else {
            throw MVGError.invalidState
        }
        self.budget = budget
    }

    private func reserve(_ bytes: Int, external: Bool) throws -> Bool {
        switch try budget.admission(requiredBytes: bytes, pinnedBytes: used.pinned,
                                    transientBytes: used.transient, inFlight: used.inFlight,
                                    submitted: used.submitted, external: external) {
        case .admit:
            used.pinned += bytes
            used.inFlight += 1
            used.peak = max(used.peak, used.resident)
            return true
        case .wait: return false
        case .resourceBusy: throw MVGError.resourceBusy
        case .capacityExceeded: throw MVGError.capacityExceeded
        }
    }

    func external(_ bytes: Int) throws {
        try lock.withLock { _ = try reserve(bytes, external: true) }
    }

    func acquire(_ bytes: Int, priority: RenderPriority, isolation: isolated (any Actor)? = #isolation) async throws {
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                lock.withLock {
                    do {
                        try Task.checkCancellation()
                        if try reserve(bytes, external: false) { continuation.resume(); return }
                        let position = waiting.firstIndex { $0.priority.rawValue < priority.rawValue } ?? waiting.count
                        waiting.insert(.init(id: id, bytes: bytes, priority: priority, continuation: continuation),
                                       at: position)
                    } catch { continuation.resume(throwing: error) }
                }
            }
        } onCancel: {
            self.lock.withLock {
                if let index = self.waiting.firstIndex(where: { $0.id == id }) {
                    self.waiting.remove(at: index).continuation.resume(throwing: CancellationError())
                }
            }
        }
    }

    private func drain() {
        waiting.removeAll { waiter in
            do {
                guard try reserve(waiter.bytes, external: false) else { return false }
                waiter.continuation.resume()
            } catch { waiter.continuation.resume(throwing: error) }
            return true
        }
    }

    // Every ticket on one command buffer changes state together. Reevaluate
    // waiters only after the entire buffer has transitioned.
    func submitted(_ temporary: Int, count: Int = 1) {
        lock.withLock {
            used.pinned -= temporary
            used.transient += temporary
            used.submitted += count
            drain()
        }
    }

    func finish(_ bytes: Int, submitted: Bool, count: Int = 1) {
        lock.withLock {
            if submitted {
                used.submitted -= count
                used.transient -= bytes
            } else { used.pinned -= bytes }
            used.inFlight -= count
            drain()
        }
    }

    func releasePinned(_ bytes: Int) {
        lock.withLock {
            used.pinned -= bytes
            drain()
        }
    }
}
