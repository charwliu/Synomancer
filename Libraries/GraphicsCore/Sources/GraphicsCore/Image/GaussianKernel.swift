import func Darwin.erf
import func Darwin.exp

/// Shared, one-dimensional Gaussian planning for zero-padded image surfaces.
@_spi(Rendering) public enum GaussianKernel {
    private static let sampleLimit = 256_000_000
    private static let bandLimit = 48

    public struct Box: Sendable {
        public let radius: Int
        public let weight: Float
    }

    case direct([Float])
    case summedBoxes([Box])

    public init?(sigma: Double, length: Int, pixels: Int) {
        self.init(sigma: sigma, length: length, referencePixels: pixels, workPixels: pixels)
    }

    /// Select the kernel on the uncropped grid and bound the actual dispatch.
    /// With no work size, return the reference kernel for extent planning.
    public init?(sigma: Double, length: Int, referencePixels: Int, workPixels: Int?) {
        guard sigma.isFinite, sigma > 0, length > 0, referencePixels >= length else { return nil }
        if let workPixels, !(1...referencePixels).contains(workPixels) { return nil }
        let support = (3 * sigma).rounded(.up)
        if sigma <= 256, referencePixels <= Self.sampleLimit / (2 * Int(support) + 1) {
            let weights = (0...Int(support)).map { offset in
                let distance = Double(offset) / sigma
                return Float((8192 * exp(-0.5 * distance * distance)).rounded())
            }
            let total = weights[0] + 2 * weights.dropFirst().reduce(0, +)
            self = .direct(weights.map { $0 / total })
            return
        }

        // Only offsets inside the surface can read nonzero input, but the
        // full Gaussian still determines normalization at transparent edges.
        let radius = support < Double(length - 1) ? Int(support) : length - 1
        let width = radius / Self.bandLimit + 1
        let bands = radius / width + 1
        if let workPixels, workPixels > Self.sampleLimit / (2 * bands + 1) { return nil }
        let normalizedEdge = support.isFinite ? (support + 0.5) / sigma : 3
        let amplitude = (1 / ((2 * Double.pi).squareRoot() * erf(normalizedEdge / 2.0.squareRoot()))) / sigma
        var boxes: [Box] = []
        var outside: Float = 0
        for band in (0..<bands).reversed() {
            let start = band * width
            let end = start + min(width - 1, radius - start)
            let midpoint = (Double(start) + Double(end)) * 0.5 / sigma
            let level = Float(amplitude * exp(-0.5 * midpoint * midpoint))
            let weight = level - outside
            if weight > 0 { boxes.append(Box(radius: end, weight: weight)) }
            outside = level
        }
        self = .summedBoxes(boxes)
    }
}
