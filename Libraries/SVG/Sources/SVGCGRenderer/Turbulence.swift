import CoreGraphics
import GraphicsCoreCG
import simd
@_spi(MVG) import SVG

func renderTurbulence(_ output: CGContext, rect: CGRect, info: SVGTurbulence, linear: Bool) throws {
    let width = output.width, height = output.height
    guard width * height <= 64_000_000 / max(1, info.octaves),
          let dst = output.data?.assumingMemoryBound(to: UInt8.self) else { throw SVGError.limitExceeded }
    let scale = SIMD2(Double(width) / rect.width, Double(height) / rect.height)
    let clip = try GraphicsCG.rect(info.area).offsetBy(dx: -rect.minX, dy: -rect.minY)
    let lower = SIMD2(clip.minX, clip.minY) * scale
    let size = SIMD2(Double(clip.width), Double(clip.height))
    let span = size * scale
    let upper = lower + span
    let start = SIMD2<Float>((SIMD2(info.area.origin.x, info.area.origin.y) - info.origin) * info.frequency)
    let distance = SIMD2<Float>(size * info.frequency)

    func lattice(_ index: Int32, _ start: Int32, _ span: Int32) -> Int {
        if span == 0 { return Int(index & 255) }
        let offset = (index - start) % span
        return Int((start + (offset < 0 ? offset + span : offset)) & 255)
    }
    func noise(_ point: SIMD2<Float>, wrap: SIMD2<Int32>, period: SIMD2<Int32>) -> SIMD4<Float> {
        let base = SIMD2(floor(point.x), floor(point.y))
        let fraction = point - base
        let cell = SIMD2<Int32>(base)
        let x0 = lattice(cell.x, wrap.x, period.x)
        let x1 = lattice(cell.x + 1, wrap.x, period.x)
        let y0 = lattice(cell.y, wrap.y, period.y)
        let y1 = lattice(cell.y + 1, wrap.y, period.y)
        let a = Int(info.table[x0]), b = Int(info.table[x1])
        let w = fraction * fraction * (3 - 2 * fraction)
        func dot(_ i: Int, _ j: Int, _ x: Float, _ y: Float) -> SIMD4<Float> {
            let k = Int(info.table[(i + j) & 255])
            return info.gradientX[k] * x + info.gradientY[k] * y
        }
        let left = dot(a, y0, fraction.x, fraction.y)
        let right = dot(b, y0, fraction.x - 1, fraction.y)
        let top = left + w.x * (right - left)
        let bottomLeft = dot(a, y1, fraction.x, fraction.y - 1)
        let bottomRight = dot(b, y1, fraction.x - 1, fraction.y - 1)
        let bottom = bottomLeft + w.x * (bottomRight - bottomLeft)
        return top + w.y * (bottom - top)
    }

    for y in 0..<height {
        try Task.checkCancellation()
        let dy = Double(y)
        let loY = max(dy, lower.y), hiY = min(dy + 1, upper.y)
        let coverY = max(0, hiY - loY)
        if coverY == 0 { continue }
        for x in 0..<width {
            let dx = Double(x)
            let loX = max(dx, lower.x), hiX = min(dx + 1, upper.x)
            let coverage = coverY * max(0, hiX - loX)
            if coverage == 0 { continue }

            let center = (SIMD2(loX, loY) + SIMD2(hiX, hiY)) * 0.5
            var point = start + SIMD2<Float>((center - lower) / span) * distance
            var wrap = info.stitchOrigin
            var periods = info.period
            var amplitude: Float = 1
            var sum = SIMD4<Float>.zero
            for _ in 0..<info.octaves {
                let value = noise(point, wrap: wrap, period: periods)
                sum += amplitude * (info.fractal ? value : simd_abs(value))
                point *= 2
                wrap &*= 2
                periods &*= 2
                amplitude *= 0.5
            }
            if info.fractal { sum = 0.5 * sum + 0.5 }
            let alpha = Double(min(1, max(0, sum.w))) * coverage
            let pixel = dst + y * output.bytesPerRow + x * 4
            for channel in 0..<3 {
                pixel[channel] = encodeChannel(Double(sum[channel]), alpha, linear: linear)
            }
            pixel[3] = UInt8((alpha * 255).rounded())
        }
    }
    withExtendedLifetime(output) {}
}
