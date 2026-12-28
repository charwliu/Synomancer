import Foundation
import Metal

/// A waiter owns only its continuation. Cancellation of the whole submission
/// is a separate terminal transition and never frees Metal resources directly.
final class RenderTicket: MVGTicket, @unchecked Sendable {
    private typealias Waiter = CheckedContinuation<RenderedTile, Error>
    private let lock = NSLock()
    private var terminal: Result<RenderedTile, Error>?
    private var waiters = [UUID: Waiter]()
    private var worker: Task<Void, Never>?

    func track(_ task: Task<Void, Never>) {
        let finished = lock.withLock {
            if terminal != nil { return true }
            worker = task
            return false
        }
        if finished { task.cancel() }
    }

    func finish(_ result: Result<RenderedTile, Error>) {
        let pending = lock.withLock { () -> ([UUID: Waiter], Task<Void, Never>?) in
            guard terminal == nil else { return ([:], nil) }
            terminal = result
            defer { waiters = [:]; worker = nil }
            return (waiters, worker)
        }
        if case .failure(let error) = result, error is CancellationError { pending.1?.cancel() }
        for waiter in pending.0.values { waiter.resume(with: result) }
    }

    func cancel() { finish(.failure(CancellationError())) }
    deinit { worker?.cancel() }

    func result() async throws -> RenderedTile {
        let id = UUID()
        let value = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (waiter: Waiter) in
                let ready = lock.withLock { () -> Result<RenderedTile, Error>? in
                    if Task.isCancelled { return .failure(CancellationError()) }
                    if let terminal { return terminal }
                    waiters[id] = waiter
                    return nil
                }
                if let ready { waiter.resume(with: ready) }
            }
        } onCancel: {
            let waiter = self.lock.withLock { self.waiters.removeValue(forKey: id) }
            waiter?.resume(throwing: CancellationError())
        }
        try Task.checkCancellation()
        return value
    }
}

// Metal's protocol lacks Sendable. The host grants exclusive write access
// through GPU completion. Only the renderer executor encodes into this target.
private struct Destination: @unchecked Sendable {
    let texture: (any MTLTexture)?
}

// Accessed only on the renderer executor. Release failed outputs before
// requesting another reservation, even if a task still captures this attempt.
private final class Attempt {
    let record: Submission
    var output: PageOutput?
    let growth: Int
    init(record: Submission, output: PageOutput, growth: Int) {
        self.record = record
        self.output = output
        self.growth = growth
    }
}

extension MVGRenderer {
    public func prepare(_ scene: CompiledScene, request: RenderRequest) async throws -> PreparedScene {
        do {
            return try prepareVector(scene, request: request)
        } catch { throw MVGError.convert(error) }
    }

    #if compiler(>=6.2)
    public nonisolated(nonsending) func submit(_ prepared: PreparedScene, target: (any MTLTexture)? = nil)
        async throws -> any MVGTicket {
        try await start(prepared, destination: Destination(texture: target))
    }
    #else
    public func submit(_ prepared: PreparedScene, target: (any MTLTexture)? = nil,
                       isolation: isolated (any Actor)? = #isolation)
        async throws -> any MVGTicket {
        try await start(prepared, destination: Destination(texture: target))
    }
    #endif

    private func start(_ prepared: PreparedScene, destination: Destination) async throws -> RenderTicket {
        try Task.checkCancellation()
        guard prepared.owner === backend.pool else { throw MVGError.deviceMismatch }
        let request = prepared.request
        if let t = destination.texture {
            guard t.device.registryID == backend.device.registryID else { throw MVGError.deviceMismatch }
            guard t.textureType == .type2D, t.sampleCount == 1, t.pixelFormat == request.format,
                  t.width == request.region.width, t.height == request.region.height,
                  t.usage.contains(.renderTarget), t.storageMode != .memoryless
            else { throw MVGError.invalidTarget }
        }

        // Admission and initial encoding errors belong to submit, not result.
        let initial = try await enqueue(prepared, destination)
        let ticket = RenderTicket()
        let task = Task { [weak ticket] in
            var attempt = initial
            var retries = 0
            do {
                while true {
                    do {
                        try await attempt.record.wait(cancellable: false)
                        try Task.checkCancellation()
                        guard let output = attempt.output else { throw MVGError.invalidState }
                        output.publish()
                        ticket?.finish(.success(RenderedTile(region: request.region, output: output)))
                        return
                    } catch MVGError.capacityExceeded where retries < backend.pool.budget.maxRetries &&
                        prepared.work.hint.value > attempt.growth {
                        MVGFrameTrace.current?.mark(.wait)
                        retries += 1
                        attempt.output = nil
                    }
                    try Task.checkCancellation()
                    attempt = try await enqueue(prepared, destination)
                }
            } catch { ticket?.finish(.failure(MVGError.convert(error))) }
        }
        ticket.track(task)
        return ticket
    }

    private func enqueue(_ prepared: PreparedScene, _ destination: Destination) async throws -> Attempt {
        try Task.checkCancellation()
        let work = prepared.work
        let growth = work.hint.value
        do {
            let allocation = try backend.allocation(for: work.plan, growth: growth,
                external: destination.texture != nil, request: prepared.request)
            if work.plan.uploadBytes > backend.pool.budget.cpuBytes - usage().cpuBytes { trim() }
            MVGFrameTrace.current?.mark(.allocation)
            try await backend.pool.acquire(allocation.bytes, priority: .visible)
            MVGFrameTrace.current?.mark(.admission)
            let (record, output) = try backend.submit(work, allocation: allocation, growth: growth,
                                                      target: destination.texture)
            return Attempt(record: record, output: output, growth: growth)
        } catch { throw MVGError.convert(error) }
    }

    private func linearOutput(width: Int, height: Int) throws -> PageOutput? {
        let device = backend.device
        guard device.hasUnifiedMemory, device.supportsFamily(.apple4),
              width <= 16384, width * height <= 16 << 20 else { return nil }
        let alignment = max(1, device.minimumLinearTextureAlignment(for: .bgra8Unorm))
        let stride = (width * 4 + alignment - 1) / alignment * alignment
        let length = stride * height
        guard length <= device.maxBufferLength else { return nil }
        let size = try pageAlignedAllocation(device.heapBufferSizeAndAlign(length: length, options: .storageModeShared).size)
        guard backend.pool.pinStorage(size) else { return nil }
        var reserved = true
        defer { if reserved { backend.pool.releasePinned(size) } }
        guard let buffer = device.makeBuffer(length: length, options: .storageModeShared),
              buffer.allocatedSize <= size else { return nil }
        guard let texture = linearView(buffer, width: width, stride: stride, y: 0, rows: height) else { return nil }
        let output = PageOutput(texture, pool: backend.pool, bytes: size)
        reserved = false
        output.publish()
        return output
    }

    private func linearView(_ buffer: any MTLBuffer, width: Int, stride: Int, y: Int, rows: Int) -> (any MTLTexture)? {
        let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: width,
                                                           height: rows, mipmapped: false)
        desc.storageMode = .shared
        desc.usage = [.renderTarget, .shaderRead]
        return buffer.makeTexture(descriptor: desc, offset: y * stride, bytesPerRow: stride)
    }

    /// Crop one source or join a retained rectangle and a new strip into one immutable
    /// viewport. The source textures may be tiled or use different row strides.
    @_spi(EBook) public func stitch(width: Int, height: Int,
        parts: [(tile: RenderedTile, source: PixelRegion, x: Int, y: Int)]) async throws -> RenderedTile? {
        try Task.checkCancellation()
        let region = try PixelRegion(x: 0, y: 0, width: width, height: height)
        guard width <= 16384, height <= 16384, (1...2).contains(parts.count) else { return nil }
        var area = 0
        for part in parts {
            let t = part.tile.texture, r = part.source
            guard t.device === backend.device, t.pixelFormat == .bgra8Unorm,
                  r.x >= 0, r.y >= 0, r.x + r.width <= t.width, r.y + r.height <= t.height,
                  part.x >= 0, part.y >= 0, part.x <= width - r.width, part.y <= height - r.height
            else { throw MVGError.invalidGeometry }
            area += r.width * r.height
        }
        guard area == width * height else { throw MVGError.invalidGeometry }
        if parts.count == 2 {
            let a = parts[0], b = parts[1]
            guard a.x + a.source.width <= b.x || b.x + b.source.width <= a.x ||
                  a.y + a.source.height <= b.y || b.y + b.source.height <= a.y
            else { throw MVGError.invalidGeometry }
        }
        guard let output = try linearOutput(width: width, height: height),
              let command = backend.queue.makeCommandBuffer(),
              let blit = command.makeBlitCommandEncoder() else { return nil }
        for part in parts {
            let r = part.source
            blit.copy(from: part.tile.texture, sourceSlice: 0, sourceLevel: 0,
                      sourceOrigin: MTLOrigin(x: r.x, y: r.y, z: 0),
                      sourceSize: MTLSize(width: r.width, height: r.height, depth: 1),
                      to: output.texture, destinationSlice: 0, destinationLevel: 0,
                      destinationOrigin: MTLOrigin(x: part.x, y: part.y, z: 0))
        }
        blit.endEncoding()
        let completed = await withCheckedContinuation { continuation in
            command.addCompletedHandler { continuation.resume(returning: $0.status == .completed) }
            command.commit()
        }
        try Task.checkCancellation()
        guard completed else { throw MVGError.gpuFailure }
        return RenderedTile(region: region, output: output)
    }

    /// Render adjacent horizontal bands into a single immutable linear
    /// texture. Each view has local coordinates and the same padded stride.
    /// Return nil before submission when a shared target is unavailable.
    @_spi(EBook) public func renderShared(_ scene: CompiledScene, bands: [RenderRequest]) async throws -> RenderedTile? {
        try Task.checkCancellation()
        let device = backend.device
        guard device.hasUnifiedMemory, device.supportsFamily(.apple4),
              let first = bands.first else { return nil }
        let width = first.region.width
        var height = 0
        for band in bands {
            guard band.format == .bgra8Unorm, band.region.width == width,
                  band.region.x == first.region.x, band.region.y == first.region.y + height,
                  band.region.height <= 16384 - height else { return nil }
            height += band.region.height
        }
        guard let output = try linearOutput(width: width, height: height) else { return nil }
        let texture = output.texture
        guard let buffer = texture.buffer else { return nil }
        var targets = [Destination]()
        for band in bands {
            guard let target = bands.count == 1 ? texture :
                    linearView(buffer, width: width, stride: texture.bufferBytesPerRow,
                               y: band.region.y - first.region.y, rows: band.region.height) else { return nil }
            targets.append(Destination(texture: target))
        }
        for (band, target) in zip(bands, targets) {
            try Task.checkCancellation()
            let prepared = try await prepare(scene, request: band)
            MVGFrameTrace.current?.mark(.prepare)
            let ticket = try await start(prepared, destination: target)
            _ = try await withTaskCancellationHandler {
                try await ticket.result()
            } onCancel: { ticket.cancel() }
        }
        let region = try PixelRegion(x: first.region.x, y: first.region.y, width: width, height: height)
        return RenderedTile(region: region, output: output)
    }

    public func render(_ scene: CompiledScene, request: RenderRequest) async throws -> RenderedTile {
        let prepared = try await prepare(scene, request: request)
        MVGFrameTrace.current?.mark(.prepare)
        let ticket = try await submit(prepared)
        return try await withTaskCancellationHandler {
            try await ticket.result()
        } onCancel: { ticket.cancel() }
    }
}
