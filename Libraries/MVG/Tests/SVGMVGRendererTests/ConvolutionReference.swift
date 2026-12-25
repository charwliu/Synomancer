import Foundation

/// Pixel oracle for the pinned 500 × 500 convolution fixtures. The input
/// colors, tile phase, filter bounds and tap positions are derived from the
/// fixtures rather than rendered or read from their PNG files.
enum ConvolutionReference {
    private static let directory = "filters/feConvolveMatrix/"
    private static let passthrough: Set<String> = [
        "empty-kernelMatrix.svg", "kernelMatrix-with-not-enough-values.svg",
        "kernelMatrix-with-too-many-values.svg", "no-kernelMatrix.svg",
        "order-with-a-negative-value-1.svg", "order-with-a-negative-value-2.svg",
        "order=0.svg", "targetX=-1.svg", "targetX=3.svg"
    ]
    private static let averaging: [String: Double] = [
        "divisor=0.svg": 0, "bias=-0.5.svg": -0.5, "bias=0.5.svg": 0.5, "bias=9999.svg": 9999,
        "edgeMode=none.svg": 0
    ]
    private static let wrap = "edgeMode=wrap-with-matrix-larger-than-target.svg"
    private static let side = 500
    // SourceGraphic has already composited the two fills in sRGB. Convert
    // the overlapping pixel to linear RGB only when a convolution uses it.
    private static let overlap = SIMD4<Double>(0.75, 0.75, 0.1875, 0.9375)
    private static let linearOverlap = SIMD4<Double>(
        pow((0.8 + 0.055) / 1.055, 2.4) * 0.9375,
        pow((0.8 + 0.055) / 1.055, 2.4) * 0.9375,
        pow((0.2 + 0.055) / 1.055, 2.4) * 0.9375, 0.9375
    )

    static let frame = Data("""
    <svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 200 200">
      <rect x="1" y="1" width="198" height="198" fill="none" stroke="black"/>
    </svg>
    """.utf8)

    static func includes(_ name: String) -> Bool {
        guard name.hasPrefix(directory) else { return false }
        let file = String(name.dropFirst(directory.count))
        return passthrough.contains(file) || averaging[file] != nil || file == wrap
    }

    static func requiresExactPixels(_ name: String) -> Bool {
        name.hasPrefix(directory) && passthrough.contains(String(name.dropFirst(directory.count)))
    }

    static func pixels(_ name: String, over frame: [UInt8]) -> [UInt8]? {
        guard includes(name), frame.count == side * side * 4 else { return nil }
        let file = String(name.dropFirst(directory.count))
        var pixels = frame
        if file == wrap {
            // Filter bounds are [247.25, 280.25) × [10, 490). Its 34-column
            // raster starts at 247. The flipped kernel's lone tap reads x + 9.
            for y in 50..<450 {
                for x in 247..<281 {
                    let tap = 247 + (x + 9 - 247) % 34
                    let source = max(0, min(277.5, Double(tap + 1)) - max(250, Double(tap)))
                    let coverage = min(280.25, Double(x + 1)) - max(247.25, Double(x))
                    let alpha = source * coverage
                    let i = (side * y + x) * 4
                    pixels[i + 1] = UInt8((alpha * 128).rounded())
                    pixels[i + 3] = UInt8((alpha * 255).rounded())
                }
            }
            return pixels
        }

        // The zero-extension fixture explicitly restricts the filter to the
        // target. The other checkerboard fixtures use the default 10% margin.
        let zeroExtension = file == "edgeMode=none.svg"
        let bounds = zeroExtension ? 50..<450 : 10..<490
        let horizontalTaps = zeroExtension ? -5...4 : -1...1
        let verticalTaps = zeroExtension ? 0...0 : -1...1
        let divisor = Double(horizontalTaps.count * verticalTaps.count)
        let bias = averaging[file]
        for y in bounds {
            for x in bounds {
                let i = (side * y + x) * 4
                guard let bias else {
                    let value = checker(x: x, y: y, linear: false)
                    for channel in 0..<4 {
                        pixels[i + channel] = UInt8((value[channel] * 255).rounded())
                    }
                    continue
                }
                var sum = SIMD4<Double>.zero
                // Equal weights reduce to a mean, including when divisor is zero.
                for dy in verticalTaps {
                    for dx in horizontalTaps {
                        sum += checker(x: x + dx, y: y + dy, linear: true)
                    }
                }
                let average = sum / divisor
                let alpha = unit(average.w + bias)
                guard alpha > 0 else { continue }
                for channel in 0..<3 {
                    let linear = unit(average[channel] / alpha + bias)
                    let srgb = linear <= 0.0031308 ? 12.92 * linear : 1.055 * pow(linear, 1 / 2.4) - 0.055
                    pixels[i + channel] = UInt8((unit(srgb * alpha) * 255).rounded())
                }
                pixels[i + 3] = UInt8((alpha * 255).rounded())
            }
        }
        return pixels
    }

    private static func checker(x: Int, y: Int, linear: Bool) -> SIMD4<Double> {
        guard (50..<450).contains(x), (50..<450).contains(y) else { return .zero }
        let tx = x % 100, ty = y % 100
        let blue = tx < 50 && ty < 50
        let yellow = (25..<75).contains(tx) && (25..<75).contains(ty)
        if yellow {
            if blue { return linear ? linearOverlap : overlap }
            return SIMD4(0.75, 0.75, 0, 0.75)
        }
        return blue ? SIMD4(0, 0, 0.75, 0.75) : .zero
    }

    private static func unit(_ value: Double) -> Double { min(1, max(0, value)) }
}
