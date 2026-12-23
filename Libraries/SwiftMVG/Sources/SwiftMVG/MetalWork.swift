import Foundation
import Metal

extension MVGError {
    static func convert(_ error: Error) -> Error {
        guard let vector = error as? VectorError else { return error }
        switch vector {
        case .allocation, .capacityExceeded, .invalidSize, .invalidClip: return MVGError.capacityExceeded
        case .invalidPaint: return MVGError.invalidResource
        case .invalidGeometry: return MVGError.invalidGeometry
        case .missingKernel, .unavailable: return MVGError.unsupportedFeature
        case .gpu: return MVGError.gpuFailure
        }
    }
}

struct AllocationPlan {
    let arenas: [Arena]
    let palettes: [Surface]
    let bytes: Int
    let outputBytes: Int

    init(_ plan: RasterPlan, device: any MTLDevice, growth: Int, external: Bool) throws {
        // Heap suballocations can be smaller than standalone shared allocations.
        func aligned(_ n: Int) throws -> Int {
            let mask = Int(getpagesize()) - 1
            guard n > 0, n <= Int.max - mask else { throw MVGError.capacityExceeded }
            return (n + mask) & ~mask
        }
        func size(_ surface: Surface) throws -> Int {
            let n = device.heapTextureSizeAndAlign(descriptor: surface.descriptor).size
            return try aligned(n)
        }
        let output = external ? 0 : try size(plan.output)
        var total = output
        func add(_ n: Int) throws {
            guard n > 0, n <= Int.max - total else { throw MVGError.capacityExceeded }
            total += n
        }
        for surface in plan.surfaces { try add(size(surface)) }
        var scratch = [Arena]()
        var tables = [Surface]()
        for batch in plan.batches {
            let arena = try batch.arena(growth: growth)
            guard arena.length <= device.maxBufferLength else { throw MVGError.capacityExceeded }
            let bytes = device.heapBufferSizeAndAlign(length: arena.length, options: .storageModeShared).size
            try add(aligned(bytes))
            let palette = Surface(width: 512, height: max(1, batch.encoding.ramps.count / 512))
            try add(size(palette))
            scratch.append(arena)
            tables.append(palette)
        }
        bytes = total
        outputBytes = output
        arenas = scratch
        palettes = tables
    }
}

/// All allocations, uploads and pipeline checks precede the first encoder.
/// No command buffer is retained by its own completion record.
final class MetalWork: @unchecked Sendable {
    let scratch: [any MTLBuffer]
    let offsets: [Int]
    let textures: [any MTLTexture]
    let palettes: [any MTLTexture]
    let output: any MTLTexture
    let outputCharge: Int
    let unused: Int
    let temporary: Int
    let hint: GrowthHint
    let growth: Int

    init(device: any MTLDevice, plan: RasterPlan, allocation: AllocationPlan,
         target: (any MTLTexture)?, hint: GrowthHint, growth: Int) throws {
        var remaining = allocation.bytes
        // Some simulator drivers report allocatedSize == 0. Never interpret
        // unavailable allocation telemetry as free resident GPU memory.
        var hasMeasurements = true
        func charge(_ n: Int) throws {
            guard n >= 0, n <= remaining else { throw MVGError.capacityExceeded }
            if n == 0 { hasMeasurements = false }
            remaining -= n
        }
        func make(_ surface: Surface) throws -> any MTLTexture {
            guard let texture = device.makeTexture(descriptor: surface.descriptor) else {
                throw MVGError.capacityExceeded
            }
            try charge(texture.allocatedSize)
            try surface.upload?.upload(to: texture)
            return texture
        }
        output = try target ?? make(plan.output)
        if target == nil && output.allocatedSize > allocation.outputBytes { throw MVGError.capacityExceeded }
        textures = try plan.surfaces.map(make)
        var buffers = [any MTLBuffer]()
        var tables = [any MTLTexture]()
        for (i, arena) in allocation.arenas.enumerated() {
            let encoding = plan.batches[i].encoding
            guard let buffer = device.makeBuffer(length: arena.length, options: .storageModeShared) else {
                throw MVGError.capacityExceeded
            }
            try charge(buffer.allocatedSize)
            arena.upload(encoding, to: buffer.contents())
            buffers.append(buffer)
            let palette = try make(allocation.palettes[i])
            if !encoding.ramps.isEmpty {
                encoding.ramps.withUnsafeBytes {
                    palette.replace(region: MTLRegionMake2D(0, 0, 512, palette.height), mipmapLevel: 0,
                                    withBytes: $0.baseAddress!, bytesPerRow: 512 * 4)
                }
            }
            tables.append(palette)
        }
        scratch = buffers
        palettes = tables
        offsets = allocation.arenas.map { $0.offset(.bump) }
        unused = hasMeasurements ? remaining : 0
        outputCharge = target == nil && output.allocatedSize > 0 ? output.allocatedSize : allocation.outputBytes
        temporary = allocation.bytes - unused - outputCharge
        self.hint = hint
        self.growth = growth
    }

    var overflow: Bool {
        for (buffer, offset) in zip(scratch, offsets) {
            if buffer.contents().load(fromByteOffset: offset, as: UInt32.self) != 0 {
                hint.increase(after: growth)
                return true
            }
        }
        return false
    }

    func encode(_ plan: RasterPlan, allocation: AllocationPlan, command: any MTLCommandBuffer,
                pipelines: inout Pipelines) throws {
        for (i, batch) in plan.batches.enumerated() {
            try allocation.arenas[i].encode(command, pipelines: &pipelines, scratch: scratch[i],
                                            output: batch.target == -1 ? output : textures[batch.target],
                                            palette: palettes[i], previous: batch.previous.map { textures[$0] },
                                            images: batch.inputs.map { textures[$0] }, antialiasing: batch.aa)
        }
    }
}

final class GrowthHint: @unchecked Sendable {
    private let lock = NSLock()
    private var factor = 1
    var value: Int { lock.withLock { factor } }
    func increase(after growth: Int) { lock.withLock { factor = max(factor, min(64, growth * 2)) } }
}
