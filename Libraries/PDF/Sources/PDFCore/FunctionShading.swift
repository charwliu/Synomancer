import CoreGraphics
import Foundation

/// A Type 1 shading maps a rectangular two-input function through Matrix
/// into shading space. BBox is in shading space, outside that mapping.
extension Interpreter {
    func functionShading(_ fields: Dict, space: PaintSpace, opacity: Double) throws {
        let channels = space.count
        guard [1, 3, 4].contains(channels) else { throw PDFUnsupported("function shading channels") }
        let domain = try has(fields, "Domain") ? numbers(list(fields, "Domain"), 4) : [0, 1, 0, 1]
        let area = try functionArea(domain)
        let transform = try has(fields, "Matrix") ? matrix(numbers(list(fields, "Matrix"), 6)) : .identity
        let ctm = state.ctm
        guard abs(ctm.a * ctm.d - ctm.b * ctm.c) > 1e-12 else { throw PDFUnsupported("shading transform") }
        var bounds = area.applying(transform)
        if has(fields, "BBox") {
            let b = try numbers(list(fields, "BBox"), 4)
            bounds = bounds.intersection(CGRect(x: b[0], y: b[1], width: b[2] - b[0], height: b[3] - b[1]).standardized)
        }
        guard !bounds.isEmpty else { return }
        let page = bounds.applying(ctm).intersection(pageRect)
        guard !page.isEmpty else { return }
        let (grid, sx, sy) = try shadingGrid(page)
        let width = Int(grid.width), height = Int(grid.height)
        meshPixelBudget -= width * height
        guard meshPixelBudget >= 0 else { throw PDFUnsupported("function shading coverage") }
        var functions = [SurfaceFunction]()
        var remaining = 16 << 20
        if let array = list(fields, "Function") {
            guard CGPDFArrayGetCount(array) == channels else { throw PDFUnsupported("function shading array") }
            for i in 0..<channels {
                var source: Stream?
                guard CGPDFArrayGetStream(array, i, &source), let source else {
                    throw PDFUnsupported("function shading component")
                }
                functions.append(try SurfaceFunction(source, channels: 1, remaining: &remaining))
            }
        } else {
            functions = [try SurfaceFunction(require(stream(fields, "Function")), channels: channels, remaining: &remaining)]
        }
        let inverse = ctm.inverted(), local = transform.inverted()
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        var coverage = channels == 4 ? [UInt8](repeating: 0, count: width * height) : []
        for row in 0..<height {
            try Task.checkCancellation()
            let y = (grid.minY + Double(row) + 0.5) / sy
            for column in 0..<width {
                let x = (grid.minX + Double(column) + 0.5) / sx
                let point = CGPoint(x: x, y: y).applying(inverse)
                guard bounds.contains(point) else { continue }
                let p = point.applying(local)
                guard area.contains(p) else { continue }
                var color = SIMD4<Double>.zero
                for i in functions.indices {
                    try functions[i].evaluate(p, into: &color, at: i, budget: &calculatorBudget)
                }
                let index = 4 * (row * width + column)
                for c in 0..<channels {
                    let value: Double
                    if case .profile(let profile) = space { value = profile.clipped(color[c], channel: c) }
                    else { value = min(1, max(0, color[c])) }
                    pixels[index + c] = UInt8((value * 255).rounded())
                }
                if channels == 4 { coverage[index / 4] = 255 }
                else {
                    if channels == 1 {
                        pixels[index + 1] = pixels[index]
                        pixels[index + 2] = pixels[index]
                    }
                    pixels[index + 3] = 255
                }
            }
        }
        if case .profile(let profile) = space {
            try convertMesh(&pixels, coverage: coverage, profile: profile.space)
        }
        try appendShading(pixels, grid: grid, sx: sx, sy: sy, opacity: opacity)
    }
}

private func functionArea(_ ranges: [Double]) throws -> CGRect {
    guard ranges[0] < ranges[1], ranges[2] < ranges[3] else { throw PDFUnsupported("surface domain") }
    return CGRect(x: ranges[0], y: ranges[2], width: ranges[1] - ranges[0], height: ranges[3] - ranges[2])
}

private struct SurfaceFunction {
    enum Body {
        case sampled(Data, bits: Int, width: Int, height: Int, encode: [Double], decode: [Double])
        case calculator(PDFCalculator)
    }
    let input: CGRect
    let limits: [Double]
    let body: Body

    init(_ source: Stream, channels: Int, remaining: inout Int) throws {
        let fn = try require(CGPDFStreamGetDictionary(source))
        input = try functionArea(numbers(list(fn, "Domain"), 4))
        limits = try numbers(list(fn, "Range"), 2 * channels)
        for i in 0..<channels where limits[2 * i] > limits[2 * i + 1] {
            throw PDFUnsupported("surface range")
        }
        let data = try decoded(source)
        remaining -= data.count
        guard remaining >= 0 else { throw PDFUnsupported("surface function bytes") }
        switch try integer(fn, "FunctionType") {
        case 4: body = .calculator(try PDFCalculator(data))
        case 0:
            let size = try numbers(list(fn, "Size"), 2)
            let bits = try integer(fn, "BitsPerSample")
            guard let width = Int(exactly: size[0]), let height = Int(exactly: size[1]),
                  width > 0, height > 0, [1, 2, 4, 8, 12, 16, 24, 32].contains(bits),
                  try !has(fn, "Order") || integer(fn, "Order") == 1,
                  data.count == (width * height * channels * bits + 7) / 8 else {
                throw PDFUnsupported("surface sample grid")
            }
            let encode = try has(fn, "Encode") ? numbers(list(fn, "Encode"), 4) : [0, size[0] - 1, 0, size[1] - 1]
            let decode = try has(fn, "Decode") ? numbers(list(fn, "Decode"), channels * 2) : limits
            body = .sampled(data, bits: bits, width: width, height: height, encode: encode, decode: decode)
        default: throw PDFUnsupported("surface function type")
        }
    }

    func evaluate(_ point: CGPoint, into result: inout SIMD4<Double>, at offset: Int, budget: inout Int) throws {
        let x = min(input.maxX, max(input.minX, point.x)), y = min(input.maxY, max(input.minY, point.y))
        let count = limits.count / 2
        switch body {
        case .calculator(let program):
            let values = try program.evaluate(x, second: y, outputs: count, budget: &budget)
            for c in 0..<count { result[offset + c] = values[c] }
        case .sampled(let bytes, let bits, let width, let height, let encode, let decode):
            let u = (x - input.minX) / input.width, v = (y - input.minY) / input.height
            let px = min(Double(width - 1), max(0, encode[0] + u * (encode[1] - encode[0])))
            let py = min(Double(height - 1), max(0, encode[2] + v * (encode[3] - encode[2])))
            let x0 = Int(px), x1 = min(x0 + 1, width - 1)
            let y0 = Int(py), y1 = min(y0 + 1, height - 1)
            for c in 0..<count {
                func row(_ j: Int) -> Double {
                    let start = j * width * count + c
                    let left = bytes.pdfSample(start + x0 * count, bits: bits)
                    let right = bytes.pdfSample(start + x1 * count, bits: bits)
                    return left + (right - left) * (px - Double(x0))
                }
                let top = row(y0)
                let sample = top + (row(y1) - top) * (py - Double(y0))
                result[offset + c] = decode[2 * c] + sample * (decode[2 * c + 1] - decode[2 * c])
            }
        }
        for c in 0..<count {
            result[offset + c] = min(limits[2 * c + 1], max(limits[2 * c], result[offset + c]))
        }
    }
}
