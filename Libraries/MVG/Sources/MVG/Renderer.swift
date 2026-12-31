import Foundation
import Metal

/// Coverage sampling applied to vector boundaries before shading.
public enum Antialiasing: Sendable, CaseIterable {
    case area, msaa4, msaa8, msaa16
}

/// PDF can disable edge antialiasing without adding a case to the public API.
enum CoverageSampling: Sendable, CaseIterable {
    case area, msaa4, msaa8, msaa16, singleSample

    init(_ mode: Antialiasing) {
        switch mode {
        case .area: self = .area
        case .msaa4: self = .msaa4
        case .msaa8: self = .msaa8
        case .msaa16: self = .msaa16
        }
    }

    var kernel: String {
        switch self {
        case .singleSample: "fine_msaa1"
        case .area: "fine_area"
        case .msaa4: "fine_msaa4"
        case .msaa8: "fine_msaa8"
        case .msaa16: "fine_msaa16"
        }
    }
}

/// Owns reusable compute pipelines and a scratch arena. Use one instance per
/// serial rendering context. Render off the UI thread when reading CPU pixels.
public final class VectorRenderer {
    public let device: MTLDevice
    private let queue: MTLCommandQueue
    private var pipelines: Pipelines
    private var scratch: MTLBuffer?
    private var palette: MTLTexture?
    public private(set) var scratchBytes = 0

    public init(device: MTLDevice? = MTLCreateSystemDefaultDevice()) throws {
        guard let device, let queue = device.makeCommandQueue() else { throw VectorError.unavailable }
        self.device = device
        self.queue = queue
        self.pipelines = try Pipelines(device: device)
    }

    public func releaseResources() {
        scratch = nil
        scratchBytes = 0
        palette = nil
    }

    private func texture(_ width: Int, _ height: Int, usage: MTLTextureUsage) throws -> MTLTexture {
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .rgba8Unorm, width: width,
            height: height, mipmapped: false)
        descriptor.storageMode = .shared
        descriptor.usage = usage
        guard let texture = device.makeTexture(descriptor: descriptor) else { throw VectorError.allocation }
        return texture
    }

    public func render(
        _ scene: Scene, width: Int, height: Int, images: [MTLTexture] = [],
        antialiasing: Antialiasing = .area
    ) throws -> MTLTexture {
        try render(scene, width: width, height: height, images: images, coverage: CoverageSampling(antialiasing))
    }

    func render(
        _ scene: Scene, width: Int, height: Int, images: [MTLTexture] = [], coverage: CoverageSampling
    ) throws -> MTLTexture {
        guard (1...16384).contains(width), (1...16384).contains(height),
            ((width + 255) / 256) * ((height + 255) / 256) <= 256
        else { throw VectorError.invalidSize }
        guard images.count <= 64,
            images.allSatisfy({
                $0.device.registryID == device.registryID && $0.textureType == .type2D
                    && ($0.usage.isEmpty || $0.usage.contains(.shaderRead))
                    && [.rgba8Unorm, .bgra8Unorm].contains($0.pixelFormat)
            })
        else { throw VectorError.invalidPaint }
        let encoding = try Encoding(scene, images: images.map { .init(UInt32($0.width), UInt32($0.height)) })
        let output = try texture(width, height, usage: [.shaderRead, .shaderWrite])
        let rows = max(1, encoding.ramps.count / 512)
        if (palette?.height ?? 0) < rows { palette = try texture(512, rows, usage: .shaderRead) }
        guard let palette else { throw VectorError.allocation }
        if !encoding.ramps.isEmpty {
            encoding.ramps.withUnsafeBytes {
                palette.replace(
                    region: MTLRegionMake2D(0, 0, 512, rows), mipmapLevel: 0,
                    withBytes: $0.baseAddress!, bytesPerRow: 512 * 4)
            }
        }
        var growth = 1
        while true {
            let plan = try Arena(
                encoding, width: width, height: height, background: scene.background, growth: growth,
                antialiasing: coverage)
            guard plan.length <= device.maxBufferLength else { throw VectorError.capacityExceeded }
            if scratchBytes < plan.length {
                guard let new = device.makeBuffer(length: plan.length, options: .storageModeShared) else {
                    throw VectorError.allocation
                }
                scratch = new
                scratchBytes = plan.length
            }
            guard let scratch, let command = queue.makeCommandBuffer() else { throw VectorError.allocation }
            plan.upload(encoding, to: scratch.contents())
            try plan.encode(command, pipelines: &pipelines, scratch: scratch, output: output,
                            palette: palette, previous: nil, images: images, antialiasing: coverage)
            command.commit()
            command.waitUntilCompleted()
            guard command.status == .completed else {
                throw VectorError.gpu(String(describing: command.error))
            }
            if scratch.contents().load(fromByteOffset: plan.offset(.bump), as: UInt32.self) == 0 {
                return output
            }
            // The kernels mark failed stages and suppress the dependent writes.
            // Never return a partially rendered texture on overflow.
            guard growth < 64 else { throw VectorError.capacityExceeded }
            growth *= 2
        }
    }
}

extension Arena {
    func encode(_ command: any MTLCommandBuffer, pipelines: inout Pipelines, scratch: any MTLBuffer,
                output: any MTLTexture, palette: any MTLTexture, previous: (any MTLTexture)?,
                images: [any MTLTexture], antialiasing: CoverageSampling, serialPDF: Bool = false) throws {
        // One serial encoder per PDF batch preserves producer/consumer order
        // without reopening an encoder and rebinding the arena for every pass.
        let shared = serialPDF ? command.makeComputeCommandEncoder(dispatchType: .serial) : nil
        defer { shared?.endEncoding() }
        shared?.label = "MVG PDF batch"
        shared?.setBuffer(scratch, offset: base, index: 0)
        for pass in passes {
            let state = try pipelines.state(for: pass.name)
            guard let encoder = shared ?? command.makeComputeCommandEncoder() else { throw VectorError.allocation }
            if shared == nil {
                encoder.label = pass.name
                encoder.setBuffer(scratch, offset: base, index: 0)
            }
            encoder.setComputePipelineState(state)
            let fine = pass.name == antialiasing.kernel
            if fine {
                encoder.setTexture(output, index: 0)
                encoder.setTexture(palette, index: 1)
                encoder.setTexture(previous ?? palette, index: 2)
                for index in 0..<64 {
                    encoder.setTexture(index < images.count ? images[index] : palette, index: index + 3)
                }
            }
            let threads =
                fine ? MTLSize(width: 4, height: 16, depth: 1) : MTLSize(width: 256, height: 1, depth: 1)
            if pass.indirect {
                encoder.dispatchThreadgroups(
                    indirectBuffer: scratch, indirectBufferOffset: base + offset(.indirect),
                    threadsPerThreadgroup: threads)
            } else {
                encoder.dispatchThreadgroups(
                    MTLSize(width: pass.x, height: pass.y, depth: 1),
                    threadsPerThreadgroup: threads)
            }
            if shared == nil { encoder.endEncoding() }
        }
    }
}
