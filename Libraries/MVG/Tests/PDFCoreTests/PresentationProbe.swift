import Metal
import QuartzCore

/// Per-window diagnostic. Never allocate a PDF queue or block a page submission.
@MainActor
final class PresentationProbe {
    enum Policy { case disabled, fresh, unbounded, reuse }

    private let policy: Policy
    private var cached: (any MTLCommandQueue)?
    private(set) var creations = 0
    private(set) var creationSeconds = 0.0

    init(policy: Policy = .reuse) {
        self.policy = policy
    }

    func queue(for device: any MTLDevice) -> (any MTLCommandQueue)? {
        guard policy != .disabled else { return nil }
        if let cached, cached.device === device { return cached }
        let start = CACurrentMediaTime()
        // Retry only after the previous drawable has completed presentation.
        let made = policy == .reuse ? device.makeCommandQueue(maxCommandBufferCount: 1) : device.makeCommandQueue()
        guard let queue = made else { return nil }
        creationSeconds += CACurrentMediaTime() - start
        creations += 1
        if policy != .fresh { cached = queue }
        return queue
    }

    func finish() {
        cached = nil
    }
}
