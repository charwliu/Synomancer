import Foundation
import Metal

public enum VectorError: Error, Equatable {
    case unavailable, allocation, invalidSize, invalidGeometry, invalidPaint, invalidClip
    case missingKernel(String)
    case capacityExceeded
    case gpu(String)
}

struct Pipelines {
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
        let name = "glyph_coverage"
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
        func expand(_ file: String, seen: inout Set<String>) throws -> String {
            guard seen.insert(file).inserted else { return "" }
            let text = try String(contentsOf: folder.appendingPathComponent(file), encoding: .utf8)
            var output = ""
            for line in text.split(separator: "\n", omittingEmptySubsequences: false) {
                if line.hasPrefix("#include \""), let header = line.split(separator: "\"").dropFirst().first {
                    output += try expand(String(header), seen: &seen)
                } else if line != "#pragma once" {
                    output += line + "\n"
                }
            }
            return output
        }
        let files = glyphOnly ? ["glyph_atlas.metal"] : try FileManager.default.contentsOfDirectory(atPath: folder.path)
        for file in files.sorted() where file.hasSuffix(".metal") {
            if file == "glyph_atlas.metal", glyphLibrary != nil { continue }
            var seen = Set<String>()
            let library = try device.makeLibrary(source: expand(file, seen: &seen), options: nil)
            if file == "glyph_atlas.metal" { glyphLibrary = library; continue }
            for name in library.functionNames {
                if name.hasPrefix("fine_msaa") {
                    multisampleLibrary = library
                    continue
                }
                guard let function = library.makeFunction(name: name) else {
                    throw VectorError.missingKernel(name)
                }
                states[name] = try device.makeComputePipelineState(function: function)
            }
        }
        hasVectorKernels = !glyphOnly
    }
}
