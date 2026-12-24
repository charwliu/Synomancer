import Foundation
import GraphicsCore

extension SceneBuilder {
    /// Compile the kernel into sampling order. Invalid shapes leave their input
    /// available for subsequent named references, while oversized kernels fail.
    func convolution(_ attributes: [String: String], map: Affine2D, area: Rect2D?) throws -> SVGConvolution? {
        let maxTaps = 256
        let order: SIMD2<Int>
        if let raw = attributes["order"] {
            let values = try svgNumbers(raw, limit: 2)
            guard let x = values.first, let y = values.last, x >= 1, y >= 1 else { return nil }
            guard x < Double(maxTaps + 1), y < Double(maxTaps + 1) else { throw SVGError.limitExceeded }
            order = .init(Int(x), Int(y))
        } else {
            order = .init(3, 3)
        }
        let count = order.x * order.y
        guard count <= maxTaps else { throw SVGError.limitExceeded }
        let values = try svgNumbers(attributes["kernelMatrix"] ?? "", limit: maxTaps)
        guard values.count == count else { return nil }

        func anchor(_ name: String, dimension: Int) -> Int? {
            guard let raw = attributes[name] else { return dimension / 2 }
            guard let value = Int(raw.trimmingCharacters(in: .whitespacesAndNewlines)),
                  (0..<dimension).contains(value) else { return nil }
            return value
        }
        guard let x = anchor("targetX", dimension: order.x), let y = anchor("targetY", dimension: order.y)
        else { return nil }

        func number(_ name: String) -> Double? {
            guard let value = attributes[name].flatMap({
                Double($0.trimmingCharacters(in: .whitespacesAndNewlines))
            }), value.isFinite else { return nil }
            return value
        }

        let divisor = number("divisor") ?? 0
        let denominator: Double
        if divisor != 0 {
            denominator = divisor
        } else {
            // A decimal zero-sum kernel can leave a nonzero binary rounding
            // residual. Keep the compensated sum and discard only residuals
            // within the uncertainty of the parsed coefficient magnitudes.
            var sum = 0.0
            var correction = 0.0
            var largest = 0.0
            for value in values {
                let next = sum + value
                correction += abs(sum) >= abs(value) ? (sum - next) + value : (value - next) + sum
                sum = next
                largest = max(largest, abs(value))
            }
            sum += correction
            guard sum.isFinite else { throw SVGError.invalidGeometry }
            let uncertainty = (Double.ulpOfOne * Double(count)) * largest
            denominator = abs(sum) <= uncertainty ? 1 : sum
        }
        let weights = values.reversed().map { $0 / denominator }
        let bias = number("bias") ?? 0
        guard weights.reduce(0, { $0 + abs($1) }) <= 1e9, abs(bias) <= 1e9 else {
            throw SVGError.invalidGeometry
        }

        let edge: SVGConvolution.Edge
        switch attributes["edgeMode"] {
        case "wrap": edge = .wrap
        case "none": edge = .none
        default: edge = .duplicate
        }

        var unitLength: Size2D?
        if let raw = attributes["kernelUnitLength"] {
            let values = try svgNumbers(raw, limit: 2)
            if let x = values.first, let y = values.last, x > 0, y > 0 {
                let width = x * map.a, height = y * map.d
                guard (0...1e9).contains(width), (0...1e9).contains(height) else { throw SVGError.invalidGeometry }
                if width > 0, height > 0 { unitLength = .init(width: width, height: height) }
            }
        }
        return .init(order: order, target: .init(x, y), weights: weights, bias: bias, edge: edge,
                     preserveAlpha: attributes["preserveAlpha"] == "true", unitLength: unitLength, area: area)
    }
}
