import Metal
import QuartzCore

/// One per surface, on its owning executor. Reserve one drawable for display.
/// Only ordered work on the same queue may overlap.
@_spi(Reader) public struct MVGFrameScheduler {
    private var outstanding = Set<Int>()
    private var previewGeneration: Int?
    private var lastCommit: Double?
    private var recovery: (id: Int, delay: Double?)?
    public private(set) var submitted = 0
    public var busy: Bool { !outstanding.isEmpty }

    public init() {}

    /// Detach without recycling submission IDs. A late callback from the old
    /// window must not release the new window's first drawable.
    public mutating func detach() {
        outstanding.removeAll(keepingCapacity: true)
        previewGeneration = nil
        recovery = nil
        lastCommit = nil
    }

    /// A final may follow its preview. A continuous stream may also replace
    /// its latest frame, but never overtake an older unresolved ticket alone.
    public func allows(generation: Int, preview: Bool, drawableCount: Int,
                       stream: Bool = false, coveredTime: @autoclosure () -> Double? = nil) -> Bool {
        guard outstanding.count < min(2, drawableCount - 1) else { return false }
        if let recovery {
            guard stream, recovery.id == submitted, let delay = recovery.delay,
                  preview == (previewGeneration != nil), generation != previewGeneration,
                  let lastCommit, let now = coveredTime(), now - lastCommit >= delay else { return false }
        }
        return !busy || (!preview && previewGeneration == generation) ||
            (stream && outstanding.contains(submitted))
    }

    /// Call after admission and successful encoding, before committing.
    /// A nil recovery delay protects the entire first frame after idle.
    public mutating func begin(previewGeneration: Int?, time: Double? = nil, continuous: Bool = false,
                               recoveryDelay: @autoclosure () -> Double? = nil) -> Int {
        submitted += 1
        if let time {
            if continuous, outstanding.isEmpty, let lastCommit, time - lastCommit > 0.25 {
                recovery = (submitted, recoveryDelay())
            }
            lastCommit = time
        }
        outstanding.insert(submitted)
        self.previewGeneration = previewGeneration
        return submitted
    }

    public enum Outcome: Equatable, Sendable {
        case duplicate, superseded, retry, displayed(Double)
    }

    /// A command error and zero-time presentation can both arrive for one ticket.
    public mutating func retire(_ id: Int, presentedTime: Double?) -> Outcome {
        guard outstanding.remove(id) != nil else { return .duplicate }
        if recovery?.id == id { recovery = nil }
        guard id == submitted else { return .superseded }
        previewGeneration = nil
        guard let presentedTime, presentedTime > 0 else { return .retry }
        return .displayed(presentedTime)
    }

    /// GPU success alone is not presentation. Deliver errors even if the
    /// drawable never calls back. Retire on the main actor before retrying.
    public static func submit(_ buffer: any MTLCommandBuffer, drawable: any CAMetalDrawable,
                              measure: Bool = false,
                              completion: @escaping @MainActor @Sendable (Double?, Double) -> Void) {
        #if targetEnvironment(simulator)
        buffer.addCompletedHandler { command in
            let completed = command.status == .completed ? CACurrentMediaTime() : nil
            Task { @MainActor in completion(completed, 0) }
        }
        #else
        buffer.addCompletedHandler { command in
            guard command.status == .error else { return }
            Task { @MainActor in completion(nil, 0) }
        }
        drawable.addPresentedHandler { item in
            let time = item.presentedTime
            let callback = measure ? CACurrentMediaTime() : 0
            Task { @MainActor in completion(time, callback) }
        }
        #endif
        buffer.present(drawable)
        buffer.commit()
    }
}
