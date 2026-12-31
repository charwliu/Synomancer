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
        guard allocations.insert(ObjectIdentifier(resource)).inserted else { return }
        if resource.allocatedSize > 0 {
            include(bytes: resource.allocatedSize)
        } else if let buffer = root.buffer {
            include(bytes: buffer.length)
        } else if root.storageMode != .memoryless {
            // Simulator may report zero even for a retained texture.
            let descriptor = MTLTextureDescriptor()
            descriptor.textureType = root.textureType
            descriptor.pixelFormat = root.pixelFormat
            descriptor.width = root.width
            descriptor.height = root.height
            descriptor.depth = root.depth
            descriptor.mipmapLevelCount = root.mipmapLevelCount
            descriptor.arrayLength = root.arrayLength
            descriptor.sampleCount = root.sampleCount
            descriptor.resourceOptions = root.resourceOptions
            descriptor.usage = root.usage
            include(bytes: root.device.heapTextureSizeAndAlign(descriptor: descriptor).size)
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

/// One instance per reader. The last entry is the visible page. A speculative
/// page can displace older entries, but never the visible one.
@_spi(Reader) @MainActor public final class MVGTextureCache<Key: Equatable, Value> {
    private struct Entry {
        let key: Key
        let value: Value
        var speculative: Bool
    }
    private var entries = [Entry]()
    private let account: (Value, inout MVGTextureBudget) -> Void
    private let limit: Int
    private let capacity: Int
    public private(set) var bytes = 0
    public var isEmpty: Bool { entries.isEmpty }
    public var values: [Value] { entries.map(\.value) }

    public init(limit: Int, capacity: Int, account: @escaping (Value, inout MVGTextureBudget) -> Void) {
        self.limit = max(0, limit)
        self.capacity = max(1, capacity)
        self.account = account
    }

    public func peek(_ key: Key) -> Value? { entries.first { $0.key == key }?.value }

    public func canPrefetch(_ key: Key, pending: Key?) -> Bool {
        // A zero retention budget still permits warming renderer resources.
        capacity > 1 && pending != key && peek(key) == nil
    }

    public func promote(_ key: Key) -> Value? {
        guard let i = entries.firstIndex(where: { $0.key == key }) else { return nil }
        var entry = entries.remove(at: i)
        entry.speculative = false
        entries.append(entry)
        return entry.value
    }

    private func measure(_ list: [Entry]) -> Int {
        var budget = MVGTextureBudget()
        for entry in list { account(entry.value, &budget) }
        return budget.bytes
    }

    @discardableResult
    public func store(_ value: Value, for key: Key, prefetch: Bool = false) -> Bool {
        guard limit > 0, !prefetch || canPrefetch(key, pending: nil) else { return false }
        var next = entries.filter { $0.key != key }
        // Keep both outer neighbors on reversal, within the same byte budget.
        let reversing = capacity == 3 && prefetch && next.count == 3 &&
            next[0].speculative && !next[1].speculative && !next[2].speculative
        let protected = prefetch && !next.isEmpty ? 2 : 1
        next.insert(Entry(key: key, value: value, speculative: prefetch),
                    at: prefetch ? max(0, next.count - 1) : next.count)
        while next.count > (reversing ? 4 : capacity) { next.removeFirst() }
        var cost = measure(next)
        while cost > limit {
            guard next.count > protected else { return false }
            next.removeFirst()
            cost = measure(next)
        }
        entries = next
        bytes = cost
        return true
    }

    public func remove(_ key: Key) {
        guard let i = entries.firstIndex(where: { $0.key == key }) else { return }
        entries.remove(at: i)
        bytes = measure(entries)
    }

    public func removeAll() {
        entries.removeAll()
        bytes = 0
    }
}
