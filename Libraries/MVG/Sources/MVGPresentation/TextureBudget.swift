import Metal
import Dispatch

/// A short-lived census of retained storage. Keep owners alive while counting.
/// Views and tiles backed by one Metal buffer share its allocation.
@_spi(Reader) public struct MVGTextureBudget {
    private var allocations = Set<ObjectIdentifier>()
    public private(set) var bytes = 0

    public init() {}

    public mutating func include(_ texture: any MTLTexture) {
        var root = texture
        while let parent = root.parent { root = parent }
        let resource: any MTLResource
        if let buffer = root.buffer { resource = buffer } else { resource = root }
        if allocations.insert(ObjectIdentifier(resource)).inserted {
            include(bytes: resource.allocatedSize)
        }
    }

    public mutating func include(bytes count: Int) {
        bytes = count >= 0 && count <= Int.max - bytes ? bytes + count : Int.max
    }

    public mutating func admit(_ textures: some Sequence<any MTLTexture>, limit: Int) -> Bool {
        var trial = self
        for texture in textures {
            trial.include(texture)
            if trial.bytes > limit { return false }
        }
        self = trial
        return true
    }
}

/// Drop reusable storage on the UI executor without cancelling a visible frame.
@_spi(Reader) public final class MVGCachePressure {
    private let source = DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical], queue: .main)

    @MainActor public init(_ trim: @escaping @MainActor @Sendable () -> Void) {
        source.setEventHandler { MainActor.assumeIsolated { trim() } }
        source.activate()
    }

    deinit { source.cancel() }
}
