import Foundation
import GraphicsCore
import os

/// The book cache always holds the poster. Only a live viewport retains a
/// playback cursor, so page exports, prefetch and other windows stay independent.
final class BookRasterAsset: Sendable {
    let poster: RasterPixels
    let source: Data?
    let cursorCost: Int
    let count: Int
    let plays: Int
    let delay: Duration

    init?(bytes: Data, request: EBookDecodedImages.Request) {
        guard let input = ImageDecoder.decode(bytes, mimeType: request.reference.inlineImage?.format.rawValue,
                                               maxSize: request.maxSize), let pixels = input.pixels else { return nil }
        poster = request.removesWhite ? EBookLayout.withTransparentWhiteBackground(pixels) : pixels
        source = input.animationPlays == nil ? nil : bytes
        // Reserve compressed input, PNG scratch and full-resolution codec canvases
        // even when the displayed poster was downsampled.
        cursorCost = bytes.count * 2 + Int(input.size.width * input.size.height) * 9
        count = input.frameCount
        plays = input.animationPlays ?? 1
        delay = Self.delay(input.durationMilliseconds)
    }

    // The renderer needs an Array. Convert immutable posters once, off the
    // visible capture path when prefetched. Animated frames are player-owned.
    private let prepared = OSAllocatedUnfairLock<[UInt8]?>(initialState: nil)
    private var shareable: Bool { source == nil && poster.bytes.count <= 12 << 20 }
    var cost: Int { poster.bytes.count * (shareable ? 2 : 1) + (source?.count ?? 0) }

    func posterBytes() -> [UInt8]? {
        guard shareable else { return nil }
        return prepared.withLock { stored in
            if let stored { return stored }
            let bytes = Array(poster.bytes.prefix(poster.bytesPerRow * poster.height))
            stored = bytes
            return bytes
        }
    }

    static func delay(_ milliseconds: Int) -> Duration {
        // Zero-duration GIF frames must not spin the display loop.
        .milliseconds(milliseconds == 0 ? 100 : max(16, milliseconds))
    }
}

public final class EBookImagePlayback: Sendable {
    typealias Key = EBookDecodedImages.Request
    @TaskLocal static var current: EBookImagePlayback?

    private struct Track: Sendable {
        let asset: BookRasterAsset
        var pixels: RasterPixels
        var deadline: ContinuousClock.Instant?
        var decoder: ImageAnimationDecoder?
        var index = 0
        var completed = 0
        // Copies of this displayed frame share exactly one cursor step. A
        // cancelled task may already have consumed it while waiting to present.
        var step = OSAllocatedUnfairLock<Step?>(initialState: nil)
    }

    private struct Step: Sendable {
        let decoder: ImageAnimationDecoder
        let input: ImageInput
    }

    private struct State: Sendable {
        var tracks: [Key: Track] = [:]
        var incoming: [Key: Track] = [:]
        var changed = Set<Key>()
        var bytes = 0
        var firstPaint: ContinuousClock.Instant?
    }

    // A native draw reads images one by one while the animation task can
    // publish off the main actor. Pin the current generation for this draw.
    @TaskLocal private static var drawing: [Key: Track]?

    private let state = OSAllocatedUnfairLock(initialState: State())
    private let start = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))

    public init() {}

    /// Snapshot at publication, before the next speculative Metal advance.
    /// Only requests actually painted on the destination become active.
    @_spi(Reader) public func nextPage() -> EBookImagePlayback {
        let result = EBookImagePlayback()
        let visible = state.withLock { $0.tracks }
        result.state.withLock { $0.incoming = visible }
        return result
    }

    public func capture<T>(_ body: () throws -> T) rethrows -> T {
        if Self.current === self { return try body() }
        let frame = state.withLock { $0.tracks }
        return try Self.$current.withValue(self) {
            try Self.$drawing.withValue(frame, operation: body)
        }
    }

    public var hasAnimations: Bool { state.withLock { !$0.tracks.isEmpty } }

    // Bind dirty regions and their input pixels to the same generation,
    // even if another task advances the player during a GPU submission.
    package func snapshotUpdates() -> (changed: Set<EBookDecodedImages.Request>,
                                        pixels: [EBookDecodedImages.Request: RasterPixels]) {
        state.withLock { ($0.changed, $0.tracks.mapValues(\.pixels)) }
    }

    func pixels(for request: Key) -> RasterPixels? {
        if Self.current === self, let visible = Self.drawing?[request] { return visible.pixels }
        return state.withLock { $0.tracks[request]?.pixels }
    }

    func register(_ asset: BookRasterAsset, request: Key) -> RasterPixels {
        guard asset.source != nil else { return asset.poster }
        let image = state.withLock { state in
            if let track = state.tracks[request] { return track.pixels }
            let cost = asset.cost + asset.poster.bytes.count + asset.cursorCost
            guard state.bytes + cost <= 192 << 20 else { return asset.poster }
            state.bytes += cost
            if let inherited = state.incoming.removeValue(forKey: request),
               inherited.asset === asset || inherited.asset.source == asset.source {
                state.tracks[request] = inherited
                return inherited.pixels
            }
            // Posters captured together must not acquire different phases
            // just because their source images took different times to load.
            let now = ContinuousClock.now
            if state.firstPaint == nil { state.firstPaint = now }
            let initial = (state.firstPaint ?? now) + asset.delay
            state.tracks[request] = Track(asset: asset, pixels: asset.poster,
                                          deadline: initial > now ? initial : now + asset.delay)
            return asset.poster
        }
        start.continuation.yield(())
        return image
    }

    /// A native view can receive its first paint after the SwiftUI task starts.
    public func waitForFirstPaint() async {
        if hasAnimations { return }
        for await _ in start.stream { return }
    }

    /// One consumer per viewport. Decode off the UI actor, then commit all
    /// simultaneous changes together at the authored presentation deadline.
    @concurrent public func advance() async throws -> Bool {
        try await advance(preparing: false) != nil
    }

    /// A Metal viewport owns its cursor exclusively. It can render into a private
    /// tile immediately, then publish it at the deadline. Native views read the
    /// cursor during drawing and must keep the old pixels until the deadline.
    @_spi(Reader) @concurrent public func prepareNext() async throws -> ContinuousClock.Instant? {
        try await advance(preparing: true)?.deadline
    }

    struct AdvanceTiming: Sendable {
        let start, decoded, deadline, resumed: ContinuousClock.Instant
    }

    // The timer can resume much later than the decode completed. Rebase
    // an exhausted interval at commit, preserving phase for small overruns.
    static func nextDeadline(due: ContinuousClock.Instant, delay: Duration,
                             committed: ContinuousClock.Instant) -> ContinuousClock.Instant {
        let next = due + delay
        return next > committed ? next : committed + delay
    }

    @concurrent func advance(preparing: Bool) async throws -> AdvanceTiming? {
        while true {
            try Task.checkCancellation()
            let started = ContinuousClock.now
            let tracks = state.withLock { state in
                state.incoming.removeAll()
                return state.tracks
            }
            guard let deadline = tracks.values.compactMap(\.deadline).min() else { return nil }
            let cutoff = max(deadline, .now)
            var updates: [Key: Track] = [:]
            for (key, var track) in tracks {
                guard let due = track.deadline, due <= cutoff else { continue }
                try Task.checkCancellation()
                let asset = track.asset
                let index = (track.index + 1) % asset.count
                let delay: Duration
                if index == 0 {
                    track.decoder = nil
                    track.completed += 1
                    if asset.plays > 0 && track.completed >= asset.plays {
                        track.deadline = nil
                        updates[key] = track
                        continue
                    }
                    track.pixels = asset.poster
                    delay = asset.delay
                } else {
                    let decoder = track.decoder
                    let decoded = track.step.withLock { cached -> Step? in
                        if let cached { return cached }
                        let cursor: ImageAnimationDecoder
                        if let decoder {
                            cursor = decoder
                        } else {
                            guard let bytes = asset.source,
                                  let fresh = ImageAnimationDecoder(bytes, maxSize: key.maxSize),
                                  fresh.next() != nil else { return nil }
                            cursor = fresh
                        }
                        guard let input = cursor.next() else { return nil }
                        cached = Step(decoder: cursor, input: input)
                        return cached
                    }
                    guard let decoded, let pixels = decoded.input.pixels else {
                        track.decoder = nil
                        track.deadline = nil
                        updates[key] = track
                        continue
                    }
                    track.decoder = decoded.decoder
                    track.pixels = key.removesWhite ? EBookLayout.withTransparentWhiteBackground(pixels) : pixels
                    delay = BookRasterAsset.delay(decoded.input.durationMilliseconds)
                }
                track.step = OSAllocatedUnfairLock(initialState: nil)
                track.index = index
                track.deadline = due + delay
                updates[key] = track
            }
            let decodedAt = ContinuousClock.now
            let changed = updates.values.contains { $0.deadline != nil }
            if !preparing || !changed {
                try await ContinuousClock().sleep(until: deadline, tolerance: .milliseconds(1))
            }
            try Task.checkCancellation()
            let resumed = ContinuousClock.now
            for key in updates.keys {
                guard let due = tracks[key]?.deadline, let next = updates[key]?.deadline,
                      next <= resumed else { continue }
                updates[key]?.deadline = Self.nextDeadline(due: due, delay: next - due, committed: resumed)
            }
            let ready = updates
            state.withLock { state in
                state.changed = Set(ready.compactMap { $0.value.deadline == nil ? nil : $0.key })
                state.tracks.merge(ready) { _, new in new }
            }
            if changed {
                return AdvanceTiming(start: started, decoded: decodedAt, deadline: deadline, resumed: resumed)
            }
        }
    }
}
