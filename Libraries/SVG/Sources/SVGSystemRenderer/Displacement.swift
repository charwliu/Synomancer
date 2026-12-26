import CoreGraphics
import GraphicsCoreCG
@_spi(MVG) import SVG

extension Planner {
    func displace(_ source: CGContext, map: CGContext, output: CGContext, rect: CGRect,
                  info: SVGDisplacement, linear: Bool) throws {
        let width = output.width, height = output.height
        let scale = SIMD2(Double(width) / rect.width, Double(height) / rect.height)
        let distance = info.scale * scale
        guard width * height <= 64_000_000 else { throw SVGError.limitExceeded }
        guard distance.x.isFinite, distance.y.isFinite else { throw SVGError.invalidGeometry }
        let clip = try GraphicsCG.rect(info.area).offsetBy(dx: -rect.minX, dy: -rect.minY)
        let lower = SIMD2(clip.minX, clip.minY) * scale
        let upper = SIMD2(clip.maxX, clip.maxY) * scale

        source.flush()
        map.flush()
        output.flush()
        guard let input = source.data?.assumingMemoryBound(to: UInt8.self),
              let control = map.data?.assumingMemoryBound(to: UInt8.self),
              let target = output.data?.assumingMemoryBound(to: UInt8.self) else { throw SVGError.limitExceeded }

        func texel(_ x: Int, _ y: Int) -> SIMD4<Double> {
            guard (0..<width).contains(x), (0..<height).contains(y) else { return .zero }
            let p = input + y * source.bytesPerRow + 4 * x
            let alpha = Double(p[3])
            if info.sourceAlpha { return .init(0, 0, 0, alpha) }
            return .init(Double(p[0]), Double(p[1]), Double(p[2]), alpha)
        }
        func channel(_ index: Int, at p: UnsafePointer<UInt8>) -> Double {
            if index == 3 { return Double(p[3]) / 255 }
            if info.mapAlpha { return 0 }
            return min(1, decodeChannel(p[index], p[3], linear: linear))
        }

        for y in 0..<height {
            try Task.checkCancellation()
            let py = Double(y)
            let coverY = max(0, min(py + 1, upper.y) - max(py, lower.y))
            if coverY == 0 { continue }
            for x in 0..<width {
                let px = Double(x)
                let coverage = coverY * max(0, min(px + 1, upper.x) - max(px, lower.x))
                if coverage == 0 { continue }
                let p = control + y * map.bytesPerRow + 4 * x
                let delta = (SIMD2(channel(info.channels.x, at: p), channel(info.channels.y, at: p)) - 0.5) * distance
                guard delta.x > -1 - px, delta.x < Double(width - x),
                      delta.y > -1 - py, delta.y < Double(height - y) else { continue }
                let u = floor(delta.x), v = floor(delta.y)
                let ix = x + Int(u), iy = y + Int(v)
                let fx = delta.x - u, fy = delta.y - v
                let a = texel(ix, iy)
                let value: SIMD4<Double>
                if fx == 0, fy == 0 {
                    value = a
                } else {
                    let top = a * (1 - fx) + texel(ix + 1, iy) * fx
                    let bottom = texel(ix, iy + 1) * (1 - fx) + texel(ix + 1, iy + 1) * fx
                    value = top * (1 - fy) + bottom * fy
                }
                let q = target + y * output.bytesPerRow + 4 * x
                for i in 0..<4 { q[i] = UInt8(min(255, (value[i] * coverage).rounded())) }
            }
        }
        withExtendedLifetime(source) {}
        withExtendedLifetime(map) {}
        withExtendedLifetime(output) {}
    }
}
