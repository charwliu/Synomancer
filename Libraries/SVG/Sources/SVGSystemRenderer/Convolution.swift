import CoreGraphics
import GraphicsCoreCG
import simd
@_spi(MVG) import SVG

extension Planner {
    func convolve(_ input: CGContext, _ output: CGContext, rect: CGRect,
                  info: SVGConvolution, linear: Bool) throws {
        let width = input.width, height = input.height
        let count = width * height
        let scale = SIMD2(Double(width) / rect.width, Double(height) / rect.height)
        let step = info.unitLength.map { SIMD2($0.width, $0.height) * scale } ?? .init(1, 1)
        guard step.x > 0, step.y > 0, step.max() <= 1_048_576 else { throw SVGError.limitExceeded }
        let fractional = step.x.rounded() != step.x || step.y.rounded() != step.y
        let samples = info.weights.count * (fractional ? 4 : 1)
        let bytes = count * MemoryLayout<SIMD4<Float>>.stride
        guard count <= 256_000_000 / samples, bytes <= remaining else { throw SVGError.limitExceeded }
        remaining -= bytes

        input.flush()
        guard let src = input.data?.assumingMemoryBound(to: UInt8.self),
              let dst = output.data?.assumingMemoryBound(to: UInt8.self) else { throw SVGError.limitExceeded }
        // Convert once per input pixel. A straight RGB plane is only used when
        // preserveAlpha requires filtering unassociated channels.
        var pixels = [SIMD4<Float>](repeating: .zero, count: count)
        for y in 0..<height {
            try Task.checkCancellation()
            for x in 0..<width {
                let p = src + y * input.bytesPerRow + x * 4
                let alpha = Float(p[3]) / 255
                if alpha == 0 { continue }
                if !linear && !info.preserveAlpha {
                    pixels[y * width + x] = SIMD4(Float(p[0]), Float(p[1]), Float(p[2]), Float(p[3])) / 255
                } else {
                    let factor: Float = info.preserveAlpha ? 1 : alpha
                    let rgb = SIMD3(Float(decodeChannel(p[0], p[3], linear: linear)),
                                    Float(decodeChannel(p[1], p[3], linear: linear)),
                                    Float(decodeChannel(p[2], p[3], linear: linear))) * factor
                    pixels[y * width + x] = .init(rgb.x, rgb.y, rgb.z, alpha)
                }
            }
        }
        let clip = try info.area.map { try GraphicsCG.rect($0).offsetBy(dx: -rect.minX, dy: -rect.minY) }
        let lower = clip.map { SIMD2($0.minX, $0.minY) * scale } ?? .zero
        let upper = clip.map { SIMD2($0.maxX, $0.maxY) * scale } ?? .init(Double(width), Double(height))
        let weights = info.weights.map(Float.init)
        let edge = info.edge

        func sample(_ x: Int, _ y: Int) -> SIMD4<Float> {
            if x >= 0, x < width, y >= 0, y < height { return pixels[y * width + x] }
            switch edge {
            case .none: return .zero
            case .duplicate: return pixels[min(height - 1, max(0, y)) * width + min(width - 1, max(0, x))]
            case .wrap:
                let col = x % width, row = y % height
                return pixels[(row < 0 ? row + height : row) * width + (col < 0 ? col + width : col)]
            }
        }

        func sampleLinear(_ x: Double, _ y: Double) -> SIMD4<Float> {
            let u = floor(x), v = floor(y)
            let sx = Int(u), sy = Int(v)
            let fx = Float(x - u), fy = Float(y - v)
            let a = sample(sx, sy)
            if fx == 0, fy == 0 { return a }
            let b = sample(sx + 1, sy)
            let c = sample(sx, sy + 1)
            let d = sample(sx + 1, sy + 1)
            return (a * (1 - fx) + b * fx) * (1 - fy) + (c * (1 - fx) + d * fx) * fy
        }

        let bias = Float(info.bias)
        for y in 0..<height {
            try Task.checkCancellation()
            let dy = Double(y)
            let coverY = max(0, min(dy + 1, upper.y) - max(dy, lower.y))
            if coverY == 0 { continue }
            for x in 0..<width {
                let dx = Double(x)
                let coverage = Float(coverY * max(0, min(dx + 1, upper.x) - max(dx, lower.x)))
                if coverage == 0 { continue }
                let centerAlpha = pixels[y * width + x].w
                if info.preserveAlpha, centerAlpha == 0 { continue }
                var sum = SIMD4<Float>.zero
                for row in 0..<info.order.y {
                    let v = dy + Double(row - info.target.y) * step.y
                    for col in 0..<info.order.x {
                        let weight = weights[row * info.order.x + col]
                        if weight == 0 { continue }
                        let u = dx + Double(col - info.target.x) * step.x
                        let pixel = fractional ? sampleLinear(u, v) : sample(Int(u), Int(v))
                        sum += pixel * weight
                    }
                }
                let alpha = info.preserveAlpha ? centerAlpha : min(1, max(0, sum.w + bias))
                if alpha == 0 { continue }
                let totalAlpha = Double(alpha * coverage)
                let pixel = dst + y * output.bytesPerRow + 4 * x
                for channel in 0..<3 {
                    let value = sum[channel] + bias * alpha
                    let straight = info.preserveAlpha ? value : value / alpha
                    pixel[channel] = encodeChannel(Double(straight), totalAlpha, linear: linear)
                }
                pixel[3] = UInt8((totalAlpha * 255).rounded())
            }
        }
        withExtendedLifetime(input) {}
        withExtendedLifetime(output) {}
    }
}
