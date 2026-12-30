import Foundation
import Metal
import os

public enum VectorError: Error, Equatable {
    case unavailable, allocation, invalidSize, invalidGeometry, invalidPaint, invalidClip
    case missingKernel(String)
    case capacityExceeded
    case gpu(String)
}

struct Pipelines: Sendable {
    // Keep one device's immutable pipeline states. Each renderer takes
    // a value copy and owns all later specializations, queues and resources.
    private static let glyphs = OSAllocatedUnfairLock(initialState: nil as Pipelines?)
    private static let pdfText = OSAllocatedUnfairLock(initialState: nil as Pipelines?)
    private static let pdfPage = OSAllocatedUnfairLock(initialState: nil as (any MTLComputePipelineState)?)
    private static let pdfVectors = OSAllocatedUnfairLock(initialState: nil as Pipelines?)

    static func sharedGlyphs(device: any MTLDevice) throws -> Self {
        try glyphs.withLock { entry in
            if let entry, entry.library.device === device { return entry }
            var result = try Pipelines(device: device, glyphOnly: true)
            _ = try result.coverageState()
            entry = result
            return result
        }
    }

    static func pdf(device: any MTLDevice, glyphOnly: Bool) throws -> Self {
        let base = try pdfText.withLock { entry -> Self in
            if let entry, entry.library.device === device { return entry }
            var text = try sharedGlyphs(device: device)
            #if os(macOS)
            _ = try text.glyphCompute("pdf_mono_tile")
            #endif
            _ = try text.atlasState(format: .bgra8Unorm)
            entry = text
            return text
        }
        if glyphOnly { return base }
        return try pdfVectors.withLock { entry in
            if let entry, entry.library.device === device { return entry }
            var result = base
            try result.loadVectors()
            _ = try result.atlasState(format: .rgba8Unorm)
            entry = result
            return result
        }
    }

    private(set) var hasVectorKernels = false
    private var states: [String: MTLComputePipelineState] = [:]
    private let library: any MTLLibrary
    private var glyphPipelines = [MTLPixelFormat: MTLRenderPipelineState]()

    private var outputs = [MTLPixelFormat: MTLRenderPipelineState]()

    mutating func outputState(_ format: MTLPixelFormat) throws -> MTLRenderPipelineState {
        if let cached = outputs[format] { return cached }
        let library = self.library
        let d = MTLRenderPipelineDescriptor()
        d.vertexFunction = library.makeFunction(name: "tile_vertex")
        d.fragmentFunction = library.makeFunction(name: "tile_fragment")
        d.colorAttachments[0].pixelFormat = format
        let state = try library.device.makeRenderPipelineState(descriptor: d)
        outputs[format] = state
        return state
    }

    mutating func coverageState() throws -> MTLComputePipelineState {
        try glyphCompute("glyph_coverage")
    }

    // Compile independently of the vector and shared-glyph locks. Small
    // tiles never wait for the full-page specialization.
    func pdfPageState() throws -> MTLComputePipelineState {
        try Self.pdfPage.withLock { cached in
            if let cached, cached.device === library.device { return cached }
            var copy = self
            let state = try copy.glyphCompute("pdf_mono_page")
            cached = state
            return state
        }
    }

    mutating func glyphCompute(_ name: String) throws -> MTLComputePipelineState {
        if let state = states[name] { return state }
        guard let function = library.makeFunction(name: name) else { throw VectorError.missingKernel(name) }
        let state = try function.device.makeComputePipelineState(function: function)
        states[name] = state
        return state
    }

    mutating func atlasState(format: MTLPixelFormat) throws -> MTLRenderPipelineState {
        if let state = glyphPipelines[format] { return state }
        let library = self.library
        let descriptor = MTLRenderPipelineDescriptor()
        descriptor.vertexFunction = library.makeFunction(name: "glyph_vertex")
        descriptor.fragmentFunction = library.makeFunction(name: "glyph_fragment")
        let color = descriptor.colorAttachments[0]!
        color.pixelFormat = format
        color.isBlendingEnabled = true
        color.sourceRGBBlendFactor = .one
        color.sourceAlphaBlendFactor = .one
        color.destinationRGBBlendFactor = .oneMinusSourceAlpha
        color.destinationAlphaBlendFactor = .oneMinusSourceAlpha
        let state = try library.device.makeRenderPipelineState(descriptor: descriptor)
        glyphPipelines[format] = state
        return state
    }

    // Avoid building the two additional pipeline states for area-only clients.
    mutating func state(for name: String) throws -> MTLComputePipelineState {
        // A renderer may start with atlas-only pages and later encounter paths.
        // Publish the expanded set only after all kernels compile successfully.
        if !hasVectorKernels {
            let cached = try Self.pdf(device: library.device, glyphOnly: false)
            states.merge(cached.states) { current, _ in current }
            hasVectorKernels = true
        }
        if let cached = states[name] { return cached }
        guard name.hasPrefix("fine_msaa") else { throw VectorError.missingKernel(name) }
        return try glyphCompute(name)
    }

    // SwiftPM compiles each translation unit and links default.metallib
    // into the target resource bundle for the active SDK.
    init(device: MTLDevice, glyphOnly: Bool = false) throws {
        if glyphOnly {
            library = try device.makeDefaultLibrary(bundle: .module)
        } else {
            self = try Self.pdf(device: device, glyphOnly: false)
        }
    }

    private mutating func loadVectors() throws {
        let library = self.library
        let names = library.functionNames.filter {
            !$0.hasPrefix("fine_msaa") && !$0.hasPrefix("glyph_") &&
            !$0.hasPrefix("pdf_mono_") && $0 != "tile_vertex" && $0 != "tile_fragment"
        }.sorted()
        guard !names.isEmpty else { throw VectorError.missingKernel("default.metallib") }
        let count = min(4, names.count)
        typealias Group = [String: any MTLComputePipelineState]
        let results = OSAllocatedUnfairLock(initialState: [Int: Result<Group, Error>]())
        DispatchQueue.concurrentPerform(iterations: count) { worker in
            let result = Result<Group, Error> {
                var group = Group()
                for index in stride(from: worker, to: names.count, by: count) {
                    let name = names[index]
                    guard let function = library.makeFunction(name: name), function.functionType == .kernel else {
                        throw VectorError.missingKernel(name)
                    }
                    group[name] = try library.device.makeComputePipelineState(function: function)
                }
                return group
            }
            results.withLock { $0[worker] = result }
        }
        let groups = try results.withLock { try $0.values.map { try $0.get() } }
        for group in groups { states.merge(group) { _, state in state } }
        hasVectorKernels = true
    }
}

extension MVGRenderer {
    @_spi(PDFReplay) public static func preparePDFTextPipelines(device: any MTLDevice) throws {
        let text = try Pipelines.pdf(device: device, glyphOnly: true)
        #if os(macOS)
        _ = try text.pdfPageState()
        #endif
    }
}
