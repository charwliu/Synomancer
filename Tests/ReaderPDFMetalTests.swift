import Metal
import CoreGraphics

/// Offscreen comparison only. Never substitutes GPU completion for presentation.
/// Two 512 px tiles from the seam fixture have two extra samples at the join.
@MainActor
final class ReaderPDFMetalTests {
    private let queue: MTLCommandQueue
    private let pipeline: MTLComputePipelineState
    private let inputs: [MTLTexture]
    private let outputs: [MTLTexture]
    private var free: [Int]
    private var pending: UInt32?
    private var submitted: [UInt32] = []
    private var finished = Set<UInt32>()

    private static let shader = """
    #include <metal_stdlib>
    using namespace metal;
    kernel void compose(texture2d<float, access::read> left [[texture(0)]],
                        texture2d<float, access::read> right [[texture(1)]],
                        texture2d<float, access::write> target [[texture(2)]],
                        constant uint& frame [[buffer(0)]],
                        uint2 p [[thread_position_in_grid]]) {
        float3 rgb = p.x < 512 ? left.read(p).rgb : right.read(p - uint2(510, 0)).rgb;
        if (p.y == 380) rgb = mix(rgb, float3(1, 0, 0), 0.5);
        target.write(float4(rgb, float(frame) / 255.0), p);
    }
    """

    private init(device: MTLDevice, images: [CGImage], slots: Int) throws {
        let library = try device.makeLibrary(source: Self.shader, options: nil)
        pipeline = try device.makeComputePipelineState(function: library.makeFunction(name: "compose")!)
        queue = device.makeCommandQueue()!
        func texture(_ width: Int, _ usage: MTLTextureUsage) -> MTLTexture {
            let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba8Unorm,
                                                                      width: width, height: 512, mipmapped: false)
            descriptor.storageMode = .shared
            descriptor.usage = usage
            return device.makeTexture(descriptor: descriptor)!
        }
        inputs = images.map { image in
            precondition(image.width == 514 && image.height == 512)
            let input = texture(image.width, .shaderRead)
            let data = image.dataProvider!.data!
            input.replace(region: MTLRegionMake2D(0, 0, 514, 512), mipmapLevel: 0,
                          withBytes: CFDataGetBytePtr(data)!, bytesPerRow: image.bytesPerRow)
            return input
        }
        outputs = (0..<slots).map { _ in texture(1024, .shaderWrite) }
        free = Array(outputs.indices)
    }

    private func submit(_ frame: UInt32) {
        guard let slot = free.popLast() else { pending = frame; return }
        let command = queue.makeCommandBuffer()!
        let encoder = command.makeComputeCommandEncoder()!
        encoder.setComputePipelineState(pipeline)
        encoder.setTexture(inputs[0], index: 0)
        encoder.setTexture(inputs[1], index: 1)
        encoder.setTexture(outputs[slot], index: 2)
        var value = frame
        encoder.setBytes(&value, length: MemoryLayout<UInt32>.size, index: 0)
        encoder.dispatchThreadgroups(.init(width: 64, height: 64, depth: 1),
                                     threadsPerThreadgroup: .init(width: 16, height: 8, depth: 1))
        encoder.endEncoding()
        command.addCompletedHandler { [weak self] result in
            precondition(result.status == .completed)
            Task { @MainActor in self?.complete(slot, frame: frame) }
        }
        submitted.append(frame)
        command.commit()
    }

    private func complete(_ slot: Int, frame: UInt32) {
        precondition(finished.insert(frame).inserted && !free.contains(slot))
        for y in [180, 380] {
            var pixels = [UInt8](repeating: 0, count: 8)
            pixels.withUnsafeMutableBytes { bytes in
                outputs[slot].getBytes(bytes.baseAddress!, bytesPerRow: 8,
                                       from: MTLRegionMake2D(511, y, 2, 1), mipmapLevel: 0)
            }
            for i in [0, 4] {
                precondition(pixels[i + 3] == UInt8(frame))
                if y == 180 { precondition(pixels[i] < 50) }
                else { precondition(pixels[i] == 255 && (127...128).contains(pixels[i + 1])) }
            }
        }
        free.append(slot)
        if let pending { self.pending = nil; submit(pending) }
    }

    static func run(_ images: [CGImage]) async throws {
        guard let device = MTLCreateSystemDefaultDevice() else {
            print("SKIP Metal offscreen tests: no device")
            return
        }
        for slots in [2, 3] {
            let probe = try ReaderPDFMetalTests(device: device, images: images, slots: slots)
            // Hold the main actor until all slots are leased and a newer final
            // frame has replaced two intermediate updates. No more input follows.
            for frame in 1...UInt32(slots + 3) { probe.submit(frame) }
            precondition(probe.free.isEmpty && probe.submitted.count == slots)
            let deadline = ContinuousClock.now + .seconds(5)
            while probe.finished.count < slots + 1 && ContinuousClock.now < deadline { await Task.yield() }
            let expected = Array(1...UInt32(slots)) + [UInt32(slots + 3)]
            precondition(probe.submitted == expected && probe.finished == Set(expected))
            precondition(probe.free.count == slots && probe.pending == nil)
            let sizes = (probe.inputs + probe.outputs).map { $0.allocatedSize }
            let bytes = sizes.contains(0) ? "unavailable" : String(sizes.reduce(0, +))
            print("Metal offscreen seam and final frame passed, slots", slots, "texture bytes", bytes)
        }
    }
}
