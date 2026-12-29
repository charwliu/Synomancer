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
    private static let pdfPage = OSAllocatedUnfairLock(initialState: nil as (any MTLComputePipelineState)?)
    private static let pdfVectors = OSAllocatedUnfairLock(initialState: nil as Pipelines?)

    static func sharedGlyphs(device: any MTLDevice) throws -> Self {
        try glyphs.withLock { entry in
            if let entry, entry.glyphLibrary?.device === device { return entry }
            var result = try Pipelines(device: device, glyphOnly: true)
            _ = try result.coverageState()
            entry = result
            return result
        }
    }

    static func pdf(device: any MTLDevice, glyphOnly: Bool) throws -> Self {
        let base = try sharedGlyphs(device: device)
        if glyphOnly { return base }
        return try pdfVectors.withLock { entry in
            if let entry, entry.glyphLibrary?.device === device { return entry }
            var result = base
            try result.load(device: device, glyphOnly: false)
            _ = try result.atlasState(format: .rgba8Unorm)
            entry = result
            return result
        }
    }

    private(set) var hasVectorKernels = false
    private var states: [String: MTLComputePipelineState] = [:]
    private var multisampleLibrary: MTLLibrary?
    private var glyphLibrary: MTLLibrary?
    private var glyphPipelines = [MTLPixelFormat: MTLRenderPipelineState]()

    private var outputs = [MTLPixelFormat: MTLRenderPipelineState]()

    mutating func outputState(_ format: MTLPixelFormat) throws -> MTLRenderPipelineState {
        if let cached = outputs[format] { return cached }
        guard let library = glyphLibrary else { throw VectorError.missingKernel("tile_fragment") }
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
            if let cached, cached.device === glyphLibrary?.device { return cached }
            var copy = self
            let state = try copy.glyphCompute("pdf_mono_page")
            cached = state
            return state
        }
    }

    mutating func glyphCompute(_ name: String) throws -> MTLComputePipelineState {
        if let state = states[name] { return state }
        guard let function = glyphLibrary?.makeFunction(name: name) else { throw VectorError.missingKernel(name) }
        let state = try function.device.makeComputePipelineState(function: function)
        states[name] = state
        return state
    }

    mutating func atlasState(format: MTLPixelFormat) throws -> MTLRenderPipelineState {
        if let state = glyphPipelines[format] { return state }
        guard let library = glyphLibrary else { throw VectorError.missingKernel("glyph_atlas") }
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
        if !hasVectorKernels, let device = glyphLibrary?.device {
            var expanded = self
            try expanded.load(device: device, glyphOnly: false)
            self = expanded
        }
        if let cached = states[name] { return cached }
        guard let function = multisampleLibrary?.makeFunction(name: name) else {
            throw VectorError.missingKernel(name)
        }
        let state = try function.device.makeComputePipelineState(function: function)
        states[name] = state
        return state
    }

    // Compile each original translation unit separately. Several kernels declare
    // constants with the same names and different values. The CLI SwiftPM build
    // copies the same sources as Xcode, with no external metallib dependency.
    init(device: MTLDevice, glyphOnly: Bool = false) throws {
        try load(device: device, glyphOnly: glyphOnly)
    }

    private mutating func load(device: MTLDevice, glyphOnly: Bool) throws {
        guard let folder = Bundle.module.url(forResource: "Kernels", withExtension: nil) else {
            throw VectorError.missingKernel("Kernels")
        }
        // Scan ASCII directives without splitting every Metal source into
        // Swift Characters. Keep the per-translation-unit include order.
        @Sendable func expand(_ file: String, seen: inout Set<String>, into output: inout [UInt8]) throws {
            guard seen.insert(file).inserted else { return }
            let bytes = try Data(contentsOf: folder.appendingPathComponent(file))
            try bytes.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
                var start = 0
                let include = "#include \"".utf8
                while start <= raw.count {
                    let end = raw[start...].firstIndex(of: 10) ?? raw.count
                    let line = raw[start..<end]
                    if line.starts(with: include), let stop = line.dropFirst(include.count).firstIndex(of: 34) {
                        let header = String(decoding: raw[(start + include.count)..<stop], as: UTF8.self)
                        try expand(header, seen: &seen, into: &output)
                    } else if !line.elementsEqual("#pragma once".utf8) {
                        output.append(contentsOf: line)
                        output.append(10)
                    }
                    start = end + 1
                }
            }
        }
        @Sendable func compile(_ file: String) throws -> MTLLibrary {
            var seen = Set<String>()
            var output = [UInt8]()
            try expand(file, seen: &seen, into: &output)
            return try device.makeLibrary(source: String(decoding: output, as: UTF8.self), options: nil)
        }
        if glyphLibrary == nil { glyphLibrary = try compile("glyph_atlas.metal") }
        guard !glyphOnly else { return }

        // Bound concurrent compiler work on the first page containing paths.
        // Workers build independent translation units and never mutate this cache.
        struct Unit: Sendable {
            var multisample: MTLLibrary?
            var kernels: [String: MTLComputePipelineState] = [:]
        }
        let files = try FileManager.default.contentsOfDirectory(atPath: folder.path)
            .filter { $0.hasSuffix(".metal") && $0 != "glyph_atlas.metal" }.sorted()
        guard !files.isEmpty else { throw VectorError.missingKernel("Kernels") }
        let count = min(4, files.count)
        let results = OSAllocatedUnfairLock(initialState: [Int: Result<Unit, Error>]())
        DispatchQueue.concurrentPerform(iterations: count) { worker in
            let result = Result<Unit, Error> {
                var unit = Unit()
                for index in stride(from: worker, to: files.count, by: count) {
                    let library = try compile(files[index])
                    for name in library.functionNames {
                        if name.hasPrefix("fine_msaa") {
                            unit.multisample = library
                            continue
                        }
                        guard let function = library.makeFunction(name: name) else {
                            throw VectorError.missingKernel(name)
                        }
                        unit.kernels[name] = try device.makeComputePipelineState(function: function)
                    }
                }
                return unit
            }
            results.withLock { $0[worker] = result }
        }
        let units = try results.withLock { items in
            try items.sorted { $0.key < $1.key }.map { try $0.value.get() }
        }
        for unit in units {
            if let library = unit.multisample { multisampleLibrary = library }
            states.merge(unit.kernels) { _, state in state }
        }
        hasVectorKernels = true
    }
}
