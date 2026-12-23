import Accelerate
import CoreGraphics
import GraphicsCoreCG
import SVG

extension Planner {
    func surface(_ rect: CGRect, _ device: CGAffineTransform) throws -> CGContext {
        let x = ceil(rect.width * hypot(device.a, device.b))
        let y = ceil(rect.height * hypot(device.c, device.d))
        guard (1...32768).contains(x), (1...32768).contains(y),
              Int(x) <= remaining / 4 / Int(y) else { throw SVGError.limitExceeded }
        remaining -= Int(x) * Int(y) * 4
        let ctx = try bitmap(Int(x), Int(y))
        ctx.translateBy(x: 0, y: y)
        ctx.scaleBy(x: x / rect.width, y: -y / rect.height)
        ctx.translateBy(x: -rect.minX, y: -rect.minY)
        return ctx
    }

    func composite(_ group: SVGGroup, _ children: Drawing, device: CGAffineTransform,
                   viewport: CGAffineTransform, depth: Int) throws -> Drawing {
        let region = try GraphicsCG.rect(group.region)
        // Keep the device grid for fractional filter extents. Rescaling to a rounded
        // bitmap and back would blur even the untouched axis of a one-axis filter.
        var rect = region
        if device.b == 0, device.c == 0, device.a != 0, device.d != 0 {
            rect = region.applying(device).integral.applying(device.inverted())
        }
        var layer = try surface(rect, device)
        layer.clip(to: region)
        children(layer)
        var results: [CGContext] = []
        for step in group.filters {
            try Task.checkCancellation()
            let out = try surface(rect, device)
            switch step {
            case .offset(let p):
                try copy(layer, rect.offsetBy(dx: p.x, dy: p.y), out)
            case .blend(let i, let mode):
                guard results.indices.contains(i) else { throw SVGError.invalidDocument }
                try copy(results[i], rect, out)
                out.setBlendMode(mode == "multiply" ? .multiply : mode == "screen" ? .screen : .normal)
                try copy(layer, rect, out)
            case .colorMatrix(let matrix):
                try matrixTransform(layer, out, matrix)
            case .blur(let x, let y):
                let temp = try surface(rect, device)
                try blur(layer, temp, sigma: x * out.ctm.a, horizontal: true)
                try blur(temp, out, sigma: y * abs(out.ctm.d), horizontal: false)
            }
            layer = out
            results.append(out)
        }
        for id in [group.clip, group.mask].compactMap({ $0 }) {
            let mask = try surface(rect, device)
            let render = try definition(id, device: device, viewport: viewport, depth: depth)
            render(mask)
            try apply(mask, to: layer, luminance: id == group.mask && group.maskMode == .luminance)
        }
        guard let image = layer.makeImage() else { throw SVGError.limitExceeded }
        return { ctx in
            ctx.clip(to: region)
            ctx.setAlpha(group.opacity)
            blit(image, in: rect, to: ctx)
        }
    }
}

private func copy(_ layer: CGContext, _ rect: CGRect, _ out: CGContext) throws {
    guard let image = layer.makeImage() else { throw SVGError.limitExceeded }
    blit(image, in: rect, to: out)
}

private func pixels(_ a: CGContext, _ b: CGContext,
                    body: (UnsafeMutablePointer<UInt8>, UnsafeMutablePointer<UInt8>) -> Void) throws {
    a.flush()
    b.flush()
    guard let p = a.data?.assumingMemoryBound(to: UInt8.self),
          let q = b.data?.assumingMemoryBound(to: UInt8.self) else { throw SVGError.limitExceeded }
    for y in 0..<a.height {
        try Task.checkCancellation()
        for x in 0..<a.width {
            body(p + y * a.bytesPerRow + 4 * x, q + y * b.bytesPerRow + 4 * x)
        }
    }
}

private func apply(_ mask: CGContext, to layer: CGContext, luminance: Bool) throws {
    try pixels(mask, layer) { m, p in
        let alpha = luminance ? (2126 * Int(m[0]) + 7152 * Int(m[1]) + 722 * Int(m[2]) + 5000) / 10000 : Int(m[3])
        for c in 0..<4 { p[c] = UInt8((Int(p[c]) * alpha + 127) / 255) }
    }
}

private func matrixTransform(_ layer: CGContext, _ out: CGContext, _ matrix: [Double]) throws {
    try pixels(layer, out) { p, q in
        let a = Double(p[3])
        let v = SIMD4(Double(p[0]), Double(p[1]), Double(p[2]), 0) / max(1, a)
        func channel(_ i: Int) -> Double {
            let rgb = matrix[i] * v.x + matrix[i+1] * v.y + matrix[i+2] * v.z
            return min(1, max(0, rgb + matrix[i+3] * (a / 255) + matrix[i+4]))
        }
        let alpha = channel(15) * 255
        q[3] = UInt8(alpha.rounded())
        for c in 0..<3 { q[c] = UInt8((channel(c * 5) * alpha).rounded()) }
    }
}

// Identical convolution for all premultiplied channels. Outside the filter region is transparent.
private func blur(_ input: CGContext, _ output: CGContext, sigma: CGFloat, horizontal: Bool) throws {
    guard sigma <= 256 else { throw SVGError.limitExceeded }
    let radius = Int(ceil(sigma * 3))
    let kernel = (-radius...radius).map { i -> Int16 in
        if i == 0 { return 8192 }
        let z = Double(i) / Double(sigma)
        return Int16((8192 * exp(-0.5 * z * z)).rounded())
    }
    guard input.width * input.height <= 256_000_000 / kernel.count else { throw SVGError.limitExceeded }
    func buffer(_ ctx: CGContext) -> vImage_Buffer {
        ctx.flush()
        return vImage_Buffer(data: ctx.data, height: UInt(ctx.height), width: UInt(ctx.width), rowBytes: ctx.bytesPerRow)
    }
    var src = buffer(input), dst = buffer(output)
    let n = UInt32(kernel.count)
    let divisor = kernel.reduce(Int32(0)) { $0 + Int32($1) }
    var clear: Pixel_8888 = (0, 0, 0, 0)
    let status = vImageConvolve_ARGB8888(&src, &dst, nil, 0, 0, kernel, horizontal ? 1 : n,
                                          horizontal ? n : 1, divisor, &clear, vImage_Flags(kvImageBackgroundColorFill))
    guard status == kvImageNoError else { throw SVGError.unsupported("blur") }
}
