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

// Heap suballocations can be smaller than standalone shared allocations.
func pageAlignedAllocation(_ n: Int) throws -> Int {
    let mask = Int(getpagesize()) - 1
    guard n > 0, n <= Int.max - mask else { throw MVGError.capacityExceeded }
    return (n + mask) & ~mask
}

/// One 16-byte head per cell followed by 16-byte entries. Limit the
/// coordinate range and node count before allocating or narrowing to short.
struct PDFGlyphGrid {
    let columns, cells, length: Int

    init?(_ plan: RasterPlan) {
        guard let text = plan.textPass, text.paper.value == SIMD4<Float>(repeating: 1),
              plan.output.width <= 4096, plan.output.height <= 4096,
              (1...8).contains(plan.atlases.count) else { return nil }
        columns = (plan.output.width + 31) / 32
        cells = columns * ((plan.output.height + 31) / 32)
        var count = cells
        for atlas in plan.atlases {
            let page = atlas.page
            guard page.pageLocal, !page.color, page.bounds == page.bounds.integral else { return nil }
            for glyph in page.instances {
                let d = glyph.destination
                guard glyph.tint == SIMD4<Float>(0, 0, 0, 1),
                      abs(d.x) <= 8192, abs(d.y) <= 8192,
                      d.x.rounded() == d.x, d.y.rounded() == d.y,
                      d.z > 0, d.w > 0, d.z <= 128, d.w <= 128 else { return nil }
                // At most ceil((extent + 31) / 32) cells along each axis.
                count += ((Int(d.z) + 62) / 32) * ((Int(d.w) + 62) / 32)
                guard count <= Int16.max else { return nil }
            }
        }
        length = count * MemoryLayout<SIMD8<Int16>>.stride
    }

    func upload(_ buffer: any MTLBuffer, plan: RasterPlan, text: DirectText, instances: [any MTLBuffer]) {
        let entries = buffer.contents().bindMemory(to: SIMD8<Int16>.self, capacity: length / 16)
        entries.initialize(repeating: .zero, count: cells)
        var next = cells
        // Prepend back to front so the pixel shader visits glyphs in draw order.
        for i in plan.atlases.indices.reversed() {
            let page = plan.atlases[i].page, clip = text.scissors[i]
            let originX = Int(page.bounds.minX), originY = Int(page.bounds.minY)
            let glyphs = instances[i].contents().assumingMemoryBound(to: GlyphInstance.self)
            for j in page.instances.indices.reversed() {
                let glyph = glyphs[j], d = glyph.destination
                let x = originX + Int(d.x), y = originY + Int(d.y)
                let left = max(clip.x, x), top = max(clip.y, y)
                let right = min(clip.x + clip.width, x + Int(d.z))
                let bottom = min(clip.y + clip.height, y + Int(d.w))
                guard left < right, top < bottom else { continue }
                var entry = SIMD8<Int16>(Int16(left), Int16(top), Int16(right), Int16(bottom),
                    Int16(Int(glyph.source.x) - x), Int16(Int(glyph.source.y) - y), Int16(i), 0)
                for row in (top / 32)...((bottom - 1) / 32) {
                    for col in (left / 32)...((right - 1) / 32) {
                        let head = row * columns + col
                        entry[7] = entries[head][0]
                        entries[next] = entry
                        entries[head][0] = Int16(next)
                        next += 1
                    }
                }
            }
        }
    }
}

struct AllocationPlan {
    let grid: PDFGlyphGrid?
    let arenas: [Arena]
    let sharedLength: Int?
    let palettes: [Surface]
    let bytes: Int
    let outputBytes: Int
    let request: RenderRequest?
    let destination: MTLTextureDescriptor?
    let linearStride: Int?
    let working: Surface
    let directPDF: Bool
    let monoTile: Bool

    let history: ScratchHistory?

    init(_ plan: RasterPlan, device: any MTLDevice, growth: Int, external: Bool,
         request: RenderRequest? = nil, history: ScratchHistory? = nil, writableTarget: Bool = false,
         batchGrowth: [Int: GrowthHint.Batch]? = nil, allowGrid: Bool = false,
         densePDFScratch: Bool = false) throws {
        self.history = history
        func size(_ surface: Surface) throws -> Int {
            let n = device.heapTextureSizeAndAlign(descriptor: surface.descriptor).size
            return try pageAlignedAllocation(n)
        }
        self.request = request
        // The sRGB resolve is an identity copy. Metal maps RGBA writes to
        // BGRA storage, so the final fine pass can own the published texture.
        // Mixed EPUB pages also end with an opaque or premultiplied sRGB
        // surface. Keep externally supplied targets on their original path.
        let outlinePage = !external && (request?.pageAtlas == .outlines || request?.pageAtlas == .quarterPixelOutlines)
        let pdfPage = (!external || writableTarget) && request?.pageAtlas == .pageLocal
        directPDF = (pdfPage || outlinePage) && request?.output == .sRGB
            && request?.format == .bgra8Unorm && plan.textPass == nil
        monoTile = !external && request?.pageAtlas == .pageLocal && request?.format == .bgra8Unorm
            && request?.output == .sRGB && plan.monoTileEligible
        #if os(macOS)
        // The budget retry omits the optional index and uses instanced draws.
        grid = !monoTile && allowGrid && !external && request?.pageAtlas == .pageLocal
            && request?.format == .bgra8Unorm && request?.output == .sRGB ? plan.pdfGrid : nil
        #else
        grid = nil
        #endif
        let surface = plan.output
        let output: Int
        if let request {
            guard plan.wide == (request.output != .sRGB) else { throw MVGError.invalidState }
            let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: request.format, width: surface.width,
                                                             height: surface.height, mipmapped: false)
            d.usage = (directPDF || monoTile || grid != nil) ? [.shaderWrite, .shaderRead] : [.renderTarget, .shaderRead]
            d.storageMode = .shared
            destination = d
            // Only the completed, immutable HB text page needs CPU-addressable
            // rows. Keep external targets and general vector surfaces tiled.
            let stride = surface.width * 4
            let length = stride * surface.height
            let tiled = external ? 0 : try pageAlignedAllocation(device.heapTextureSizeAndAlign(descriptor: d).size)
            if !external, plan.textPass != nil, request.format == .bgra8Unorm,
               request.pageAtlas != nil,
               device.hasUnifiedMemory, device.supportsFamily(.apple4),
               length <= device.maxBufferLength,
               stride.isMultiple(of: device.minimumLinearTextureAlignment(for: request.format)) {
                let linear = device.heapBufferSizeAndAlign(length: length, options: .storageModeShared)
                // An optional optimization must never increase frame admission cost.
                linearStride = linear.size > 0 && linear.size <= tiled ? stride : nil
            } else {
                linearStride = nil
            }
            output = tiled
        } else {
            destination = nil
            linearStride = nil
            output = external ? 0 : try size(surface)
        }
        working = surface
        var total = output
        func add(_ n: Int) throws {
            guard n > 0, n <= Int.max - total else { throw MVGError.capacityExceeded }
            total += n
        }
        if plan.textPass != nil {
            guard request?.format == plan.glyphFormat else { throw MVGError.invalidState }
        } else if request != nil && !directPDF {
            try add(size(surface))
        }
        if let grid {
            try add(pageAlignedAllocation(device.heapBufferSizeAndAlign(length: grid.length, options: .storageModeShared).size))
        }
        for (index, surface) in plan.surfaces.enumerated() where plan.maskTextureAliases[index] == nil {
            try add(size(surface))
        }
        for atlas in plan.atlases {
            let bytes = device.heapBufferSizeAndAlign(length: atlas.page.bufferLength, options: .storageModeShared).size
            try add(pageAlignedAllocation(bytes))
            let length = atlas.page.computeLength
            if length > 0 {
                guard length <= device.maxBufferLength else { throw MVGError.capacityExceeded }
                try add(pageAlignedAllocation(device.heapBufferSizeAndAlign(length: length, options: .storageModeShared).size))
            }
        }
        var scratch = [Arena]()
        var tables = [Surface]()
        for (index, batch) in plan.batches.enumerated() {
            let shape = ScratchCapacity.Shape(batch)
            var estimate = history?.capacity(for: shape) ?? .init()
            let pdf = directPDF && history != nil
            if pdf { estimate.tiles = max(estimate.tiles, shape.pdfTiles) }
            if densePDFScratch && pdf {
                let dense = shape.densePDFEstimate
                estimate.tiles = max(estimate.tiles, dense.tiles)
                estimate.dynamicCommands = dense.dynamicCommands
                estimate.required = dense.required
            }
            let retry = batchGrowth.map { $0[index] ?? GrowthHint.Batch() }
            if let retry {
                estimate.blend = max(estimate.blend, retry.blend)
                estimate.required.merge(retry.required)
            }
            let arena = try batch.arena(growth: retry?.factor ?? growth, capacityHint: estimate, compactPDF: pdf,
                                        stages: retry?.flags ?? .max, commandWords: retry?.commands ?? 0)
            guard arena.length <= device.maxBufferLength else { throw MVGError.capacityExceeded }
            let palette = Surface(width: 512, height: max(1, batch.encoding.rampRows), floating: plan.wide)
            try add(size(palette))
            scratch.append(arena)
            tables.append(palette)
        }
        sharedLength = directPDF ? Arena.pack(&scratch, limit: device.maxBufferLength) : nil
        for length in sharedLength.map({ [$0] }) ?? scratch.map(\.length) {
            let bytes = device.heapBufferSizeAndAlign(length: length, options: .storageModeShared).size
            try add(pageAlignedAllocation(bytes))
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
    private let glyphGrid: (any MTLBuffer)?
    private let coverage: [GlyphCompute]
    func publishGlyphs() { for sheet in residentSheets { sheet.publish() } }

    private let residentSheets: [ResidentGlyphSheet]
    private let residentInstances: [ResidentInstances]
    let glyphBuffers: [any MTLBuffer]
    let scratch: [any MTLBuffer]
    private struct Counters {
        let offset: Int
        let blendLimit: Int
        let shape: ScratchCapacity.Shape
    }
    private let counters: [Counters]
    private let history: ScratchHistory?
    let textures: [any MTLTexture]
    let palettes: [any MTLTexture]
    let output: any MTLTexture
    let working: any MTLTexture
    let outputCharge: Int
    let unused: Int
    let temporary: Int
    let hint: GrowthHint
    let growth: Int

    init(device: any MTLDevice, cache: ResidentGlyphCache, pool: ResourcePool, plan: RasterPlan, allocation: AllocationPlan,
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
        if let destination = allocation.destination {
            if let target { output = target }
            else if let stride = allocation.linearStride,
                    let buffer = device.makeBuffer(length: stride * destination.height, options: .storageModeShared),
                    buffer.allocatedSize <= allocation.outputBytes,
                    let texture = buffer.makeTexture(descriptor: destination, offset: 0, bytesPerRow: stride) {
                try charge(buffer.allocatedSize)
                output = texture
            } else {
                guard let texture = device.makeTexture(descriptor: destination) else { throw MVGError.capacityExceeded }
                try charge(texture.allocatedSize)
                output = texture
            }
            working = try plan.textPass == nil && !allocation.directPDF ? make(allocation.working) : output
        } else {
            output = try target ?? make(plan.output)
            working = output
        }
        if target == nil && output.allocatedSize > allocation.outputBytes { throw MVGError.capacityExceeded }
        var sources = [Int: any MTLTexture]()
        var raster = [GlyphCompute]()
        var owners = [ResidentGlyphSheet]()
        var retained = [ResidentInstances]()
        var glyphs = [any MTLBuffer]()
        for atlas in plan.atlases {
            let page = atlas.page
            let binding = try MVGFrameTrace.measure(.upload) {
                if let cached = cache.bind(page, device: device, pool: pool) { return cached }
                return try AtlasBinding.transient(page, texture: make(plan.surfaces[atlas.source]))
            }
            if let owner = binding.owner { owners.append(owner) }
            sources[atlas.source] = binding.texture
            if !binding.jobs.isEmpty {
                let batch = try GlyphCompute(device: device, page: page, binding: binding)
                try charge(batch.buffer.allocatedSize)
                raster.append(batch)
            }
            if let cached = binding.instances {
                MVGFrameTrace.current?.instances(buffered: page.instances.count)
                retained.append(cached)
                glyphs.append(cached.buffer)
                continue
            }
            guard let buffer = device.makeBuffer(length: page.bufferLength, options: .storageModeShared)
            else { throw MVGError.capacityExceeded }
            let dst = buffer.contents().bindMemory(to: GlyphInstance.self, capacity: page.instances.count)
            for i in page.instances.indices {
                let pos = binding.positions[page.indices[i]]
                var instance = page.instances[i]
                instance.source.x = Float(pos.x)
                instance.source.y = Float(pos.y)
                dst[i] = instance
            }
            if let entry = binding.owner?.retain(buffer, for: page) {
                retained.append(entry)
            } else {
                try charge(buffer.allocatedSize)
            }
            glyphs.append(buffer)
        }
        residentInstances = retained
        coverage = raster
        residentSheets = owners
        let shared = Set(plan.maskTextureAliases.values)
        textures = try plan.surfaces.indices.map { index in
            let owner = plan.maskTextureAliases[index] ?? index
            if let texture = sources[owner] { return texture }
            let texture = try make(plan.surfaces[owner])
            if shared.contains(owner) { sources[owner] = texture }
            return texture
        }
        if let grid = allocation.grid, let text = plan.textPass {
            guard let buffer = device.makeBuffer(length: grid.length, options: .storageModeShared) else {
                throw MVGError.capacityExceeded
            }
            try charge(buffer.allocatedSize)
            grid.upload(buffer, plan: plan, text: text, instances: glyphs)
            glyphGrid = buffer
        } else {
            glyphGrid = nil
        }
        glyphBuffers = glyphs
        var buffers = [any MTLBuffer]()
        var tables = [any MTLTexture]()
        for (i, arena) in allocation.arenas.enumerated() {
            let encoding = plan.batches[i].encoding
            let buffer: any MTLBuffer
            if allocation.sharedLength != nil, let shared = buffers.first {
                buffer = shared
            } else {
                guard let storage = device.makeBuffer(length: allocation.sharedLength ?? arena.length,
                                                      options: .storageModeShared) else {
                    throw MVGError.capacityExceeded
                }
                try charge(storage.allocatedSize)
                buffer = storage
            }
            arena.upload(encoding, to: buffer.contents().advanced(by: arena.base))
            buffers.append(buffer)
            let palette = try make(allocation.palettes[i])
            if !encoding.ramps.isEmpty {
                encoding.ramps.withUnsafeBytes {
                    palette.replace(region: MTLRegionMake2D(0, 0, 512, palette.height), mipmapLevel: 0,
                                    withBytes: $0.baseAddress!, bytesPerRow: 512 * encoding.rampStride)
                }
            }
            tables.append(palette)
        }
        scratch = buffers
        palettes = tables
        history = allocation.history
        counters = zip(allocation.arenas, plan.batches).map { arena, batch in
            Counters(offset: arena.base + arena.offset(.bump), blendLimit: Int(arena.config[20]), shape: .init(batch))
        }
        unused = hasMeasurements ? remaining : 0
        let retainedBytes = output.buffer?.allocatedSize ?? output.allocatedSize
        outputCharge = target == nil && retainedBytes > 0 ? retainedBytes : allocation.outputBytes
        temporary = allocation.bytes - unused - outputCharge
        self.hint = hint
        self.growth = growth
    }

    var overflowMask: UInt32 {
        var mask: UInt32 = 0
        var failed = [Int: GrowthHint.Batch]()
        for (index, (buffer, counter)) in zip(scratch, counters).enumerated() {
            // Read only after successful command completion. See Kernels/bump.h.
            let bump = buffer.contents().advanced(by: counter.offset)
            let flags = bump.load(as: UInt32.self)
            guard flags != 0 else { continue }
            mask |= flags
            let tiles = Int(bump.load(fromByteOffset: 3 * 4, as: UInt32.self))
            let blend = Int(bump.load(fromByteOffset: 6 * 4, as: UInt32.self))
            // Coarse failures share a flag, but the independent counters
            // include failed allocations. ptcl excludes the fixed tile prefix.
            var retry = GrowthHint.Batch(flags: flags)
            // Each atomic allocator counts attempted slots, including failed writes.
            // seg_counts is complete on PATH_COUNT failure; segments is still zero.
            if flags & 1 != 0 { retry.required.bins = Int(bump.load(fromByteOffset: 4, as: UInt32.self)) }
            if flags & 2 != 0 { retry.required.tiles = tiles }
            if flags & 4 != 0 { retry.required.lines = Int(bump.load(fromByteOffset: 7 * 4, as: UInt32.self)) }
            if flags & 8 != 0 { retry.required.segments = Int(bump.load(fromByteOffset: 4 * 4, as: UInt32.self)) }
            if flags & 16 != 0 {
                let dynamic = Int(bump.load(fromByteOffset: 2 * 4, as: UInt32.self))
                retry.commands = counter.shape.columns * counter.shape.rows * 64 + dynamic
                retry.blend = blend
            }
            failed[index] = retry
            // STAGE_COARSE also covers command overflow. Do not grow the
            // blend stack unless its own counter exceeded the reservation.
            history?.record(counter.shape, tiles: flags & 2 != 0 ? tiles : 0,
                            blend: flags & 16 != 0 && blend > counter.blendLimit ? blend : 0)
        }
        if mask != 0 { hint.increase(after: growth, failed: failed) }
        return mask
    }

    func encode(_ plan: RasterPlan, allocation: AllocationPlan, command: any MTLCommandBuffer,
                pipelines: inout Pipelines) throws {
        if !coverage.isEmpty {
            let state = try pipelines.coverageState()
            guard let encoder = command.makeComputeCommandEncoder() else { throw MVGError.gpuFailure }
            encoder.label = "MVG glyph coverage"
            encoder.setComputePipelineState(state)
            for batch in coverage {
                batch.encode(encoder)
                MVGFrameTrace.current?.rasterized(batch.count)
            }
            encoder.endEncoding()
        }
        func begin(_ target: any MTLTexture, _ clear: RGBA) throws -> any MTLRenderCommandEncoder {
            let pass = MTLRenderPassDescriptor()
            pass.colorAttachments[0].texture = target
            pass.colorAttachments[0].loadAction = .clear
            let c = clear.value
            pass.colorAttachments[0].clearColor = MTLClearColorMake(Double(c.x), Double(c.y), Double(c.z), Double(c.w))
            pass.colorAttachments[0].storeAction = .store
            guard let encoder = command.makeRenderCommandEncoder(descriptor: pass) else { throw MVGError.gpuFailure }
            return encoder
        }
        func draw(_ i: Int, _ encoder: any MTLRenderCommandEncoder) {
            let atlas = plan.atlases[i]
            var size = SIMD2<Float>(Float(atlas.page.bounds.width), Float(atlas.page.bounds.height))
            var color: UInt32 = (atlas.page.color ? 1 : 0) | (plan.wide ? 2 : 0)
            encoder.setVertexBuffer(glyphBuffers[i], offset: 0, index: 0)
            encoder.setVertexBytes(&size, length: MemoryLayout.size(ofValue: size), index: 1)
            encoder.setFragmentTexture(textures[atlas.source], index: 0)
            encoder.setFragmentBytes(&color, length: 4, index: 0)
            encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4,
                                   instanceCount: atlas.page.instances.count)
        }
        if let text = plan.textPass {
            if let glyphGrid {
                let state = try pipelines.pdfPageState()
                guard let encoder = command.makeComputeCommandEncoder() else { throw MVGError.gpuFailure }
                encoder.setComputePipelineState(state)
                encoder.setBuffer(glyphGrid, offset: 0, index: 0)
                for i in 0..<8 {
                    let source = plan.atlases[min(i, plan.atlases.count - 1)].source
                    encoder.setTexture(textures[source], index: i)
                }
                encoder.setTexture(output, index: 8)
                encoder.dispatchThreadgroups(.init(width: (output.width + 15) / 16, height: (output.height + 7) / 8, depth: 1),
                                             threadsPerThreadgroup: .init(width: 16, height: 8, depth: 1))
                encoder.endEncoding()
                return
            }
            if allocation.monoTile {
                let atlas = plan.atlases[0], clip = text.scissors[0]
                var placement = SIMD4<Int32>(Int32(atlas.page.bounds.minX), Int32(atlas.page.bounds.minY),
                                             Int32(atlas.page.instances.count), 0)
                var bounds = SIMD4<Int32>(Int32(clip.x), Int32(clip.y), Int32(clip.x + clip.width), Int32(clip.y + clip.height))
                let state = try pipelines.glyphCompute("pdf_mono_tile")
                guard let encoder = command.makeComputeCommandEncoder() else { throw MVGError.gpuFailure }
                encoder.setComputePipelineState(state)
                encoder.setBuffer(glyphBuffers[0], offset: 0, index: 0)
                encoder.setBytes(&placement, length: MemoryLayout.size(ofValue: placement), index: 1)
                encoder.setBytes(&bounds, length: MemoryLayout.size(ofValue: bounds), index: 2)
                encoder.setTexture(textures[atlas.source], index: 0)
                encoder.setTexture(output, index: 1)
                encoder.dispatchThreadgroups(.init(width: (output.width + 15) / 16, height: (output.height + 7) / 8, depth: 1),
                                             threadsPerThreadgroup: .init(width: 16, height: 8, depth: 1))
                encoder.endEncoding()
                return
            }
            let state = try pipelines.atlasState(format: plan.glyphFormat)
            let encoder = try begin(output, text.paper)
            encoder.setRenderPipelineState(state)
            for (i, clip) in text.scissors.enumerated() {
                // Instances remain atlas-local, including on a cache hit.
                let b = plan.atlases[i].page.bounds
                encoder.setViewport(.init(originX: b.minX, originY: b.minY, width: b.width,
                                          height: b.height, znear: 0, zfar: 1))
                encoder.setScissorRect(.init(x: clip.x, y: clip.y, width: clip.width, height: clip.height))
                draw(i, encoder)
            }
            encoder.endEncoding()
            return
        }
        for (i, atlas) in plan.atlases.enumerated() {
            let state = try pipelines.atlasState(format: plan.glyphFormat)
            let encoder = try begin(textures[atlas.target], .clear)
            encoder.setRenderPipelineState(state)
            draw(i, encoder)
            encoder.endEncoding()
        }
        for (i, batch) in plan.batches.enumerated() {
            for effect in plan.effects[i] ?? [] {
                try effect.encode(command, textures, &pipelines)
            }
            try allocation.arenas[i].encode(command, pipelines: &pipelines, scratch: scratch[i],
                                            output: batch.target == -1 ? working : textures[batch.target],
                                            palette: palettes[i], previous: batch.previous.map { textures[$0] },
                                            images: batch.inputs.map { textures[$0] }, antialiasing: batch.aa,
                                            serialPDF: allocation.directPDF)
        }
        if !allocation.directPDF, let request = allocation.request {
            let pipeline = try pipelines.outputState(request.format)
            let pass = MTLRenderPassDescriptor()
            pass.colorAttachments[0].texture = output
            pass.colorAttachments[0].loadAction = .dontCare
            pass.colorAttachments[0].storeAction = .store
            guard let encoder = command.makeRenderCommandEncoder(descriptor: pass) else { throw MVGError.gpuFailure }
            var space: UInt32 = request.output == .sRGB ? 0 : (request.output == .linearSRGB ? 1 : 2)
            encoder.setRenderPipelineState(pipeline)
            encoder.setFragmentTexture(working, index: 0)
            encoder.setFragmentBytes(&space, length: 4, index: 0)
            encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
            encoder.endEncoding()
        }
    }
}

final class GrowthHint: @unchecked Sendable {
    private let lock = NSLock()
    private var factor = 1
    var value: Int { lock.withLock { factor } }
    // Transparency groups have independent completion counters. Retrying one
    // overflow must not multiply every successful sibling's reservation.
    struct Batch: Equatable {
        var factor = 1
        var flags: UInt32 = 0
        var commands = 0
        var blend = 0
        var required = ScratchCapacity.GeometryDemand()
    }
    private var batches = [Int: Batch]()
    var snapshot: (factor: Int, batches: [Int: Batch]) { lock.withLock { (factor, batches) } }

    func increase(after growth: Int, failed: [Int: Batch]) {
        lock.withLock {
            let next = min(64, growth * 2)
            factor = max(factor, next)
            for (index, overflow) in failed {
                var batch = batches[index] ?? Batch()
                batch.factor = max(batch.factor, next)
                batch.flags |= overflow.flags
                batch.required.merge(overflow.required)
                batch.commands = max(batch.commands, overflow.commands)
                batch.blend = max(batch.blend, overflow.blend)
                batches[index] = batch
            }
        }
    }
}
