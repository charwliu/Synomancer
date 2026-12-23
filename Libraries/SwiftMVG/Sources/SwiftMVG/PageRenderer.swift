import Dispatch
import Metal

// Metal's shared texture becomes immutable once the completed render is published.
// It is only exposed through a synchronous encoder binding.
final class PageOutput: @unchecked Sendable {
    let texture: any MTLTexture
    init(_ texture: any MTLTexture) { self.texture = texture }

    func bind(_ encoder: any MTLRenderCommandEncoder, index: Int) throws {
        guard encoder.device.registryID == texture.device.registryID else { throw MVGError.deviceMismatch }
        guard (0..<128).contains(index) else { throw MVGError.invalidTarget }
        encoder.setFragmentTexture(texture, index: index)
    }
}

/// Serialize compiler cache access and the legacy renderer on a dedicated queue.
/// The synchronous GPU wait never occupies the main actor or a cooperative worker.
public actor MVGRenderer: MVGRendering {
    private nonisolated let queue = DispatchSerialQueue(label: "SwiftMVG.wholePage")
    public nonisolated var unownedExecutor: UnownedSerialExecutor { queue.asUnownedSerialExecutor() }
    private var compiler = Compiler()
    private let device: any MTLDevice
    private var backend: VectorRenderer?
    var compilationCount: Int { compiler.compilationCount }

    public init(device: (any MTLDevice)? = MTLCreateSystemDefaultDevice()) throws {
        guard let device else { throw MVGError.deviceMismatch }
        self.device = device
    }

    public func compile(_ list: DisplayList) async throws -> CompiledScene {
        try compiler.compile(list)
    }

    public func render(_ list: DisplayList, options: RenderOptions) async throws -> RenderedTile {
        let output = try renderOutput(list, options: options)
        return RenderedTile(region: options.region, sample: options.canvas) { encoder, index in
            try output.bind(encoder, index: index)
        }
    }

    func renderOutput(_ list: DisplayList, options: RenderOptions) throws -> PageOutput {
        try Task.checkCancellation()
        try options.validatePage()
        let compiled = try compiler.compile(list)
        guard let plan = compiled.storage as? PagePlan else { throw MVGError.invalidResource }
        do {
            let engine = try backend ?? VectorRenderer(device: device)
            backend = engine
            let replay = PageReplay(engine: engine, options: options)
            let result = try replay.render(plan)
            try Task.checkCancellation()
            return PageOutput(result)
        } catch let error as VectorError {
            switch error {
            case .allocation, .capacityExceeded, .invalidSize: throw MVGError.capacityExceeded
            case .invalidPaint: throw MVGError.invalidResource
            case .invalidGeometry: throw MVGError.invalidGeometry
            case .invalidClip: throw MVGError.capacityExceeded
            case .missingKernel, .unavailable: throw MVGError.unsupportedFeature
            case .gpu: throw MVGError.gpuFailure
            }
        }
    }
}

extension RenderOptions {
    func validatePage() throws {
        _ = try pageToPixels.checked()
        guard canvas.x == 0, canvas.y == 0, canvas.width > 0, canvas.height > 0,
              region.x >= 0, region.y >= 0, region.width > 0, region.height > 0,
              region.width <= canvas.width - region.x, region.height <= canvas.height - region.y,
              bleed >= 0, background.validMVGColor else { throw MVGError.invalidTarget }
        guard region == canvas, bleed == 0, textRasterization != .glyphAtlas, textAntialiasing != .none
        else { throw MVGError.unsupportedFeature }
        guard canvas.width <= 16384, canvas.height <= 16384,
              ((canvas.width + 255) / 256) * ((canvas.height + 255) / 256) <= 256
        else { throw MVGError.capacityExceeded }
    }
}
