import Foundation
import CoreGraphics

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
    let budget: MVGBudget
    private let lock = NSLock()
    private var used = Usage()
    private var cpu = 0, peakCPU = 0

    var snapshot: MVGUsage {
        lock.withLock {
            MVGUsage(cpuBytes: cpu, gpuBytes: used.resident, peakCPUBytes: peakCPU,
                     peakGPUBytes: used.peak, inFlight: used.inFlight)
        }
    }

    // Multiple placements and prepared tiles can share one converted bitmap.
    private var imageUsers = [ObjectIdentifier: Int]()

    func retainCPU(_ bytes: Int, images: [ObjectIdentifier: CGImage] = [:], staging: Int = 0) throws -> CPULease {
        guard bytes >= 0, staging >= 0, bytes <= budget.cpuBytes - staging else {
            throw MVGError.capacityExceeded
        }
        var total = bytes + staging
        for image in images.values {
            guard image.height > 0, image.bytesPerRow <= (budget.cpuBytes - total) / image.height
            else { throw MVGError.capacityExceeded }
            total += image.bytesPerRow * image.height
        }
        return try lock.withLock {
            var added = bytes
            for (key, image) in images where imageUsers[key] == nil {
                added += image.bytesPerRow * image.height
            }
            guard added <= budget.cpuBytes - cpu else { throw MVGError.busy }
            for key in images.keys { imageUsers[key, default: 0] += 1 }
            cpu += added
            peakCPU = max(peakCPU, cpu)
            return CPULease(pool: self, bytes: bytes, images: images)
        }
    }

    fileprivate func releaseCPU(_ bytes: Int, images: [ObjectIdentifier: CGImage]) {
        lock.withLock {
            cpu -= bytes
            for (key, image) in images {
                if imageUsers[key] == 1 {
                    imageUsers.removeValue(forKey: key)
                    cpu -= image.bytesPerRow * image.height
                } else { imageUsers[key]? -= 1 }
            }
        }
    }

    private var waiting = [Waiter]()
    var usage: Usage { lock.withLock { used } }
    var waiterCount: Int { lock.withLock { waiting.count } }

    init(_ budget: MVGBudget) throws {
        guard budget.inFlight > 0, budget.gpuBytes > 0, budget.maxRetries >= 0 else {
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
        case .resourceBusy: throw MVGError.busy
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
                do {
                    let admitted = try lock.withLock {
                        try Task.checkCancellation()
                        if try reserve(bytes, external: false) { return true }
                        let position = waiting.firstIndex { $0.priority.rawValue < priority.rawValue } ?? waiting.count
                        waiting.insert(.init(id: id, bytes: bytes, priority: priority, continuation: continuation),
                                       at: position)
                        return false
                    }
                    if admitted { continuation.resume() }
                } catch { continuation.resume(throwing: error) }
            }
        } onCancel: {
            let waiter = self.lock.withLock {
                self.waiting.firstIndex(where: { $0.id == id }).map { self.waiting.remove(at: $0) }
            }
            waiter?.continuation.resume(throwing: CancellationError())
        }
    }

    private func update(_ change: () -> Void) {
        var ready = [(Waiter, Result<Void, Error>)]()
        lock.withLock {
            change()
            waiting.removeAll { waiter in
                do {
                    guard try reserve(waiter.bytes, external: false) else { return false }
                    ready.append((waiter, .success(())))
                } catch { ready.append((waiter, .failure(error))) }
                return true
            }
        }
        for (waiter, result) in ready { waiter.continuation.resume(with: result) }
    }

    // Every ticket on one command buffer changes state together. Reevaluate
    // waiters only after the entire buffer has transitioned.
    func submitted(_ temporary: Int, count: Int = 1) {
        update {
            used.pinned -= temporary
            used.transient += temporary
            used.submitted += count
        }
    }

    func finish(_ bytes: Int, submitted: Bool, count: Int = 1) {
        update {
            if submitted {
                used.submitted -= count
                used.transient -= bytes
            } else { used.pinned -= bytes }
            used.inFlight -= count
        }
    }

    // Optional cache storage never queues behind work or consumes a submission slot.
    func pinAtlas(_ bytes: Int) -> Bool {
        lock.withLock {
            guard waiting.isEmpty, bytes > 0, bytes <= budget.gpuBytes - used.resident else { return false }
            used.pinned += bytes
            used.peak = max(used.peak, used.resident)
            return true
        }
    }

    func releasePinned(_ bytes: Int) {
        update {
            used.pinned -= bytes
        }
    }
}

/// The last reference releases the charge, including after an LRU eviction.
final class CPULease: Sendable {
    private let pool: ResourcePool
    private let bytes: Int
    private let images: [ObjectIdentifier: CGImage]
    fileprivate init(pool: ResourcePool, bytes: Int, images: [ObjectIdentifier: CGImage]) {
        self.images = images
        self.pool = pool
        self.bytes = bytes
    }
    deinit { pool.releaseCPU(bytes, images: images) }
}

extension Array {
    var storageBytes: Int { capacity * MemoryLayout<Element>.stride }
}
