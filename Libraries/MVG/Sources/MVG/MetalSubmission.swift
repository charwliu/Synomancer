import Foundation
import Metal

final class PreparedWork: Sendable {
    let plan: RasterPlan
    let hint: GrowthHint
    fileprivate let lease: CPULease
    init(_ plan: RasterPlan, hint: GrowthHint, lease: CPULease) {
        self.lease = lease
        self.plan = plan
        self.hint = hint
    }
}

extension PreparedScene {
    package var pdfWindowBytes: Int { work.lease.bytes }
    package var isDirectPDFText: Bool { work.plan.textPass != nil }
}

/// Only pipeline lookup and synchronous CPU encoding need serialization.
/// Each submission owns a fresh set of writable allocations.
final class MetalSubmission: @unchecked Sendable {
    let device: any MTLDevice
    let pool: ResourcePool
    let glyphCache = ResidentGlyphCache()
    let queue: any MTLCommandQueue
    private let lock = NSLock()
    private var pipelines: Pipelines?

    init(device: any MTLDevice, budget: MVGBudget) throws {
        self.device = device
        pool = try ResourcePool(budget)
        guard let queue = device.makeCommandQueue() else { throw MVGError.gpuFailure }
        self.queue = queue
    }

    private var started = false

    // An empty command buffer does not initialize the render path. Overlap
    // the first render pass with outline recording, without sharing queues,
    // glyph caches or page outputs between independent readers.
    func startOutlineQueue(coverage: (any MTLComputePipelineState)? = nil, render: Bool = true) {
        guard !Task.isCancelled, pool.budget.inFlight > 1 else { return }
        let first = lock.withLock {
            guard !started else { return false }
            started = true
            return true
        }
        guard first else { return }
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm,
            width: 1, height: 1, mipmapped: false)
        descriptor.usage = coverage == nil ? .renderTarget : [.renderTarget, .shaderWrite]
        descriptor.storageMode = .private
        let bytes = device.heapTextureSizeAndAlign(descriptor: descriptor).size
        guard bytes > 0, (try? pool.external(bytes)) != nil else { return }
        var submitted = false
        defer { if !submitted { pool.finish(bytes, submitted: false) } }
        guard let target = device.makeTexture(descriptor: descriptor), target.allocatedSize <= bytes,
              let command = queue.makeCommandBuffer() else { return }
        if let coverage {
            // One empty 1x1 glyph exercises the compute path before the clear.
            guard let compute = command.makeComputeCommandEncoder() else { return }
            compute.setComputePipelineState(coverage)
            var job = SIMD8<UInt32>(0, 0, 1, 1, 0, 0, 0, 0)
            compute.setBytes(&job, length: MemoryLayout.size(ofValue: job), index: 0)
            compute.setTexture(target, index: 0)
            compute.dispatchThreadgroups(.init(width: 1, height: 1, depth: 1),
                                         threadsPerThreadgroup: .init(width: 32, height: 4, depth: 1))
            compute.endEncoding()
        }
        if render {
            let pass = MTLRenderPassDescriptor()
            pass.colorAttachments[0].texture = target
            pass.colorAttachments[0].loadAction = .clear
            pass.colorAttachments[0].storeAction = .store
            guard let encoder = command.makeRenderCommandEncoder(descriptor: pass) else { return }
            encoder.endEncoding()
        }
        guard !Task.isCancelled else { return }
        command.addCompletedHandler { [pool] _ in pool.finish(bytes, submitted: true) }
        pool.submitted(bytes)
        submitted = true
        MVGFrameTrace.current?.queueStarted()
        command.commit()
    }

    // Prepare only the glyph pass. A later vector page expands the local
    // pipeline set on demand, without borrowing another reader's queue.
    func prepareOutlineQueue() throws {
        var prepared = try Pipelines.sharedGlyphs(device: device)
        let coverage = try prepared.coverageState()
        _ = try prepared.atlasState(format: .bgra8Unorm)
        try Task.checkCancellation()
        lock.withLock { if pipelines == nil { pipelines = prepared } }
        startOutlineQueue(coverage: coverage)
    }

    private var pdf = false

    func startPDF() {
        guard lock.withLock({
            if pdf { return false }
            pdf = true
            return true
        }) else { return }
        // Vector compilation takes the pipeline cache locks but never
        // the encoder lock. Overlap it with the first queue submission.
        DispatchQueue.global(qos: .userInitiated).async { [device] in
            #if os(macOS)
            if let glyphs = try? Pipelines.sharedGlyphs(device: device) {
                _ = try? glyphs.pdfPageState()
            }
            #endif
            // Compilation failures are reported by warm on the actual draw.
            _ = try? Pipelines.pdf(device: device, glyphOnly: false)
        }
        var glyphs = try? Pipelines.pdf(device: device, glyphOnly: true)
        #if os(macOS)
        // A dummy render pass activates a second driver context even for
        // compute-only PDF tiles. Defer that cost until a page needs it.
        if let coverage = try? glyphs?.coverageState() {
            startOutlineQueue(coverage: coverage, render: false)
        }
        #else
        startOutlineQueue(coverage: try? glyphs?.coverageState())
        #endif
    }

    private func ensurePipelines(_ plan: RasterPlan) throws {
        let glyphOnly = plan.textPass != nil
        if pdf, pipelines == nil || (!glyphOnly && pipelines?.hasVectorKernels == false) {
            pipelines = try Pipelines.pdf(device: device, glyphOnly: glyphOnly)
        } else if pipelines == nil {
            pipelines = try Pipelines(device: device, glyphOnly: glyphOnly)
        }
    }

    func warm(_ plan: RasterPlan) throws {
        try lock.withLock {
            try ensurePipelines(plan)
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
                    request: RenderRequest? = nil, writableTarget: Bool = false,
                    batchGrowth: [Int: GrowthHint.Batch]? = nil) throws -> AllocationPlan {
        let feedback = lock.withLock { history }
        // A conservative estimate or another scene's high-water mark must
        // never displace a frame that would fit under the original policy.
        let usage = pool.usage
        let available = pool.budget.gpuBytes - (external ? usage.resident : usage.pinned)
        if request?.pageAtlas == .pageLocal,
           plan.batches.contains(where: { ScratchCapacity.Shape($0).hasDensePDFClips }),
           let candidate = try? AllocationPlan(plan, device: device, growth: growth,
               external: external, request: request, history: feedback, writableTarget: writableTarget,
               batchGrowth: batchGrowth, allowGrid: true, densePDFScratch: true), candidate.bytes <= available {
            return candidate
        }
        if let candidate = try? AllocationPlan(plan, device: device, growth: growth,
                external: external, request: request, history: feedback, writableTarget: writableTarget,
                batchGrowth: batchGrowth, allowGrid: true), candidate.bytes <= available {
            return candidate
        }
        glyphCache.clear()
        return try AllocationPlan(plan, device: device, growth: growth, external: external, request: request, writableTarget: writableTarget, batchGrowth: batchGrowth)
    }

    private func encode(_ work: MetalWork, plan: RasterPlan, allocation: AllocationPlan,
                        command: any MTLCommandBuffer) throws -> Submission {
        try lock.withLock {
            try ensurePipelines(plan)
            if allocation.grid != nil {
                _ = try pipelines?.pdfPageState()
            } else if allocation.monoTile {
                _ = try pipelines?.glyphCompute("pdf_mono_tile")
            } else if !plan.atlases.isEmpty {
                _ = try pipelines?.atlasState(format: plan.glyphFormat)
            }
            if plan.textPass == nil, !allocation.directPDF, let request = allocation.request {
                _ = try pipelines?.outputState(request.format)
            }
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
            lock.withLock { started = true }
            MVGFrameTrace.current?.mark(.encode)
            MVGFrameTrace.current?.committing()
            MVGFrameTrace.measure(.commitCPU) { command.commit() }
            record.submitted()
            return (record, output)
        } catch {
            pool.finish(allocation.bytes, submitted: false)
            throw error
        }
    }
}
