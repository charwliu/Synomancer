import Foundation

/// Analytic pixels for the fixed 500 × 500 fixtures. Only the frame is
/// drawn by the renderer being tested.
enum ResvgPixelReference: String {
    case maskedBackdrop = "filters/enable-background/with-mask.svg"
    case largeSaturation = "filters/feColorMatrix/type=saturate-with-a-large-coefficient.svg"
    case negativeSaturation = "filters/feColorMatrix/type=saturate-with-negative-coefficient.svg"
    case stitchedNoise = "filters/feTurbulence/stitchTiles=stitch.svg"
    case hugeGaussianBlur = "filters/feGaussianBlur/huge-stdDeviation.svg"
    case integerRGBFill = "painting/fill/rgb-int-int-int.svg"

    static let frame = Data("""
    <svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 200 200">
      <rect x="1" y="1" width="198" height="198" fill="none" stroke="black"/>
    </svg>
    """.utf8)
    private static let side = 500
    private static let rectangle = 50..<450
    private static let hugeBlurRegion = 10..<490
    private static let hugeBlurMass: [Double] = {
        // The fixture's sigma is 1,000 user units at 2.5 pixels per unit.
        // Normalize the whole finite kernel, including its transparent input.
        let sigma = 2500.0
        let radius = Int(3 * sigma)
        let weights = (0...radius).map { offset in
            let distance = Double(offset) / sigma
            return exp(-0.5 * distance * distance)
        }
        let total = weights[0] + 2 * weights.dropFirst().reduce(0, +)
        return (0..<side).map { pixel in rectangle.reduce(0) { $0 + weights[abs($1 - pixel)] } / total }
    }()
    private static let saturationWeights = SIMD3(0.213, 0.715, 0.072)
    private static let largeCoefficient = 99_999.0

    func pixels(over frame: [UInt8]) -> [UInt8]? {
        guard frame.count == Self.side * Self.side * 4 else { return nil }
        var pixels = frame
        switch self {
        case .maskedBackdrop:
            // The mask's default object box is the blue rectangle. Its
            // expanded x interval [24, 96] excludes the shifted backdrop.
            // Within the box the grayscale ramp contributes t × (1 - t).
            for y in 50..<225 {
                for x in 50..<225 {
                    let green = x < 200 && y < 200
                    let blue = x >= 75 && y >= 75
                    let t = (Double(x) + 0.5) / Double(Self.side)
                    let a = blue ? t * (1 - t) : 0
                    let i = (Self.side * y + x) * 4
                    pixels[i + 1] = green ? UInt8((128 * (1 - a)).rounded()) : 0
                    pixels[i + 2] = Self.byte(a)
                    pixels[i + 3] = green ? 255 : Self.byte(a)
                }
            }
        case .largeSaturation, .negativeSaturation:
            let scale = self == .largeSaturation ? Self.largeCoefficient : -0.5
            for x in 50..<450 {
                let rgb = Self.saturationInput(at: x)
                let adjusted = Self.saturate(rgb, by: scale)
                let color = SIMD3(Self.byte(Self.encode(adjusted.x)),
                                  Self.byte(Self.encode(adjusted.y)), Self.byte(Self.encode(adjusted.z)))
                for y in 50..<450 {
                    let i = (Self.side * y + x) * 4
                    pixels[i] = color.x
                    pixels[i + 1] = color.y
                    pixels[i + 2] = color.z
                    pixels[i + 3] = 255
                }
            }
        case .stitchedNoise:
            for y in 100..<400 {
                for x in 100..<400 {
                    let noise = StitchedNoise.sample(x: x, y: y)
                    let i = (Self.side * y + x) * 4
                    for channel in 0..<3 {
                        pixels[i + channel] = Self.byte(Self.encode(noise[channel]) * noise.w)
                    }
                    pixels[i + 3] = Self.byte(noise.w)
                }
            }
        case .hugeGaussianBlur:
            for y in Self.hugeBlurRegion {
                for x in Self.hugeBlurRegion {
                    let alpha = Self.hugeGaussianAlpha(x: x, y: y)
                    let i = (Self.side * y + x) * 4
                    // A constant seagreen source keeps its straight sRGB color.
                    // The Gaussian scales its premultiplied channels by alpha.
                    pixels[i] = UInt8((46 * alpha).rounded())
                    pixels[i + 1] = UInt8((139 * alpha).rounded())
                    pixels[i + 2] = UInt8((87 * alpha).rounded())
                    pixels[i + 3] = Self.byte(alpha)
                }
            }
        case .integerRGBFill:
            for y in Self.rectangle {
                for x in Self.rectangle {
                    let i = (Self.side * y + x) * 4
                    pixels[i] = 0
                    pixels[i + 1] = 128
                    pixels[i + 2] = 0
                    pixels[i + 3] = 255
                }
            }
        }
        return pixels
    }

    static func hugeGaussianAlpha(x: Int, y: Int) -> Double {
        guard hugeBlurRegion.contains(x), hugeBlurRegion.contains(y) else { return 0 }
        return hugeBlurMass[x] * hugeBlurMass[y]
    }

    // At extreme saturation, a one-byte change in the quantized gradient
    // can flip an output channel. Derive its range from the source interval.
    static func allowsSaturationRounding(_ actual: [UInt8], at offset: Int) -> Bool {
        let x = (offset / 4) % side, y = offset / (side * 4)
        guard (50..<450).contains(x), (50..<450).contains(y), actual[offset + 3] == 255 else { return false }
        let lower = saturationInput(at: x, quantizationOffset: -1)
        let upper = saturationInput(at: x, quantizationOffset: 1)
        for channel in 0..<3 {
            var minimum = upper, maximum = lower
            minimum[channel] = lower[channel]
            maximum[channel] = upper[channel]
            let lo = byte(encode(saturate(minimum, by: largeCoefficient)[channel]))
            let hi = byte(encode(saturate(maximum, by: largeCoefficient)[channel]))
            guard (lo...hi).contains(actual[offset + channel]) else { return false }
        }
        return true
    }

    private static func saturate(_ rgb: SIMD3<Double>, by scale: Double) -> SIMD3<Double> {
        let weighted = saturationWeights * rgb
        let gray = SIMD3(repeating: weighted.x + weighted.y + weighted.z)
        return (rgb - gray) * scale + gray
    }

    private static func saturationInput(at x: Int, quantizationOffset: Double = 0) -> SIMD3<Double> {
        let colors = [SIMD3<Double>(204, 0, 204), SIMD3(34, 136, 34), SIMD3(64, 0, 0), SIMD3(160, 160, 255)]
        let stops = [0.0, 0.33, 0.67, 1.0]
        let t = (Double(x) + 0.5 - 50) / 400
        let i = t < stops[1] ? 0 : t < stops[2] ? 1 : 2
        let fraction = (t - stops[i]) / (stops[i + 1] - stops[i])
        let rgb = colors[i] * (1 - fraction) + colors[i + 1] * fraction
        // The filter's source surface quantizes the sRGB ramp before linearization.
        func decode(_ component: Double) -> Double {
            let v = min(255, max(0, component.rounded() + quantizationOffset)) / 255
            return v <= 0.04045 ? v / 12.92 : pow((v + 0.055) / 1.055, 2.4)
        }
        return SIMD3(decode(rgb.x), decode(rgb.y), decode(rgb.z))
    }

    private static func encode(_ value: Double) -> Double {
        let linear = min(1, max(0, value))
        return linear <= 0.0031308 ? 12.92 * linear : 1.055 * pow(linear, 1 / 2.4) - 0.055
    }

    private static func byte(_ v: Double) -> UInt8 { UInt8((255 * min(1, max(0, v))).rounded()) }
}

enum StitchedNoise {
    // SVG seed 0 initializes Park–Miller to 1. These are the unnormalized
    // RGBA vector pairs for lattice indices x,y in 1...4, after permutation.
    // The 120-unit tile fits four periods at the adjusted frequency 1/30.
    private static let cells: [SIMD8<Int16>] = [
        .init(-154, 231, 65, 129, 27, -83, 189, 197), .init(-153, -67, -153, -227, -128, 226, -231, -124),
        .init(-6, 173, 136, -235, -20, 242, 233, -70), .init(-161, 48, 188, 46, 12, 227, -182, 239),
        .init(-177, 221, 222, 95, -44, 151, 215, 131), .init(-206, 98, 248, -96, -203, -62, -73, 113),
        .init(84, 30, -180, 92, 64, -249, 89, 41), .init(-23, 183, 87, 240, -181, 106, -109, 167),
        .init(235, 244, -248, -165, -219, -178, 141, 33), .init(241, -80, -120, -6, -67, 120, 217, 185),
        .init(91, 162, -169, -75, -24, -88, -141, 70), .init(-147, -115, 176, 133, 58, -159, -248, -66),
        .init(-188, -171, 5, 136, 34, 76, 154, -182), .init(-141, -138, 234, -218, -79, 238, 60, 199),
        .init(-109, 179, -181, -218, -112, -124, 119, 168), .init(167, -15, -229, -154, -204, -188, -197, -246)
    ]
    private static let gradients = cells.map { cell in
        (0..<4).map { c in
            let x = Double(cell[2 * c]), y = Double(cell[2 * c + 1])
            return SIMD2(x, y) / hypot(x, y)
        }
    }

    static func sample(x: Int, y: Int) -> SIMD4<Double> {
        // 2.5 device pixels per user unit. Evaluate the four corner basis
        // terms and wrap the corner indices on the opposite edges of the tile.
        sample(latticeX: (Double(x) + 0.5) / 75, latticeY: (Double(y) + 0.5) / 75)
    }

    static func sample(latticeX u: Double, latticeY v: Double) -> SIMD4<Double> {
        let ix = Int(u), iy = Int(v)
        let f = u - Double(ix), g = v - Double(iy)
        let wx = f * f * (3 - 2 * f), wy = g * g * (3 - 2 * g)
        var sum = SIMD4<Double>.zero
        for j in 0...1 {
            for i in 0...1 {
                let weights = (i == 0 ? 1 - wx : wx) * (j == 0 ? 1 - wy : wy)
                let index = ((iy + j - 1) % 4) * 4 + (ix + i - 1) % 4
                for c in 0..<4 {
                    let gradient = gradients[index][c]
                    sum[c] += weights * (gradient.x * (f - Double(i)) + gradient.y * (g - Double(j)))
                }
            }
        }
        return SIMD4(abs(sum.x), abs(sum.y), abs(sum.z), abs(sum.w))
    }
}
