/**
 * @file SVGSystemRenderer/Effects.swift
 * @brief 提供 SVG 分组合成、离屏位图表面分配、滤镜管线与遮罩/裁剪应用实现。
 */

import Accelerate
import CoreGraphics
import GraphicsCoreCG
@_spi(MVG) import SVG

private func hueBlend(_ source: SIMD3<Double>, _ backdrop: SIMD3<Double>) -> SIMD3<Double> {
    func lum(_ c: SIMD3<Double>) -> Double { 0.3 * c.x + 0.59 * c.y + 0.11 * c.z }
    let span = source.max() - source.min()
    let scale = span > 0 ? (backdrop.max() - backdrop.min()) / span : 0
    let l = lum(backdrop)
    let delta = (source - lum(source)) * scale
    if delta.min() < -l { return l + delta * (l / -delta.min()) }
    if delta.max() > 1 - l { return l + delta * ((1 - l) / delta.max()) }
    return l + delta
}

private func decodeChannel(_ value: UInt8, _ alpha: UInt8, linear: Bool) -> Double {
    guard alpha > 0 else { return 0 }
    let v = Double(value) / Double(alpha)
    guard linear else { return v }
    return v <= 0.04045 ? v / 12.92 : pow((v + 0.055) / 1.055, 2.4)
}

private func encodeChannel(_ value: Double, _ alpha: Double, linear: Bool) -> UInt8 {
    let v = min(1, max(0, value))
    let encoded = linear ? (v <= 0.0031308 ? 12.92 * v : 1.055 * pow(v, 1 / 2.4) - 0.055) : v
    return UInt8((encoded * alpha * 255).rounded())
}

// Unlike CSS group compositing, feBlend defaults to linear RGB. Convert
// straight channels before combining both inputs, retaining premultiplied storage.
private func filterBlend(_ source: CGContext, _ backdrop: CGContext, _ out: CGContext,
                         mode: String, linear: Bool) throws {
    guard let blend = SVGGroupBlend(rawValue: mode) else { throw SVGError.unsupported("blend") }
    source.flush()
    backdrop.flush()
    out.flush()
    guard let src = source.data?.assumingMemoryBound(to: UInt8.self),
          let dst = backdrop.data?.assumingMemoryBound(to: UInt8.self),
          let output = out.data?.assumingMemoryBound(to: UInt8.self) else { throw SVGError.limitExceeded }
    func decode(_ value: UInt8, _ alpha: UInt8) -> Double {
        decodeChannel(value, alpha, linear: linear)
    }
    for y in 0..<out.height {
        try Task.checkCancellation()
        for x in stride(from: 0, to: out.width * 4, by: 4) {
            let s = src + y * source.bytesPerRow + x
            let d = dst + y * backdrop.bytesPerRow + x
            let q = output + y * out.bytesPerRow + x
            if s[3] == 0 || d[3] == 0 {
                q.update(from: s[3] == 0 ? d : s, count: 4)
                continue
            }
            let a = Double(s[3]) / 255, b = Double(d[3]) / 255
            let alpha = a + b * (1 - a)
            q[3] = UInt8((255 * alpha).rounded())
            let u = SIMD3(decode(s[0], s[3]), decode(s[1], s[3]), decode(s[2], s[3]))
            let v = SIMD3(decode(d[0], d[3]), decode(d[1], d[3]), decode(d[2], d[3]))
            var mixed = u
            switch blend {
            case .normal: break
            case .multiply: mixed = u * v
            case .screen: mixed = u + v - u * v
            case .darken: mixed.replace(with: v, where: v .< u)
            case .lighten: mixed.replace(with: v, where: v .> u)
            case .colorBurn:
                for c in 0..<3 {
                    mixed[c] = v[c] >= 1 ? 1 : u[c] == 0 ? 0 : max(0, 1 - (1 - v[c]) / u[c])
                }
            case .hue: mixed = hueBlend(u, v)
            default: throw SVGError.unsupported("blend")
            }
            let rgb = u * (a * (1 - b)) + v * (b * (1 - a)) + mixed * (a * b)
            for c in 0..<3 {
                q[c] = encodeChannel(rgb[c] / alpha, alpha, linear: linear)
            }
        }
    }
}

private extension SVGGroupBlend {
    var systemMode: CGBlendMode {
        switch self {
        case .normal: .normal
        case .multiply: .multiply
        case .screen: .screen
        case .overlay: .overlay
        case .darken: .darken
        case .lighten: .lighten
        case .colorDodge: .colorDodge
        case .colorBurn: .colorBurn
        case .hardLight: .hardLight
        case .softLight: .softLight
        case .difference: .difference
        case .exclusion: .exclusion
        case .hue: .hue
        case .saturation: .saturation
        case .color: .color
        case .luminosity: .luminosity
        }
    }
}

extension Planner {
    /**
     * @brief 为指定用户空间区域分配离屏 RGBA8 位图上下文，并配置左上角原点的坐标变换。
     *
     * @param rect 需要覆盖的用户空间矩形区域。
     * @param device 当前从用户空间到设备空间的仿射变换，用于估算离屏位图像素分辨率。
     * @return 已配置坐标变换的离屏 `CGContext`。
     * @throws SVGError.limitExceeded 当离屏位图尺寸超出允许范围或剩余表面内存预算不足时抛出。
     */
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

    /**
     * @brief 将分组子内容渲染到离屏表面，依次执行滤镜链及裁剪/遮罩合成，并生成最终绘制闭包。
     *
     * @param group 待合成的 SVG 分组配置，包含合成区域、滤镜步骤、裁剪/遮罩引用与不透明度。
     * @param children 用于向离屏表面绘制分组子内容的闭包。
     * @param device 当前从用户空间到设备空间的仿射变换。
     * @param viewport 当前从局部空间到视口空间的仿射变换。
     * @param depth 当前递归渲染深度，用于防无限嵌套检查。
     * @return 将合成结果按分组区域与不透明度绘制到目标上下文的 `Drawing` 闭包。
     * @throws 当任务被取消、滤镜输入引用无效、几何非法、超出资源限制或滤镜操作不受支持时抛出 `CancellationError` 或 `SVGError`。
     */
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
        for (index, step) in group.filters.enumerated() {
            try Task.checkCancellation()
            if case .offset(let p) = step, p.x == 0, p.y == 0 {
                // Keep the original input for in2 without another bitmap copy.
                results.append(layer)
                continue
            }
            let out = try surface(rect, device)
            switch step {
            case .offset(let p):
                try copy(layer, rect.offsetBy(dx: p.x, dy: p.y), out)
            case .blend(let i, let mode):
                guard results.indices.contains(i) else { throw SVGError.invalidDocument }
                try filterBlend(layer, results[i], out, mode: mode, linear: !group.filterOptions.sRGBSteps.contains(index))
            case .colorMatrix(let matrix):
                if let area = group.filterOptions.floodAreas[index] {
                    out.setFillColor(red: matrix[4], green: matrix[9], blue: matrix[14], alpha: matrix[19])
                    out.fill(try GraphicsCG.rect(area))
                } else {
                    try matrixTransform(layer, out, matrix, linear: !group.filterOptions.sRGBSteps.contains(index))
                }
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
            try apply(mask, to: layer, luminance: id == group.mask && group.maskMode == .luminance,
                      linear: group.linearLuminance)
        }
        guard let image = layer.makeImage() else { throw SVGError.limitExceeded }
        return { ctx in
            ctx.clip(to: region)
            ctx.setAlpha(group.opacity)
            if group.blend != .normal { ctx.setBlendMode(group.blend.systemMode) }
            blit(image, in: rect, to: ctx)
        }
    }
}

/**
 * @brief 将源离屏图层快照为 `CGImage` 并绘制到目标上下文的指定矩形中。
 *
 * @param layer 源离屏位图上下文。
 * @param rect 目标上下文中的绘制矩形区域。
 * @param out 目标离屏位图上下文。
 * @throws SVGError.limitExceeded 当无法从源上下文生成 `CGImage` 时抛出。
 */
private func copy(_ layer: CGContext, _ rect: CGRect, _ out: CGContext) throws {
    guard let image = layer.makeImage() else { throw SVGError.limitExceeded }
    blit(image, in: rect, to: out)
}

/**
 * @brief 刷新并逐像素遍历两个同尺寸 RGBA8 离屏上下文，对每个像素位置执行回调处理。
 *
 * @param a 第一个待遍历的 RGBA8 位图上下文。
 * @param b 第二个待遍历的 RGBA8 位图上下文。
 * @param body 对每个像素位置调用的处理闭包，分别传入 `a` 与 `b` 中当前像素的首字节指针。
 * @throws 当像素缓冲区不可用时抛出 `SVGError.limitExceeded`，当任务被取消时抛出 `CancellationError`。
 */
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

/**
 * @brief 使用遮罩或裁剪位图的 Alpha 通道或 Rec. 709 亮度值原地调制目标图层的预乘 RGBA 通道。
 *
 * @param mask 提供遮罩或裁剪系数的离屏位图上下文。
 * @param layer 被原地调制像素值的目标图层上下文。
 * @param luminance 为 `true` 时按亮度权重计算遮罩系数，否则直接使用遮罩像素的 Alpha 通道。
 * @throws 当读取像素缓冲区失败或任务被取消时抛出相应错误。
 */
private func apply(_ mask: CGContext, to layer: CGContext, luminance: Bool, linear: Bool) throws {
    try pixels(mask, layer) { m, p in
        let alpha: Int
        if luminance && linear && m[3] > 0 {
            func channel(_ c: Int) -> Double {
                let v = min(1, Double(m[c]) / Double(m[3]))
                return v <= 0.04045 ? v / 12.92 : pow((v + 0.055) / 1.055, 2.4)
            }
            let y = 0.2126 * channel(0) + 0.7152 * channel(1) + 0.0722 * channel(2)
            alpha = Int((y * Double(m[3])).rounded())
        } else {
            alpha = luminance ? (2126 * Int(m[0]) + 7152 * Int(m[1]) + 722 * Int(m[2]) + 5000) / 10000 : Int(m[3])
        }
        for c in 0..<4 { p[c] = UInt8((Int(p[c]) * alpha + 127) / 255) }
    }
}

/**
 * @brief 对源预乘 RGBA8 图层执行 SVG 4×5 颜色矩阵变换并将结果写入目标上下文。
 *
 * @param layer 源预乘 RGBA8 图层上下文。
 * @param out 写入变换结果的预乘 RGBA8 目标上下文。
 * @param matrix 长度为 20 的行主序 4×5 颜色矩阵系数数组。
 * @throws 当像素访问失败或任务被取消时抛出相应错误。
 */
private func matrixTransform(_ layer: CGContext, _ out: CGContext, _ matrix: [Double], linear: Bool) throws {
    try pixels(layer, out) { p, q in
        let a = Double(p[3])
        let v = SIMD3(decodeChannel(p[0], p[3], linear: linear),
                      decodeChannel(p[1], p[3], linear: linear),
                      decodeChannel(p[2], p[3], linear: linear))
        func channel(_ i: Int) -> Double {
            let rgb = matrix[i] * v.x + matrix[i+1] * v.y + matrix[i+2] * v.z
            return min(1, max(0, rgb + matrix[i+3] * (a / 255) + matrix[i+4]))
        }
        let alpha = channel(15)
        q[3] = UInt8((alpha * 255).rounded())
        for c in 0..<3 { q[c] = encodeChannel(channel(c * 5), alpha, linear: linear) }
    }
}

/**
 * @brief 使用 vImage 对预乘 RGBA8 位图执行水平或垂直一维高斯模糊卷积。
 *
 * @param input 源离屏位图上下文。
 * @param output 写入模糊结果的目标离屏位图上下文。
 * @param sigma 沿卷积轴的高斯标准差（设备像素单位）。
 * @param horizontal 为 `true` 时执行水平一维卷积，为 `false` 时执行垂直一维卷积。
 * @throws SVGError.limitExceeded 当 `sigma` 超过上限或图像像素数与卷积核长度乘积超限时抛出。
 * @throws SVGError.unsupported 当 `vImageConvolve_ARGB8888` 返回错误状态时抛出。
 * @note 所有预乘通道采用相同卷积核，滤镜区域外按全透明像素填充。
 */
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
