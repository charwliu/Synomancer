import CoreGraphics
import GraphicsCoreCG
import simd
@_spi(MVG) import SVG

/// Shade the filter surface in user space, with sampling on the offscreen pixel grid.
func renderLighting(_ input: CGContext, _ output: CGContext, rect: CGRect,
                    info: SVGLighting, linear: Bool) throws {
    input.flush()
    guard let src = input.data?.assumingMemoryBound(to: UInt8.self),
          let dst = output.data?.assumingMemoryBound(to: UInt8.self) else { throw SVGError.limitExceeded }
    let width = input.width, height = input.height
    let scale = SIMD2(Double(width) / rect.width, Double(height) / rect.height)
    let unitsPerPixel = SIMD2(1.0, 1.0) / scale
    let origin = SIMD2(Double(rect.minX), Double(rect.minY))
    let onePixel = SIMD2(1.0, 1.0)
    // Measure the raster-relative default against a square of equal pixel area.
    // This keeps the uniform-scale response and corrects the direction of the slope.
    let aspect = (unitsPerPixel.x / unitsPerPixel.y).squareRoot()
    let rasterUnits = SIMD2(aspect, 1 / aspect)
    let units = info.kernel.map { SIMD2($0.width, $0.height) }
        ?? (info.usesUserSpaceNormalByDefault ? unitsPerPixel : rasterUnits)
    let spacing = info.kernel == nil ? onePixel : units / unitsPerPixel
    guard (spacing.x + spacing.y + origin.x + origin.y + unitsPerPixel.x + unitsPerPixel.y).isFinite,
          units.x > 0, units.y > 0 else { throw SVGError.invalidGeometry }
    let spaceName = linear ? CGColorSpace.extendedLinearSRGB : CGColorSpace.extendedSRGB
    let channels = info.color.channels
    let lightColor: SIMD3<Double>
    if (!linear && info.color.space == .sRGB) || (linear && info.color.space == .linearSRGB) {
        lightColor = .init(channels.x, channels.y, channels.z)
    } else {
        // Keep wide-gamut channels until the lighting strength is applied.
        guard let space = CGColorSpace(name: spaceName),
              let converted = try color(info.color, extended: true).copy(alpha: 1)?
                .converted(to: space, intent: .relativeColorimetric, options: nil),
              let c = converted.components, c.count == 4 else { throw SVGError.unsupported("lighting color") }
        lightColor = .init(c[0], c[1], c[2])
    }
    let clip = try info.area.map { try GraphicsCG.rect($0).offsetBy(dx: -rect.minX, dy: -rect.minY) }
    let lower = clip.map { SIMD2($0.minX, $0.minY) * scale } ?? .zero
    let upper = clip.map { SIMD2($0.maxX, $0.maxY) * scale } ?? SIMD2(Double(width), Double(height))
    let normalizedAlpha = 1.0 / 255

    func read(_ x: Int, _ y: Int) -> Double {
        Double(src[y * input.bytesPerRow + x * 4 + 3]) * normalizedAlpha
    }
    func sample(_ x: Double, _ y: Double) -> Double {
        let sx = min(Double(width - 1), max(0, x)), sy = min(Double(height - 1), max(0, y))
        let ix = Int(sx), iy = Int(sy)
        let tx = sx - Double(ix), ty = sy - Double(iy)
        let p = read(ix, iy)
        if tx == 0, ty == 0 { return p }
        let nx = min(ix + 1, width - 1), ny = min(iy + 1, height - 1)
        let top = p + tx * (read(nx, iy) - p)
        let bottom = read(ix, ny) * (1 - tx) + tx * read(nx, ny)
        return top + ty * (bottom - top)
    }

    func encode(_ x: Double) -> Double {
        guard linear else { return x }
        return x <= 0.0031308 ? 12.92 * x : 1.055 * pow(x, 1 / 2.4) - 0.055
    }

    for y in 0..<height {
        try Task.checkCancellation()
        let dy = Double(y)
        let coverageY = max(0, min(dy + 1, upper.y) - max(dy, lower.y))
        if coverageY == 0 { continue }
        let top = y > 0, bottom = y + 1 < height
        let py = dy - (top ? spacing.y : 0), ny = dy + (bottom ? spacing.y : 0)
        let weightY = Double(2 + (top ? 1 : 0) + (bottom ? 1 : 0))
        for x in 0..<width {
            let dx = Double(x)
            let coverage = coverageY * max(0, min(dx + 1, upper.x) - max(dx, lower.x))
            if coverage == 0 { continue }
            let left = x > 0, right = x + 1 < width
            let px = dx - (left ? spacing.x : 0), nx = dx + (right ? spacing.x : 0)
            let weightX = Double(2 + (left ? 1 : 0) + (right ? 1 : 0))
            // Omit samples beyond the edge and normalize each weighted difference
            // by its available neighbors and distance (the nine SVG Sobel cases).
            var gx = 2 * (sample(nx, dy) - sample(px, dy))
            if top { gx += sample(nx, py) - sample(px, py) }
            if bottom { gx += sample(nx, ny) - sample(px, ny) }
            var gy = 2 * (sample(dx, ny) - sample(dx, py))
            if left { gy += sample(px, ny) - sample(px, py) }
            if right { gy += sample(nx, ny) - sample(nx, py) }
            gx *= (left && right ? 1 : 2) / weightY / units.x
            gy *= (top && bottom ? 1 : 2) / weightX / units.y
            let normal = unit(.init(-info.surfaceScale * gx, -info.surfaceScale * gy, 1))
            let point = origin + (SIMD2(dx, dy) + 0.5) * unitsPerPixel
            let surface = SIMD3(point.x, point.y, read(x, y) * info.surfaceScale)
            let light: SIMD3<Double>
            var strength = info.constant
            switch info.light {
            case .distant(let vector): light = vector
            case .point(let position): light = unit(position - surface)
            case .spot(let position, let direction, let exponent, let cone):
                let ray = position - surface
                light = unit(ray)
                let alignment = min(1, simd_dot(-light, direction))
                let coverage = coneCoverage(alignment, cutoff: cone, rayLength: simd_length(ray),
                                            light: light, direction: direction, pixel: unitsPerPixel)
                strength *= alignment > 0 ? coverage * pow(alignment, exponent) : 0
            }
            if let exponent = info.exponent {
                let halfway = unit(light + SIMD3(0, 0, 1))
                strength *= simd_length_squared(light) > 0 ? pow(max(0, simd_dot(normal, halfway)), exponent) : 0
            } else {
                strength *= max(0, simd_dot(normal, light))
            }
            let rgb = simd_clamp(lightColor * strength, .zero, .one)
            let alpha = info.exponent == nil ? 1 : rgb.max()
            if alpha == 0 { continue }
            let q = dst + y * output.bytesPerRow + x * 4
            for i in 0..<3 { q[i] = UInt8((min(1, encode(rgb[i] / alpha)) * alpha * coverage * 255).rounded()) }
            q[3] = UInt8((alpha * coverage * 255).rounded())
        }
    }
    withExtendedLifetime(input) {}
    withExtendedLifetime(output) {}
}

private func unit(_ v: SIMD3<Double>) -> SIMD3<Double> {
    let length = simd_length(v)
    return length > 0 && length.isFinite ? v / length : .zero
}

// Estimate how far the cone boundary moves over half a pixel along either axis.
private func coneCoverage(_ alignment: Double, cutoff: Double, rayLength: Double,
                          light: SIMD3<Double>, direction: SIMD3<Double>, pixel: SIMD2<Double>) -> Double {
    if cutoff >= 1 || alignment <= 0 { return 0 }
    if cutoff <= 0 { return 1 }
    let gradient = direction + alignment * light
    let halfWidth = (abs(gradient.x) * pixel.x + abs(gradient.y) * pixel.y) * 0.5
    guard rayLength > 0, halfWidth > 0 else { return alignment >= cutoff ? 1 : 0 }
    return min(1, max(0, 0.5 + (alignment - cutoff) * rayLength / (2 * halfWidth)))
}
