import CoreGraphics
import Foundation

/// Scalar transfer functions shared by device replay and native redaction.
@_spi(PDFRendering) public struct PDFMaskTransfer: Sendable {
    struct Budget {
        var functions = 4096
        var bytes = 16 << 20
    }

    private enum Body: Sendable {
        case calculator(PDFCalculator)
        case exponential(Double, Double, Double)
        case sampled(Data, Int, Int, [Double], [Double], cubic: Bool)
        case stitched([PDFMaskTransfer], [Double], [Double])
    }

    private let body: Body
    private let domain: [Double]
    private let range: [Double]?

    public private(set) var coverageTable = [Float]()

    static func parse(_ mask: ResourceDict, budget: inout Budget, calculatorBudget: inout Int) throws -> Self? {
        if !has(mask, "TR") || name(mask, "TR") == "Identity" { return nil }
        let source = stream(mask, "TR")
        let fields = try require(dict(mask, "TR") ?? source.flatMap { resourceDictionary($0) }, "mask transfer")
        var result = try Self(fields, source: source, depth: 0, budget: &budget)
        if case .exponential(0, 1, 1) = result.body { return nil }
        // Validate every discrete input before replay. Never substitute an
        // opacity when a calculator branch fails or exhausts the page budget.
        let table = try (0...255).map { i in
            Float(try result.evaluate(Double(i) / 255, budget: &calculatorBudget))
        }
        result.coverageTable = table
        return result
    }

    private init(_ fn: ResourceDict, source: ResourceStream?, depth: Int, budget: inout Budget) throws {
        try Task.checkCancellation()
        guard depth < 8, budget.functions > 0 else { throw PDFUnsupported("mask transfer complexity") }
        budget.functions -= 1
        let bounds = try numbers(list(fn, "Domain"), 2)
        let limits = try has(fn, "Range") ? numbers(list(fn, "Range"), 2) : nil
        guard bounds[0] < bounds[1], depth > 0 || bounds == [0, 1],
              limits.map({ $0[0] <= $0[1] && (depth > 0 || $0 == [0, 1]) }) ?? true else {
            throw PDFUnsupported("mask transfer domain or range")
        }
        domain = bounds
        range = limits
        switch try integer(fn, "FunctionType") {
        case 4:
            guard let source, limits != nil else { throw PDFUnsupported("calculator mask transfer") }
            let code = try decoded(source)
            budget.bytes -= code.count
            guard budget.bytes >= 0 else { throw PDFUnsupported("mask transfer program budget") }
            body = .calculator(try PDFCalculator(code))
        case 2:
            let start = try has(fn, "C0") ? numbers(list(fn, "C0"), 1)[0] : 0
            let end = try has(fn, "C1") ? numbers(list(fn, "C1"), 1)[0] : 1
            var n: CGFloat = 0
            guard resourceNumber(fn, "N", &n), n > 0, n <= 1e6,
                  bounds[0] >= 0, pow(bounds[1], n) < 1e100 else { throw PDFUnsupported("mask transfer exponent") }
            body = .exponential(start, end, n)
        case 0:
            let count = try numbers(list(fn, "Size"), 1)[0]
            let bits = try integer(fn, "BitsPerSample")
            guard let source, let size = Int(exactly: count), size > 0, size <= budget.bytes * 8, let limits,
                  [1, 2, 4, 8, 12, 16, 24, 32].contains(bits) else {
                throw PDFUnsupported("sampled mask transfer")
            }
            let length = (size * bits + 7) / 8
            guard length <= budget.bytes else { throw PDFUnsupported("mask transfer sample budget") }
            budget.bytes -= length
            let bytes = try decoded(source)
            guard bytes.count == length else { throw PDFUnsupported("mask transfer samples") }
            let encode = try has(fn, "Encode") ? numbers(list(fn, "Encode"), 2) : [0, count - 1]
            let decode = try has(fn, "Decode") ? numbers(list(fn, "Decode"), 2) : limits
            body = .sampled(bytes, size, bits, encode, decode, cubic: try PDFSampleAxis.cubic(fn))
        case 3:
            let listOfFunctions = try require(list(fn, "Functions"), "mask transfer functions")
            let count = resourceCount(listOfFunctions)
            guard count > 0, count <= budget.functions else { throw PDFUnsupported("mask transfer function count") }
            let cuts = try [bounds[0]] + numbers(list(fn, "Bounds"), count - 1) + [bounds[1]]
            let encode = try numbers(list(fn, "Encode"), 2 * count)
            var children = [Self]()
            for i in 0..<count {
                guard cuts[i] < cuts[i + 1] else { throw PDFUnsupported("mask transfer bounds") }
                var child: ResourceDict?
                var samples: ResourceStream?
                if resourceStream(listOfFunctions, i, &samples), let samples {
                    child = resourceDictionary(samples)
                } else {
                    resourceDictionary(listOfFunctions, i, &child)
                }
                children.append(try Self(require(child, "mask transfer child"), source: samples,
                                         depth: depth + 1, budget: &budget))
            }
            body = .stitched(children, cuts, encode)
        default: throw PDFUnsupported("mask transfer function")
        }
    }

    func evaluate(_ input: Double, budget: inout Int) throws -> Double {
        min(1, max(0, try value(input, budget: &budget)))
    }

    private func value(_ input: Double, budget: inout Int) throws -> Double {
        let x = min(domain[1], max(domain[0], input))
        let output: Double
        switch body {
        case .calculator(let program):
            output = try program.evaluate(x, outputs: 1, budget: &budget)[0]
        case .exponential(let start, let end, let n):
            output = start + (end - start) * pow(x, n)
        case .sampled(let bytes, let count, let bits, let encode, let decode, let cubic):
            let fraction = (x - domain[0]) / (domain[1] - domain[0])
            let position = min(Double(count - 1), max(0, encode[0] + (encode[1] - encode[0]) * fraction))
            let y = PDFSampleAxis(position, count: count, cubic: cubic).interpolate { bytes.pdfSample($0, bits: bits) }
            output = decode[0] + (decode[1] - decode[0]) * y
        case .stitched(let children, let bounds, let encode):
            // A shared endpoint belongs to the interval on its right.
            var i = 0, high = children.count
            while i + 1 < high {
                let mid = (i + high) / 2
                if x < bounds[mid] { high = mid } else { i = mid }
            }
            let t = (x - bounds[i]) / (bounds[i + 1] - bounds[i])
            output = try children[i].value(encode[2 * i] + t * (encode[2 * i + 1] - encode[2 * i]), budget: &budget)
        }
        guard let range else { return output }
        return min(range[1], max(range[0], output))
    }
}

/// One encoded sample coordinate. Interpolate before Decode and Range,
/// including between rows of a multidimensional function.
struct PDFSampleAxis {
    private let index, last: Int
    private let fraction: Double
    private let spline: Bool

    static func cubic(_ function: ResourceDict) throws -> Bool {
        let order = try has(function, "Order") ? integer(function, "Order") : 1
        guard order == 1 || order == 3 else { throw PDFUnsupported("sample interpolation order") }
        return order == 3
    }

    init(_ position: Double, count: Int, cubic: Bool) {
        index = Int(position)
        last = count - 1
        fraction = position - Double(index)
        spline = cubic && count >= 4
    }

    func interpolate(_ sample: (Int) -> Double) -> Double {
        let a = sample(index)
        guard fraction > 0, index < last else { return a }
        let b = sample(index + 1)
        let t = fraction
        guard spline else { return a + (b - a) * t }
        // Catmull-Rom tangents, extending the outermost sample at each edge.
        let left = (b - sample(max(0, index - 1))) * 0.5
        let right = (sample(min(last, index + 2)) - a) * 0.5
        let delta = b - a
        return a + t * (left + t * (3 * delta - 2 * left - right + t * (left + right - 2 * delta)))
    }
}

extension Data {
    /// Type 0 functions pack components MSB first without padding between
    /// samples. Callers validate the complete table length before lookup.
    func pdfSample(_ index: Int, bits: Int) -> Double {
        let bit = index * bits
        let end = (bit + bits + 7) / 8
        var word: UInt64 = 0
        for i in (bit / 8)..<end { word = (word << 8) | UInt64(self[startIndex + i]) }
        let mask = (UInt64(1) << bits) - 1
        return Double((word >> (end * 8 - bit - bits)) & mask) / Double(mask)
    }
}
