import Foundation
import Metal

public enum VectorError: Error, Equatable {
    case unavailable, allocation, invalidSize, invalidGeometry, invalidPaint, invalidClip
    case missingKernel(String)
    case capacityExceeded
    case gpu(String)
}

struct Pipelines {
    let states: [String: MTLComputePipelineState]

    // Compile each original translation unit separately. Several kernels declare
    // constants with the same names and different values. The CLI SwiftPM build
    // copies the same sources as Xcode, with no external metallib dependency.
    init(device: MTLDevice) throws {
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
        var states: [String: MTLComputePipelineState] = [:]
        let files = try FileManager.default.contentsOfDirectory(atPath: folder.path)
        for file in files.sorted() where file.hasSuffix(".metal") {
            var seen = Set<String>()
            let library = try device.makeLibrary(source: expand(file, seen: &seen), options: nil)
            for name in library.functionNames where !name.hasPrefix("fine_msaa") {
                guard let function = library.makeFunction(name: name) else {
                    throw VectorError.missingKernel(name)
                }
                states[name] = try device.makeComputePipelineState(function: function)
            }
        }
        self.states = states
    }
}
