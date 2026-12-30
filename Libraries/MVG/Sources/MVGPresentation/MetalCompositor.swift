import MetalKit
import MVG

/// A transparent surface with ordered, full-texture replacements. Destinations
/// are in top-left device pixels and may extend beyond the drawable.
/// Keep the backing tiles alive through GPU completion, even when superseded.
@_spi(Reader) public protocol MVGTextureFrame: Sendable {
    var size: CGSize { get }
    func forEachTexture(_ visit: (any MTLTexture, CGRect) throws -> Void) throws
}

@_spi(Reader) public final class MVGMetalCompositor: Sendable {
    private let queue: any MTLCommandQueue
    private enum Pipeline {
        case render(any MTLRenderPipelineState)
        #if os(macOS)
        case compute(clear: any MTLComputePipelineState, composite: any MTLComputePipelineState)
        #endif
    }
    private let pipeline: Pipeline

    public init(device: any MTLDevice, preferCompute: Bool = true) throws {
        guard let queue = device.makeCommandQueue(maxCommandBufferCount: 3) else { throw MVGSurfaceError.unavailable }
        self.queue = queue
        let library = try device.makeDefaultLibrary(bundle: .module)
        #if os(macOS)
        if preferCompute, device.supportsFamily(.apple4) || device.supportsFamily(.mac2),
           let clear = library.makeFunction(name: "page_clear"),
           let composite = library.makeFunction(name: "page_composite"),
           let clearState = try? device.makeComputePipelineState(function: clear),
           let compositeState = try? device.makeComputePipelineState(function: composite) {
            pipeline = .compute(clear: clearState, composite: compositeState)
            return
        }
        #endif
        let descriptor = MTLRenderPipelineDescriptor()
        descriptor.colorAttachments[0].pixelFormat = .bgra8Unorm
        descriptor.vertexFunction = library.makeFunction(name: "page_vertex")
        descriptor.fragmentFunction = library.makeFunction(name: "page_pixel")
        pipeline = .render(try device.makeRenderPipelineState(descriptor: descriptor))
    }

    public enum MVGSurfaceError: Error { case unavailable }

    public func encode(_ frame: some MVGTextureFrame, into target: any MTLTexture) throws -> any MTLCommandBuffer {
        guard target.device === queue.device, target.pixelFormat == .bgra8Unorm,
              frame.size == CGSize(width: target.width, height: target.height),
              let buffer = queue.makeCommandBuffer() else { throw MVGSurfaceError.unavailable }
        switch pipeline {
        #if os(macOS)
        case let .compute(clear, composite):
            try encodeCompute(frame, into: target, buffer: buffer, clear: clear, composite: composite)
        #endif
        case let .render(state):
            try encodeRender(frame, into: target, buffer: buffer, pipeline: state)
        }
        buffer.addCompletedHandler { _ in withExtendedLifetime(frame) {} }
        return buffer
    }

    #if os(macOS)
    public var usesCompute: Bool {
        if case .compute = pipeline { return true }
        return false
    }

    private func encodeCompute(_ frame: some MVGTextureFrame, into target: any MTLTexture,
                               buffer: any MTLCommandBuffer, clear: any MTLComputePipelineState,
                               composite: any MTLComputePipelineState) throws {
        guard !target.isFramebufferOnly, target.usage.isEmpty || target.usage.contains(.shaderWrite),
              let encoder = buffer.makeComputeCommandEncoder() else { throw MVGSurfaceError.unavailable }
        defer { encoder.endEncoding() }
        func dispatch(_ state: any MTLComputePipelineState, _ width: Int, _ height: Int) {
            let w = state.threadExecutionWidth
            let h = min(8, state.maxTotalThreadsPerThreadgroup / w)
            encoder.dispatchThreads(MTLSize(width: width, height: height, depth: 1),
                                    threadsPerThreadgroup: MTLSize(width: w, height: h, depth: 1))
        }
        encoder.setComputePipelineState(clear)
        encoder.setTexture(target, index: 0)
        dispatch(clear, target.width, target.height)
        encoder.setComputePipelineState(composite)
        encoder.setTexture(target, index: 1)
        try frame.forEachTexture { texture, destination in
            try validate(texture, destination, target)
            // Round both sides at pixel centres, including clipped preview tiles.
            func edge(_ value: CGFloat, _ limit: Int) -> Int {
                Int(min(CGFloat(limit), max(0, ceil(value - 0.5))))
            }
            let x = edge(destination.minX, target.width)
            let y = edge(destination.minY, target.height)
            let width = edge(destination.maxX, target.width) - x
            let height = edge(destination.maxY, target.height) - y
            guard width > 0, height > 0 else { return }
            var origin = SIMD2<UInt32>(UInt32(x), UInt32(y))
            var rect = SIMD4<Float>(Float(destination.minX), Float(destination.minY),
                                    Float(destination.width), Float(destination.height))
            encoder.setTexture(texture, index: 0)
            encoder.setBytes(&origin, length: MemoryLayout.size(ofValue: origin), index: 0)
            encoder.setBytes(&rect, length: MemoryLayout.size(ofValue: rect), index: 1)
            dispatch(composite, width, height)
        }
    }
    #endif

    private func encodeRender(_ frame: some MVGTextureFrame, into target: any MTLTexture,
                              buffer: any MTLCommandBuffer, pipeline: any MTLRenderPipelineState) throws {
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = target
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 0)
        pass.colorAttachments[0].storeAction = .store
        guard let encoder = buffer.makeRenderCommandEncoder(descriptor: pass) else { throw MVGSurfaceError.unavailable }
        encoder.setRenderPipelineState(pipeline)
        let sx = 2 / frame.size.width, sy = -2 / frame.size.height
        defer { encoder.endEncoding() }
        try frame.forEachTexture { texture, destination in
            try validate(texture, destination, target)
            var rect = SIMD4<Float>(Float(destination.minX * sx - 1), Float(destination.minY * sy + 1),
                                    Float(destination.width * sx), Float(destination.height * sy))
            encoder.setVertexBytes(&rect, length: MemoryLayout.size(ofValue: rect), index: 0)
            encoder.setFragmentTexture(texture, index: 0)
            encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
        }
    }

    private func validate(_ texture: any MTLTexture, _ rect: CGRect, _ target: any MTLTexture) throws {
        guard texture.device === queue.device, texture !== target, texture.textureType == .type2D,
              !texture.isFramebufferOnly, texture.usage.isEmpty || texture.usage.contains(.shaderRead),
              rect.size.width > 0, rect.size.height > 0,
              rect.minX.isFinite, rect.minY.isFinite, rect.maxX.isFinite, rect.maxY.isFinite else {
            throw MVGSurfaceError.unavailable
        }
    }
}

/// Both readers submit the ordered replacement stack. A source clipped to
/// the viewport still maps the entire texture at its original pixel phase.
@_spi(Reader) extension MVGPresentationFrame: MVGTextureFrame {
    public var size: CGSize { viewport.bounds.rect.size }

    public func forEachTexture(_ visit: (any MTLTexture, CGRect) throws -> Void) throws {
        for (placement, item) in zip(viewport.placements, content) {
            guard case .tile(let tile) = item, placement.operation == .replace else {
                throw MVGError.invalidGeometry
            }
            let source = placement.source.rect
            let projection = placement.projectedDestination
            let sx = projection.width / source.width
            let sy = projection.height / source.height
            let region = tile.region.rect
            let full = CGRect(x: projection.minX + (region.minX - source.minX) * sx,
                              y: projection.minY + (region.minY - source.minY) * sy,
                              width: region.width * sx, height: region.height * sy)
            try visit(tile.texture, full)
        }
    }
}
