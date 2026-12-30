import Foundation

extension Gradient {
    /// Sample padded sRGB ramps on a top-down pixel grid. Coverage is linear
    /// in the supplied luminosity coefficients, without display color matching.
    @_spi(PDFRendering) public func raster(width: Int, height: Int, pixelsToUser: Affine2D,
                                          luminosity: Double? = nil) throws -> RasterPixels {
        let channels = luminosity == nil ? 4 : 1
        guard spread == .pad, interpolation == .sRGB, let first = stops.first, let last = stops.last,
              stops.allSatisfy({ $0.offset.isFinite }),
              zip(stops, stops.dropFirst()).allSatisfy({ $0.offset <= $1.offset }),
              width > 0, height > 0, width <= Int.max / channels / height,
              (0...1).contains(luminosity ?? 1) else { throw GraphicsValueError.outOfRange }
        let map = try Geometry64.compose(Geometry64.inverse(toUser), pixelsToUser)
        let parameter: (Point2D) -> Double
        switch geometry {
        case .linear(let a, let b):
            let dx = b.x - a.x, dy = b.y - a.y, norm = dx * dx + dy * dy
            guard norm > 0 else { throw GraphicsValueError.outOfRange }
            parameter = { (($0.x - a.x) * dx + ($0.y - a.y) * dy) / norm }
        case .radial(let b, let outer, let a, let inner):
            let dx = b.x - a.x, dy = b.y - a.y, dr = outer - inner
            let k = dr * dr - dx * dx - dy * dy
            guard k > 0, dr > 0, inner >= 0 else { throw GraphicsValueError.outOfRange }
            parameter = { p in
                let x = p.x - a.x, y = p.y - a.y
                let c = x * x + y * y - inner * inner
                if c <= 0 { return 0 }
                let q = dx * x + dy * y + inner * dr
                let root = sqrt(q * q + k * c)
                return q >= 0 ? c / (root + q) : (root - q) / k
            }
        case .sweep: throw GraphicsValueError.outOfRange
        }
        func sample(_ t: Double) -> SIMD4<Double> {
            if t < first.offset { return first.color.channels }
            if t >= last.offset { return last.color.channels }
            var lo = 0, hi = stops.count - 1
            while hi - lo > 1 {
                let mid = (lo + hi) / 2
                if stops[mid].offset <= t { lo = mid } else { hi = mid }
            }
            let a = stops[lo], b = stops[hi]
            let f = (t - a.offset) / (b.offset - a.offset)
            return a.color.channels * (1 - f) + b.color.channels * f
        }
        func byte(_ x: Double) -> UInt8 { UInt8((min(1, max(0, x)) * 255).rounded()) }
        var data = Data(count: width * height * channels)
        try data.withUnsafeMutableBytes { (bytes: UnsafeMutableRawBufferPointer) in
            for y in 0..<height {
                try Task.checkCancellation()
                for x in 0..<width {
                    let t = parameter(try Geometry64.apply(map, to: Point2D(x: Double(x) + 0.5, y: Double(y) + 0.5)))
                    guard t.isFinite else { throw GraphicsValueError.outOfRange }
                    let v = sample(t)
                    let i = (y * width + x) * channels
                    if let luminosity {
                        bytes[i] = byte((0.30 * v.x + 0.59 * v.y + 0.11 * v.z) * v.w * luminosity)
                    } else {
                        for c in 0..<3 { bytes[i + c] = byte(v[c] * v.w) }
                        bytes[i + 3] = byte(v.w)
                    }
                }
            }
        }
        guard let pixels = RasterPixels(width: width, height: height, bytesPerRow: width * channels,
                                        bytes: data, isMask: luminosity != nil) else { throw GraphicsValueError.outOfRange }
        return pixels
    }
}
