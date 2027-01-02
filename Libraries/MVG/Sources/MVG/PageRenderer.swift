import os
import Dispatch
import ObjectiveC
import Metal

extension MVGUsage {
    @_spi(PDFReplay) public static var unavailable: Self {
        .init(cpuBytes: 0, gpuBytes: 0, peakCPUBytes: 0, peakGPUBytes: 0, inFlight: 0)
    }
}

// Metal's shared texture becomes immutable once the completed render is published.
// Host code must not write to a published texture.
final class PageOutput: @unchecked Sendable {
    let texture: any MTLTexture
    private final class Charge {
        let pool: ResourcePool
        let bytes: Int
        init(_ pool: ResourcePool, _ bytes: Int) { self.pool = pool; self.bytes = bytes }
        deinit { pool.releasePinned(bytes) }
    }
    nonisolated(unsafe) private static var key: UInt8 = 0
    private let charge: Charge
    init(_ texture: any MTLTexture, pool: ResourcePool, bytes: Int) {
        self.texture = texture
        charge = Charge(pool, bytes)
    }

    // A client may keep the texture or bind it on another command buffer
    // after releasing the tile. Charge it until Metal releases the last reference.
    func publish() {
        if charge.bytes > 0 {
            objc_setAssociatedObject(texture, &Self.key, charge, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
            // A linear texture can have sibling views in pending submissions.
            if let buffer = texture.buffer {
                objc_setAssociatedObject(buffer, &Self.key, charge, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
            }
        }
    }

    func bind(_ encoder: any MTLRenderCommandEncoder, index: Int) throws {
        guard encoder.device.registryID == texture.device.registryID else { throw MVGError.deviceMismatch }
        guard (0..<128).contains(index) else { throw MVGError.invalidTarget }
        encoder.setFragmentTexture(texture, index: index)
    }
}

/// CPU preparation is serialized. GPU completion suspends the task, leaving
/// the actor available for other windows and tiles.
public actor MVGRenderer {
    private nonisolated let queue = DispatchSerialQueue(label: "MVG.prepare")
    public nonisolated var unownedExecutor: UnownedSerialExecutor { queue.asUnownedSerialExecutor() }
    private var compiler: Compiler
    private let atlas: GlyphAtlasCache
    var atlasStats: (hits: Int, misses: Int) { (atlas.hits + atlas.reused, atlas.misses) }
    func evictAtlas() { atlas.clear(); backend.glyphCache.clear() }
    // Remember overflow feedback when a host prepares the same tile again.
    // No textures or scenes are retained by the hints.
    private struct Key: Hashable {
        let id: UUID
        let sample: PixelRect
        let matrix: [Double]
        let coverage: CoverageSampling
        let text: TextRasterization
        let wide: Bool
    }
    private var hints = [Key: GrowthHint]()
    // One immutable CPU stream per renderer. Never retain the output texture,
    // font atlas, caller's target or per-submission scratch with this entry.
    private var recentVector: (id: UUID, scene: PreparedScene)?

    func evictVectorPreparation() { recentVector = nil }

    func prepareVector(_ scene: CompiledScene, request: RenderRequest) throws -> PreparedScene {
        try Task.checkCancellation()
        if let entry = recentVector, entry.id == scene.listID {
            let previous = entry.scene.request
            if previous.region == request.region, previous.pageToPixels == request.pageToPixels,
               previous.sampling == request.sampling, previous.output == request.output,
               previous.text == request.text, previous.pageAtlas == request.pageAtlas {
                return entry.scene
            }
        }
        // Release the old charge before admission. In-flight work and any
        // prepared scene held by the caller still own their lease.
        recentVector = nil
        let work = try build(scene, options: request.options(), indexed: true, wide: request.output != .sRGB,
                             directText: request.pageAtlas != nil)
        let result = PreparedScene(request: request, work: work, owner: backend.pool)
        if work.plan.surfaces.isEmpty, work.plan.batches.count == 1,
           work.plan.batches[0].encoding.draws.count >= 1024,
           work.plan.storageBytes <= backend.pool.budget.cpuBytes / 4 {
            recentVector = (scene.listID, result)
        }
        return result
    }
    nonisolated let backend: MetalSubmission
    var compilationCount: Int { compiler.compilationCount }

    public init(device: (any MTLDevice)? = MTLCreateSystemDefaultDevice()) throws {
        guard let device else { throw MVGError.deviceMismatch }
        try self.init(device: device, budget: .init(gpuBytes: 512 << 20, inFlight: 3, maxRetries: 6))
    }

    public init(device: any MTLDevice, budget: MVGBudget) throws {
        let metal = try MetalSubmission(device: device, budget: budget)
        backend = metal
        compiler = Compiler(pool: metal.pool)
        atlas = GlyphAtlasCache(pool: metal.pool)
    }

    @_spi(PDFReplay) public nonisolated func startPDFQueue() {
        backend.startPDF()
    }

    @_spi(PDFReplay) public func compilePDF(_ list: DisplayList) throws -> CompiledScene {
        try compileList(list, pageLocal: true)
    }

    // PDFMetalDocument owns the window LRU. A fresh display list has a
    // unique ID, so a second compiler cache would pin evicted recordings.
    package func compilePDFWindow(_ list: DisplayList) throws -> CompiledScene {
        var local = Compiler(pool: backend.pool)
        return try local.compile(list, pageLocal: true)
    }

    @_spi(PDFReplay) public func waitForPDFPipelines() throws {
        _ = try Pipelines.pdf(device: backend.device, glyphOnly: false)
    }

    @_spi(EBook) public nonisolated func prepareOutlineQueue() throws {
        try backend.prepareOutlineQueue()
    }

    @_spi(EBook) public nonisolated func startOutlineQueue() {
        backend.startOutlineQueue()
    }

    public func compile(_ list: DisplayList) async throws -> CompiledScene {
        try compileList(list, pageLocal: false)
    }

    private func compileList(_ list: DisplayList, pageLocal: Bool) throws -> CompiledScene {
        do { return try compiler.compile(list, pageLocal: pageLocal) }
        catch MVGError.busy {
            trim()
            return try compiler.compile(list, pageLocal: pageLocal)
        }
    }

    public func usage() -> MVGUsage { backend.pool.snapshot }

    /// A PDF page owns its display list and font namespace. Drop these
    /// page-local resources together without rebuilding Metal pipelines.
    @_spi(PDFReplay) public func releasePageResources() {
        evictVectorPreparation()
        compiler.trim()
        evictAtlas()
        hints.removeAll()
    }

    public func trim() {
        evictVectorPreparation()
        backend.trim()
        compiler.trim()
        atlas.clear()
        hints.removeAll()
    }

    func build(_ scene: CompiledScene, options: RenderOptions, indexed: Bool?, wide: Bool = false,
               directText: Bool = false) throws -> PreparedWork {
        try Task.checkCancellation()
        try options.validatePage()
        guard let page = scene.storage as? PagePlan else { throw MVGError.invalidResource }
        guard backend.pool.budget.cpuBytes >= MemoryLayout<RasterPlan>.stride + 1024 else {
            throw MVGError.capacityExceeded
        }
        let trace = MVGFrameTrace.current
        let before = (atlas.hits, atlas.misses, atlas.reused, atlas.queries)
        let plan = try RasterPlan(page, options: options, indexed: indexed, atlas: atlas, wide: wide,
                                  cpuLimit: backend.pool.budget.cpuBytes, directText: directText)
        let bytes = plan.storageBytes
        var images = [ObjectIdentifier: RasterImage]()
        for surface in plan.surfaces {
            if let image = surface.upload?.image { images[ObjectIdentifier(image)] = image }
        }
        let lease: CPULease
        do { lease = try backend.pool.retainCPU(bytes, images: images, staging: plan.uploadBytes) }
        catch MVGError.busy {
            trim()
            lease = try backend.pool.retainCPU(bytes, images: images, staging: plan.uploadBytes)
        }
        trace?.instances(positioned: atlas.reused - before.2, queries: atlas.queries - before.3)
        trace?.atlas(hits: atlas.hits - before.0, misses: atlas.misses - before.1,
                     bytes: 0)
        try MVGFrameTrace.measure(.warm) { try backend.warm(plan) }
        try Task.checkCancellation()
        let m = options.pageToPixels
        let key = Key(id: scene.listID, sample: options.sample, matrix: [m.a, m.b, m.c, m.d, m.tx, m.ty],
                      coverage: options.antialiasing, text: options.textRasterization, wide: wide)
        if let hint = hints[key] { return PreparedWork(plan, hint: hint, lease: lease) }
        if hints.count >= 128, let old = hints.keys.first { hints.removeValue(forKey: old) }
        let hint = GrowthHint()
        hints[key] = hint
        return PreparedWork(plan, hint: hint, lease: lease)
    }

    func prepare(_ scene: CompiledScene, options: RenderOptions) async throws -> RasterPreparation {
        do {
            let work = try build(scene, options: options, indexed: nil)
            return RasterPreparation(listID: scene.listID, options: options, sample: options.sample,
                                 deviceID: backend.device.registryID, storage: work)
        } catch { throw MVGError.convert(error) }
    }

    nonisolated func encode(_ scene: RasterPreparation, into texture: any MTLTexture,
                                   commandBuffer: any MTLCommandBuffer) throws -> EncodedRender {
        do { return try backend.external(scene, target: texture, command: commandBuffer) }
        catch { throw MVGError.convert(error) }
    }

    func render(_ list: DisplayList, options: RenderOptions) async throws -> RasterTile {
        let output = try await renderOutput(list, options: options)
        return RasterTile(region: options.region, sample: options.sample) { encoder, index in
            try output.bind(encoder, index: index)
        }
    }

    func renderOutput(_ list: DisplayList, options: RenderOptions, indexed: Bool? = nil, scratchBytes: Int? = nil) async throws -> PageOutput {
        do {
            try options.validatePage()
            let work = try build(compiler.compile(list), options: options, indexed: indexed)
            if var remaining = scratchBytes {
                for surface in work.plan.surfaces {
                    let stride = surface.coverageOnly ? 1 : surface.floating
                        ? (surface.renderTarget || surface.halfPrecision ? 8 : 16) : 4
                    guard surface.height > 0, surface.width <= remaining / stride / surface.height else {
                        throw MVGError.capacityExceeded
                    }
                    remaining -= surface.width * surface.height * stride
                }
            }
            var retries = 0
            while true {
                try Task.checkCancellation()
                let growth = work.hint.value
                let allocation = try backend.allocation(for: work.plan, growth: growth, external: false)
                try await backend.pool.acquire(allocation.bytes, priority: options.priority)
                let (record, output) = try backend.submit(work, allocation: allocation, growth: growth)
                do {
                    try await record.wait(cancellable: false)
                    try Task.checkCancellation()
                    return output
                } catch MVGError.capacityExceeded where retries < backend.pool.budget.maxRetries &&
                    work.hint.value > growth {
                    retries += 1
                }
            }
        } catch {
            try Task.checkCancellation()
            throw MVGError.convert(error)
        }
    }
}

extension RenderOptions {
    // Only accessed after validating the half-open region. Clamp each margin
    // before addition so even Int.max bleed cannot overflow the canvas.
    var sample: PixelRect {
        let x = region.x - min(region.x, bleed)
        let y = region.y - min(region.y, bleed)
        let right = region.x + region.width
        let bottom = region.y + region.height
        return PixelRect(x: x, y: y, width: right + min(canvas.width - right, bleed) - x,
                         height: bottom + min(canvas.height - bottom, bleed) - y)
    }

    func validatePage() throws {
        _ = try pageToPixels.checked()
        guard canvas.x == 0, canvas.y == 0, canvas.width > 0, canvas.height > 0,
              region.x >= 0, region.y >= 0, region.width > 0, region.height > 0,
              region.width <= canvas.width - region.x, region.height <= canvas.height - region.y,
              bleed >= 0, background.validMVGColor else { throw MVGError.invalidTarget }
        guard textAntialiasing != .none
        else { throw MVGError.unsupportedFeature }
        let area = sample
        guard Double(exactly: area.x) != nil, Double(exactly: area.y) != nil else {
            throw MVGError.invalidGeometry
        }
        guard area.width <= 16384, area.height <= 16384
        else { throw MVGError.capacityExceeded }
    }
}

// The synchronous export boundary must not depend on the caller's actor or
// block the cooperative pool waiting for another job on that same pool.
@globalActor private actor BitmapQueue {
    static let shared = BitmapQueue()
    nonisolated let queue = DispatchSerialQueue(label: "MVG.bitmap")
    nonisolated var unownedExecutor: UnownedSerialExecutor { queue.asUnownedSerialExecutor() }
}

extension MVGRenderer {
    package func renderBitmapTile(_ list: DisplayList, request: RenderRequest, scratchBytes: Int) async throws -> RenderedTile {
        let output = try await renderOutput(list, options: request.options(), scratchBytes: scratchBytes)
        return RenderedTile(region: request.region, output: output)
    }

    package nonisolated func bitmapTile(_ list: DisplayList, request: RenderRequest, scratchBytes: Int) throws -> RenderedTile {
        let done = DispatchSemaphore(value: 0)
        let result = OSAllocatedUnfairLock<Result<RenderedTile, Error>?>(initialState: nil)
        Task { @BitmapQueue in
            defer { done.signal() }
            do {
                let tile = try await self.renderBitmapTile(list, request: request, scratchBytes: scratchBytes)
                result.withLock { $0 = .success(tile) }
            } catch {
                result.withLock { $0 = .failure(error) }
            }
        }
        done.wait()
        return try result.withLock { $0! }.get()
    }
}
