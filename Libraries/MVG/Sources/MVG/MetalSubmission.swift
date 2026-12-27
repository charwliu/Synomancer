import Foundation
import Metal

final class PreparedWork: Sendable {
    let plan: RasterPlan
    let hint: GrowthHint
    private let lease: CPULease
    init(_ plan: RasterPlan, hint: GrowthHint, lease: CPULease) {
        self.lease = lease
        self.plan = plan
        self.hint = hint
    }
}

/// Only pipeline lookup and synchronous CPU encoding need serialization.
/// Each submission owns a fresh set of writable allocations.
final class MetalSubmission: @unchecked Sendable {
    let device: any MTLDevice
    let pool: ResourcePool
    let glyphCache = ResidentGlyphCache()
    private let queue: any MTLCommandQueue
    private let lock = NSLock()
    private var pipelines: Pipelines?

    init(device: any MTLDevice, budget: MVGBudget) throws {
        self.device = device
        pool = try ResourcePool(budget)
        guard let queue = device.makeCommandQueue() else { throw MVGError.gpuFailure }
        self.queue = queue
    }

    func warm(_ plan: RasterPlan) throws {
        try lock.withLock {
            if pipelines == nil { pipelines = try Pipelines(device: device, glyphOnly: plan.textPass != nil) }
            if !plan.atlases.isEmpty { _ = try pipelines?.atlasState(format: plan.glyphFormat) }
            for batch in plan.batches { _ = try pipelines?.state(for: batch.aa.kernel) }
        }
    }

    private var history = ScratchHistory()

    func trim() {
        glyphCache.clear()
        lock.withLock {
            pipelines = nil
            // Late completions write to the retired history.
            history = ScratchHistory()
        }
    }

    func allocation(for plan: RasterPlan, growth: Int, external: Bool,
                    request: RenderRequest? = nil) throws -> AllocationPlan {
        let feedback = lock.withLock { history }
        // A conservative estimate or another scene's high-water mark must
        // never displace a frame that would fit under the original policy.
        let usage = pool.usage
        let available = pool.budget.gpuBytes - (external ? usage.resident : usage.pinned)
        if let candidate = try? AllocationPlan(plan, device: device, growth: growth,
                external: external, request: request, history: feedback), candidate.bytes <= available {
            return candidate
        }
        glyphCache.clear()
        return try AllocationPlan(plan, device: device, growth: growth, external: external, request: request)
    }

    private func encode(_ work: MetalWork, plan: RasterPlan, allocation: AllocationPlan,
                        command: any MTLCommandBuffer) throws -> Submission {
        try lock.withLock {
            if pipelines == nil { pipelines = try Pipelines(device: device, glyphOnly: plan.textPass != nil) }
            if !plan.atlases.isEmpty { _ = try pipelines?.atlasState(format: plan.glyphFormat) }
            if plan.textPass == nil, let request = allocation.request { _ = try pipelines?.outputState(request.format) }
            for arena in allocation.arenas {
                for pass in arena.passes { _ = try pipelines?.state(for: pass.name) }
            }
            try Task.checkCancellation()
            let record = Submission.existing(command) ?? Submission.attach(command, pool: pool)
            do {
                try work.encode(plan, allocation: allocation, command: command, pipelines: &pipelines!)
                if work.unused > 0 { pool.releasePinned(work.unused) }
                record.append(work)
                return record
            } catch {
                record.invalidate()
                throw error
            }
        }
    }

    func external(_ scene: RasterPreparation, target: any MTLTexture,
                  command: any MTLCommandBuffer) throws -> EncodedRender {
        try Task.checkCancellation()
        guard scene.deviceID == device.registryID, target.device.registryID == device.registryID,
              command.device.registryID == device.registryID else { throw MVGError.deviceMismatch }
        guard command.status == .notEnqueued, command.retainedReferences else { throw MVGError.invalidSubmission }
        guard target.textureType == .type2D, target.sampleCount == 1, target.pixelFormat == .rgba8Unorm,
              target.width == scene.sample.width, target.height == scene.sample.height,
              target.usage.contains(.shaderWrite), !target.isFramebufferOnly,
              target.storageMode != .memoryless else { throw MVGError.invalidTarget }
        try Submission.existing(command)?.check(target, pool: pool)
        guard let prepared = scene.storage as? PreparedWork else { throw MVGError.invalidState }
        let growth = prepared.hint.value
        let allocation = try self.allocation(for: prepared.plan, growth: growth, external: true)
        try pool.external(allocation.bytes)
        do {
            let staging = try pool.retainCPU(prepared.plan.uploadBytes)
            defer { withExtendedLifetime(staging) {} }
            let work = try MetalWork(device: device, cache: glyphCache, pool: pool, plan: prepared.plan, allocation: allocation,
                                     target: target, hint: prepared.hint, growth: growth)
            return try encode(work, plan: prepared.plan, allocation: allocation, command: command).ticket
        } catch {
            pool.finish(allocation.bytes, submitted: false)
            throw error
        }
    }

    func submit(_ prepared: PreparedWork, allocation: AllocationPlan,
                growth: Int, target: (any MTLTexture)? = nil) throws -> (Submission, PageOutput) {
        do {
            try Task.checkCancellation()
            let staging = try pool.retainCPU(prepared.plan.uploadBytes)
            defer { withExtendedLifetime(staging) {} }
            let work = try MetalWork(device: device, cache: glyphCache, pool: pool, plan: prepared.plan, allocation: allocation,
                                     target: target, hint: prepared.hint, growth: growth)
            MVGFrameTrace.current?.mark(.resources)
            guard let command = queue.makeCommandBuffer() else { throw MVGError.gpuFailure }
            let record = try encode(work, plan: prepared.plan, allocation: allocation, command: command)
            let output = PageOutput(work.output, pool: pool, bytes: work.outputCharge)
            if Task.isCancelled {
                record.invalidate()
                return (record, output)
            }
            MVGFrameTrace.current?.mark(.encode)
            command.commit()
            record.submitted()
            return (record, output)
        } catch {
            pool.finish(allocation.bytes, submitted: false)
            throw error
        }
    }
}
