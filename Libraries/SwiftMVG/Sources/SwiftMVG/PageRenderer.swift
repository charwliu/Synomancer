import Dispatch
import Metal

// Metal's shared texture becomes immutable once the completed render is published.
// It is only exposed through a synchronous encoder binding.
final class PageOutput: @unchecked Sendable {
    let texture: any MTLTexture
    private let pool: ResourcePool
    private let bytes: Int
    init(_ texture: any MTLTexture, pool: ResourcePool, bytes: Int) {
        self.texture = texture
        self.pool = pool
        self.bytes = bytes
    }
    deinit { pool.releasePinned(bytes) }

    func bind(_ encoder: any MTLRenderCommandEncoder, index: Int) throws {
        guard encoder.device.registryID == texture.device.registryID else { throw MVGError.deviceMismatch }
        guard (0..<128).contains(index) else { throw MVGError.invalidTarget }
        encoder.setFragmentTexture(texture, index: index)
    }
}

/// CPU preparation is serialized. GPU completion suspends the task, leaving
/// the actor available for other windows and tiles.
public actor MVGRenderer: MVGMetalRendering {
    private nonisolated let queue = DispatchSerialQueue(label: "SwiftMVG.prepare")
    public nonisolated var unownedExecutor: UnownedSerialExecutor { queue.asUnownedSerialExecutor() }
    private var compiler = Compiler()
    private let atlas = GlyphAtlasCache()
    var atlasStats: (hits: Int, misses: Int) { (atlas.hits, atlas.misses) }
    func evictAtlas() { atlas.clear() }
    // Remember overflow feedback when a host prepares the same tile again.
    // No textures or scenes are retained by the hints.
    private struct Key: Hashable {
        let id: UUID
        let sample: PixelRect
        let matrix: [CGFloat]
        let coverage: Antialiasing
        let text: TextRasterization
    }
    private var hints = [Key: GrowthHint]()
    nonisolated let backend: MetalSubmission
    var compilationCount: Int { compiler.compilationCount }

    public init(device: (any MTLDevice)? = MTLCreateSystemDefaultDevice()) throws {
        guard let device else { throw MVGError.deviceMismatch }
        try self.init(device: device, budget: .init(residentBytes: 512 << 20, maxInFlight: 3, maxRetries: 6))
    }

    public init(device: any MTLDevice, budget: ResourceBudget) throws {
        backend = try MetalSubmission(device: device, budget: budget)
    }

    public func compile(_ list: DisplayList) async throws -> CompiledScene {
        try compiler.compile(list)
    }

    private func build(_ scene: CompiledScene, options: RenderOptions, indexed: Bool?) throws -> PreparedWork {
        try Task.checkCancellation()
        try options.validatePage()
        guard let page = scene.storage as? PagePlan else { throw MVGError.invalidResource }
        let plan = try RasterPlan(page, options: options, indexed: indexed, atlas: atlas)
        try backend.warm(plan)
        try Task.checkCancellation()
        let m = options.pageToPixels
        let key = Key(id: scene.listID, sample: options.sample, matrix: [m.a, m.b, m.c, m.d, m.tx, m.ty],
                      coverage: options.antialiasing, text: options.textRasterization)
        if let hint = hints[key] { return PreparedWork(plan, hint: hint) }
        if hints.count >= 128, let old = hints.keys.first { hints.removeValue(forKey: old) }
        let hint = GrowthHint()
        hints[key] = hint
        return PreparedWork(plan, hint: hint)
    }

    public func prepare(_ scene: CompiledScene, options: RenderOptions) async throws -> PreparedScene {
        do {
            let work = try build(scene, options: options, indexed: nil)
            return PreparedScene(listID: scene.listID, options: options, sample: options.sample,
                                 deviceID: backend.device.registryID, storage: work)
        } catch { throw MVGError.convert(error) }
    }

    public nonisolated func encode(_ scene: PreparedScene, into texture: any MTLTexture,
                                   commandBuffer: any MTLCommandBuffer) throws -> EncodedRender {
        do { return try backend.external(scene, target: texture, command: commandBuffer) }
        catch { throw MVGError.convert(error) }
    }

    public func render(_ list: DisplayList, options: RenderOptions) async throws -> RenderedTile {
        let output = try await renderOutput(list, options: options)
        return RenderedTile(region: options.region, sample: options.sample) { encoder, index in
            try output.bind(encoder, index: index)
        }
    }

    func renderOutput(_ list: DisplayList, options: RenderOptions, indexed: Bool? = nil) async throws -> PageOutput {
        do {
            try options.validatePage()
            let work = try build(compiler.compile(list), options: options, indexed: indexed)
            var retries = 0
            while true {
                try Task.checkCancellation()
                let growth = work.hint.value
                let allocation = try AllocationPlan(work.plan, device: backend.device, growth: growth, external: false)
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
        guard CGFloat(exactly: area.x) != nil, CGFloat(exactly: area.y) != nil else {
            throw MVGError.invalidGeometry
        }
        guard area.width <= 16384, area.height <= 16384
        else { throw MVGError.capacityExceeded }
    }
}
