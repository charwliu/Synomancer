/**
 * @file SVGSystemRenderer/Effects.swift
 * @brief 提供 SVG 分组合成、离屏位图表面分配、滤镜管线与遮罩/裁剪应用实现。
 */

import Accelerate
import CoreGraphics
@_spi(Rendering) import GraphicsCore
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

func decodeChannel(_ value: UInt8, _ alpha: UInt8, linear: Bool) -> Double {
    guard alpha > 0 else { return 0 }
    let v = Double(value) / Double(alpha)
    guard linear else { return v }
    return v <= 0.04045 ? v / 12.92 : pow((v + 0.055) / 1.055, 2.4)
}

func encodeChannel(_ value: Double, _ alpha: Double, linear: Bool) -> UInt8 {
    let v = min(1, max(0, value))
    let encoded = linear ? (v <= 0.0031308 ? 12.92 * v : 1.055 * pow(v, 1 / 2.4) - 0.055) : v
    return UInt8((encoded * alpha * 255).rounded())
}

private func componentTransfer(_ layer: CGContext, _ out: CGContext,
                               _ functions: [SVGChannelFunction], linear: Bool) throws {
    guard functions.count == 4 else { throw SVGError.invalidDocument }
    func apply(_ channel: Int, _ x: Double) -> Double {
        let v = min(1, max(0, x))
        let result: Double
        switch functions[channel] {
        case .identity: return v
        case .linear(let m, let b): result = m * v + b
        case .gamma(let a, let e, let b):
            result = a == 0 ? b : a * (e == 0 ? 1 : pow(v, e)) + b
        case .table(let values, let discrete):
            let last = values.count - 1
            if discrete { result = values[min(last, Int(v * Double(values.count)))] }
            else {
                let pos = v * Double(last)
                let i = Int(pos)
                result = values[i] + (values[min(i + 1, last)] - values[i]) * (pos - Double(i))
            }
        }
        return min(1, max(0, result))
    }
    try pixels(layer, out) { p, q in
        let alpha = apply(3, Double(p[3]) / 255)
        q[3] = UInt8((alpha * 255).rounded())
        for i in 0..<3 {
            let value = apply(i, decodeChannel(p[i], p[3], linear: linear))
            q[i] = encodeChannel(value, alpha, linear: linear)
        }
    }
}

private func compositePixel(_ s: UnsafePointer<UInt8>, _ d: UnsafePointer<UInt8>,
                            _ out: UnsafeMutablePointer<UInt8>, _ info: SVGComposite, linear: Bool, coverage: Double) {
    func input(_ p: UnsafePointer<UInt8>, alphaOnly: Bool) -> SIMD4<Double> {
        let alpha = Double(p[3]) / 255
        var value = SIMD4<Double>(0, 0, 0, alpha)
        if !alphaOnly && alpha > 0 {
            for i in 0..<3 { value[i] = decodeChannel(p[i], p[3], linear: linear) * alpha }
        }
        return value
    }
    let a = input(s, alphaOnly: info.sourceAlpha)
    let b = input(d, alphaOnly: info.backdropAlpha)
    let result: SIMD4<Double>
    switch info.operation {
    case .over: result = a + b * (1 - a.w)
    case .in: result = a * b.w
    case .out: result = a * (1 - b.w)
    case .atop: result = a * b.w + b * (1 - a.w)
    case .xor: result = a * (1 - b.w) + b * (1 - a.w)
    case .arithmetic:
        let k = info.coefficients
        let product = (a * b) * k.x
        result = product + a * k.y + b * k.z + k.w
    }
    let alpha = min(1, max(0, result.w))
    out[3] = UInt8((255 * alpha * coverage).rounded())
    for i in 0..<3 {
        out[i] = alpha > 0 ? encodeChannel(result[i] / alpha, alpha * coverage, linear: linear) : 0
    }
}

private func filterComposite(_ source: CGContext, _ backdrop: CGContext, _ out: CGContext,
                             info: SVGComposite, linear: Bool) throws {
    // The bitmap context has a flipped user space. Byte rows start at the top.
    func pixelBounds(_ area: Rect2D) throws -> CGRect {
        let box = try GraphicsCG.rect(area).applying(out.ctm)
        return CGRect(x: box.minX, y: CGFloat(out.height) - box.maxY, width: box.width, height: box.height)
    }
    let bounds = try info.area.map(pixelBounds) ?? CGRect(x: 0, y: 0, width: out.width, height: out.height)
    let inputBounds = try info.inputCrop.map(pixelBounds)
    func coverage(_ bounds: CGRect, x: CGFloat, y: CGFloat) -> CGFloat {
        let w = max(0, min(x + 1, bounds.maxX) - max(x, bounds.minX))
        let h = max(0, min(y + 1, bounds.maxY) - max(y, bounds.minY))
        return w * h
    }
    try binaryPixels(source, backdrop, out) { s, d, q, x, y in
        var factor = coverage(bounds, x: x, y: y)
        if let inputBounds, factor > 0 {
            let prior = coverage(inputBounds, x: x, y: y)
            // The input already contains the old footprint. Apply only the
            // fraction that survives the intersection of the two crops.
            factor = prior > 0 ? min(1, factor / prior) : 0
        }
        // k4 may generate color even when both inputs are transparent.
        compositePixel(s, d, q, info, linear: linear, coverage: factor)
    }
}

private func binaryPixels(_ source: CGContext, _ backdrop: CGContext, _ out: CGContext,
                          _ body: (UnsafePointer<UInt8>, UnsafePointer<UInt8>, UnsafeMutablePointer<UInt8>,
                                   CGFloat, CGFloat) throws -> Void) throws {
    source.flush()
    backdrop.flush()
    out.flush()
    guard let src = source.data?.assumingMemoryBound(to: UInt8.self),
          let dst = backdrop.data?.assumingMemoryBound(to: UInt8.self),
          let output = out.data?.assumingMemoryBound(to: UInt8.self) else { throw SVGError.limitExceeded }
    for y in 0..<out.height {
        try Task.checkCancellation()
        for x in stride(from: 0, to: out.width * 4, by: 4) {
            let s = src + y * source.bytesPerRow + x
            let d = dst + y * backdrop.bytesPerRow + x
            let q = output + y * out.bytesPerRow + x
            try body(s, d, q, CGFloat(x / 4), CGFloat(y))
        }
    }
}

// Unlike CSS group compositing, feBlend defaults to linear RGB. Convert
// straight channels before combining both inputs, retaining premultiplied storage.
private func filterBlend(_ source: CGContext, _ backdrop: CGContext, _ out: CGContext,
                         mode: String, linear: Bool) throws {
    guard let blend = SVGGroupBlend(rawValue: mode) else { throw SVGError.unsupported("blend") }
    func decode(_ value: UInt8, _ alpha: UInt8) -> Double {
        decodeChannel(value, alpha, linear: linear)
    }
    try binaryPixels(source, backdrop, out) { s, d, q, _, _ in
        if s[3] == 0 || d[3] == 0 {
            q.update(from: s[3] == 0 ? d : s, count: 4)
            return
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
     * @param pixels 已按设备网格对齐的整数宽高，存在时直接使用。
     * @return 已配置坐标变换的离屏 `CGContext`。
     * @throws SVGError.limitExceeded 当离屏位图尺寸超出允许范围或剩余表面内存预算不足时抛出。
     */
    func surface(_ rect: CGRect, _ device: CGAffineTransform, pixels: CGSize? = nil) throws -> CGContext {
        let x = pixels?.width ?? ceil(rect.width * hypot(device.a, device.b))
        let y = pixels?.height ?? ceil(rect.height * hypot(device.c, device.d))
        let ctx = try allocateSurface(width: x, height: y)
        ctx.translateBy(x: 0, y: y)
        ctx.scaleBy(x: x / rect.width, y: -y / rect.height)
        ctx.translateBy(x: -rect.minX, y: -rect.minY)
        return ctx
    }

    private func allocateSurface(width: CGFloat, height: CGFloat) throws -> CGContext {
        guard (1...32768).contains(width), (1...32768).contains(height),
              Int(width) <= remaining / 4 / Int(height) else { throw SVGError.limitExceeded }
        remaining -= Int(width) * Int(height) * 4
        return try bitmap(Int(width), Int(height))
    }

    // Preserve the target pixel grid, including the origin of a cropped tile.
    func deviceSurface(_ pixels: CGRect, transform: CGAffineTransform) throws -> CGContext {
        let ctx = try allocateSurface(width: pixels.width, height: pixels.height)
        ctx.translateBy(x: -pixels.minX, y: -pixels.minY)
        ctx.concatenate(transform)
        return ctx
    }

    private func dodge(_ image: CGImage, in rect: CGRect, clippedTo region: CGRect?, opacity: Double,
                       into target: CGContext) throws {
        guard opacity > 0 else { return }
        let transform = target.ctm
        target.saveGState()
        target.concatenate(transform.inverted())
        let clip = target.boundingBoxOfClipPath
        target.restoreGState()
        let bounds = CGRect(x: 0, y: 0, width: target.width, height: target.height)
        let pixels = (region ?? rect).applying(transform).intersection(clip).intersection(bounds).integral
        guard !pixels.isEmpty else { return }
        let source = try deviceSurface(pixels, transform: .identity)
        source.clip(to: clip)
        source.concatenate(transform)
        if let region { source.clip(to: region) }
        blit(image, in: rect, to: source)
        source.flush()
        target.flush()
        guard let src = source.data?.assumingMemoryBound(to: UInt8.self),
              let dst = target.data?.assumingMemoryBound(to: UInt8.self) else { throw SVGError.limitExceeded }
        let firstRow = target.height - Int(pixels.maxY)
        let firstColumn = Int(pixels.minX) * 4
        for y in 0..<source.height {
            try Task.checkCancellation()
            let row = dst + (firstRow + y) * target.bytesPerRow + firstColumn
            for x in stride(from: 0, to: source.width * 4, by: 4) {
                let s = src + y * source.bytesPerRow + x
                if s[3] == 0 { continue }
                let d = row + x
                let a = Double(s[3]) / 255 * opacity
                let b = Double(d[3]) / 255
                for c in 0..<3 {
                    let cs = min(1, Double(s[c]) / Double(s[3]))
                    let cb = b == 0 ? 0 : min(1, Double(d[c]) / Double(d[3]))
                    let mixed = cb == 0 ? 0 : cs == 1 ? 1 : min(1, cb / (1 - cs))
                    let result = cs * a * (1 - b) + cb * b * (1 - a) + mixed * a * b
                    d[c] = UInt8((min(1, result) * 255).rounded())
                }
                d[3] = UInt8((min(1, a + b * (1 - a)) * 255).rounded())
            }
        }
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
    func composite(_ group: SVGGroup, _ children: @escaping CompositeDrawing, device: CGAffineTransform,
                   viewport: CGAffineTransform, depth: Int) throws -> CompositeDrawing {
        if group.filters.isEmpty, group.filterOptions.outputIsCropped, group.clip == nil, group.mask == nil,
           group.opacity == 1, group.blend == .normal {
            return children
        }
        let region = try GraphicsCG.rect(group.region)
        // Keep the device grid for fractional filter extents. Rescaling to a rounded
        // bitmap and back would blur even the untouched axis of a one-axis filter.
        var rect = region
        var pixels: CGSize?
        if device.b == 0, device.c == 0, device.a != 0, device.d != 0 {
            let aligned = region.applying(device).integral
            if !group.filters.isEmpty || group.filterOptions.outputIsCropped { pixels = aligned.size }
            rect = aligned.applying(device.inverted())
        }
        func layerSurface() throws -> CGContext {
            // A round trip through user coordinates can put an integer extent just above its boundary.
            try surface(rect, device, pixels: pixels)
        }
        var layer = try layerSurface()
        if let clip = group.filterOptions.sourceClip(in: group.region) {
            layer.clip(to: try GraphicsCG.rect(clip))
        }
        try children(layer)
        var results: [CGContext] = []
        for (index, step) in group.filters.enumerated() {
            try Task.checkCancellation()
            if let input = group.filterOptions.inputDefinitions[index] {
                layer = try layerSurface()
                if let clip = group.filterOptions.inputClip(at: index, in: group.region) {
                    layer.clip(to: try GraphicsCG.rect(clip))
                }
                try definition(input, device: device, viewport: viewport, depth: depth)(layer)
                results.append(layer)
                continue
            }
            if case .offset(let p) = step, p.x == 0, p.y == 0 {
                if let source = group.filterOptions.references[index] {
                    guard results.indices.contains(source) else { throw SVGError.invalidDocument }
                    layer = results[source]
                }
                results.append(layer)
                continue
            }
            if case .blur(0, 0) = step {
                results.append(layer)
                continue
            }
            let out = try layerSurface()
            switch step {
            case .offset(let p):
                var dx = p.x, dy = p.y
                if group.filterOptions.pixelAlignedOffsets.contains(index) {
                    let sx = Double(out.width) / rect.width, sy = Double(out.height) / rect.height
                    dx = (dx * sx).rounded() / sx
                    dy = (dy * sy).rounded() / sy
                }
                try copy(layer, rect.offsetBy(dx: dx, dy: dy), out)
            case .blend(let i, let mode):
                guard results.indices.contains(i) else { throw SVGError.invalidDocument }
                let linear = !group.filterOptions.sRGBSteps.contains(index)
                if let info = group.filterOptions.composites[index] {
                    guard results.indices.contains(info.source) else { throw SVGError.invalidDocument }
                    try filterComposite(results[info.source], results[i], out, info: info, linear: linear)
                } else if let info = group.filterOptions.displacements[index] {
                    guard results.indices.contains(info.source) else { throw SVGError.invalidDocument }
                    try displace(results[info.source], map: results[i], output: out, rect: rect, info: info, linear: linear)
                } else {
                    let savedIsFront = group.filterOptions.foregroundInputs.contains(index)
                    try filterBlend(savedIsFront ? results[i] : layer, savedIsFront ? layer : results[i],
                                    out, mode: mode, linear: linear)
                }
            case .colorMatrix(let matrix):
                if let tile = group.filterOptions.tiles[index] {
                    try renderTile(layer, out, rect: rect, tile: tile)
                } else if let noise = group.filterOptions.turbulence[index] {
                    try renderTurbulence(out, rect: rect, info: noise, linear: !group.filterOptions.sRGBSteps.contains(index))
                } else if let convolution = group.filterOptions.convolutions[index] {
                    try self.convolve(layer, out, rect: rect, info: convolution,
                                      linear: !group.filterOptions.sRGBSteps.contains(index))
                } else if let light = group.filterOptions.lighting[index] {
                    try renderLighting(layer, out, rect: rect, info: light,
                                       linear: !group.filterOptions.sRGBSteps.contains(index))
                } else if let functions = group.filterOptions.transfers[index] {
                    try componentTransfer(layer, out, functions, linear: !group.filterOptions.sRGBSteps.contains(index))
                } else if let area = group.filterOptions.floodAreas[index] {
                    out.setFillColor(red: matrix[4], green: matrix[9], blue: matrix[14], alpha: matrix[19])
                    out.fill(try GraphicsCG.rect(area))
                } else {
                    try matrixTransform(layer, out, matrix, linear: !group.filterOptions.sRGBSteps.contains(index))
                }
            case .blur(let x, let y):
                let rx = x * abs(out.ctm.a), ry = y * abs(out.ctm.d)
                let linear = !group.filterOptions.sRGBSteps.contains(index)
                if let dilate = group.filterOptions.morphologyDilates[index] {
                    try morphology(layer, out, x: rx, y: ry, dilate: dilate, linear: linear)
                } else {
                    try blur(layer, out, x: rx, y: ry, linear: linear)
                }
            }
            layer = out
            results.append(out)
        }
        for id in [group.clip, group.mask].compactMap({ $0 }) {
            let mask = try layerSurface()
            let render = try definition(id, device: device, viewport: viewport, depth: depth)
            try render(mask)
            try apply(mask, to: layer, luminance: id == group.mask && group.maskMode == .luminance,
                      linear: group.linearLuminance)
        }
        guard let image = layer.makeImage() else { throw SVGError.limitExceeded }
        let outputClip = group.filterOptions.outputIsCropped ? nil : region
        if group.blend == .colorDodge {
            // Quartz saturates color dodge before applying source alpha.
            return { ctx in try self.dodge(image, in: rect, clippedTo: outputClip, opacity: group.opacity, into: ctx) }
        }
        return { ctx in
            if let outputClip { ctx.clip(to: outputClip) }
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

extension Planner {
    // Keep unquantized alpha and two reusable float planes. Both axes operate
    // on premultiplied channels in the primitive's color space.
    private func blur(_ input: CGContext, _ output: CGContext, x: Double, y: Double, linear: Bool) throws {
        enum Pass {
            case direct(axis: Int, weights: [Float])
            case summedBoxes(axis: Int, boxes: [GaussianKernel.Box])
        }
        let count = input.width * input.height
        let sizes = [input.width, input.height]
        var passes: [Pass] = []
        var prefixLength = 0
        for (axis, sigma) in [x, y].enumerated() where sigma != 0 {
            guard let kernel = GaussianKernel(sigma: sigma, length: sizes[axis], pixels: count) else {
                throw SVGError.limitExceeded
            }
            switch kernel {
            case .direct(let half):
                passes.append(.direct(axis: axis, weights: Array(half.dropFirst().reversed()) + half))
            case .summedBoxes(let boxes):
                prefixLength = max(prefixLength, sizes[axis])
                passes.append(.summedBoxes(axis: axis, boxes: boxes))
            }
        }
        let prefixBytes = prefixLength * MemoryLayout<Float>.stride
        guard prefixBytes <= remaining else { throw SVGError.limitExceeded }
        remaining -= prefixBytes
        let prefix = prefixLength > 0 ? UnsafeMutablePointer<Float>.allocate(capacity: prefixLength) : nil
        defer { prefix?.deallocate() }
        try filterPlanes(input, output, linear: linear) { plane, scratch in
            func buffer(_ data: UnsafeMutablePointer<Float>) -> vImage_Buffer {
                vImage_Buffer(data: data, height: UInt(input.height), width: UInt(input.width),
                              rowBytes: input.width * MemoryLayout<Float>.stride)
            }
            for pass in passes {
                try Task.checkCancellation()
                switch pass {
                case .direct(let axis, let weights):
                    let n = UInt32(weights.count)
                    var from = buffer(plane), to = buffer(scratch)
                    let status = vImageConvolve_PlanarF(&from, &to, nil, 0, 0, weights,
                        axis == 0 ? 1 : n, axis == 0 ? n : 1, 0, vImage_Flags(kvImageBackgroundColorFill))
                    guard status == kvImageNoError else { throw SVGError.unsupported("blur") }
                case .summedBoxes(let axis, let boxes):
                    guard let prefix else { throw SVGError.invalidDocument }
                    let length = sizes[axis]
                    let stride = axis == 0 ? 1 : input.width
                    let lineStride = axis == 0 ? input.width : 1
                    for line in 0..<sizes[1 - axis] {
                        try Task.checkCancellation()
                        let offset = line * lineStride
                        var sum: Float = 0
                        for i in 0..<length {
                            sum += plane[offset + i * stride]
                            prefix[i] = sum
                        }
                        for i in 0..<length {
                            var value: Float = 0
                            for box in boxes {
                                let hi = min(i + box.radius, length - 1)
                                let lo = i > box.radius ? prefix[i - box.radius - 1] : 0
                                value += (prefix[hi] - lo) * box.weight
                            }
                            scratch[offset + i * stride] = value
                        }
                    }
                }
                swap(&plane, &scratch)
            }
        }
    }

    private func morphology(_ input: CGContext, _ output: CGContext, x: Double, y: Double,
                            dilate: Bool, linear: Bool) throws {
        let sizes = [input.width, input.height]
        let radii = [floor(x), floor(y)]
        guard radii.allSatisfy({ $0.isFinite && $0 >= 0 }) else { throw SVGError.invalidGeometry }
        if !dilate && radii.indices.contains(where: { radii[$0] >= Double((sizes[$0] + 1) / 2) }) {
            output.clear(output.boundingBoxOfClipPath)
            return
        }
        let capacity = max(input.width, input.height)
        let bytes = capacity * MemoryLayout<Int>.stride
        guard bytes <= remaining else { throw SVGError.limitExceeded }
        remaining -= bytes
        var queue = [Int](repeating: 0, count: capacity)
        try filterPlanes(input, output, linear: linear) { plane, scratch in
            for axis in radii.indices where radii[axis] > 0 {
                let length = sizes[axis], stride = axis == 0 ? 1 : input.width
                let radius = Int(min(radii[axis], Double(length - 1)))
                // Monotone queue: each sample enters and leaves at most once.
                for line in 0..<sizes[1 - axis] {
                    try Task.checkCancellation()
                    let base = axis == 0 ? line * input.width : line
                    var head = 0, tail = 0, next = 0
                    for i in 0..<length {
                        while head < tail && queue[head] < i - radius { head += 1 }
                        while next < length && next <= i + radius {
                            let value = plane[base + next * stride]
                            while head < tail {
                                let old = plane[base + queue[tail - 1] * stride]
                                if dilate ? old > value : old < value { break }
                                tail -= 1
                            }
                            queue[tail] = next
                            tail += 1
                            next += 1
                        }
                        let outside = i < radius || i + radius >= length
                        scratch[base + i * stride] = outside && !dilate ? 0 : plane[base + queue[head] * stride]
                    }
                }
                swap(&plane, &scratch)
            }
        }
    }

    private func filterPlanes(_ input: CGContext, _ output: CGContext, linear: Bool,
                              apply: (inout UnsafeMutablePointer<Float>, inout UnsafeMutablePointer<Float>) throws -> Void) throws {
        let count = input.width * input.height
        let bytes = count * 3 * MemoryLayout<Float>.stride
        guard bytes <= remaining else { throw SVGError.limitExceeded }
        remaining -= bytes
        input.flush()
        output.flush()
        guard let src = input.data?.assumingMemoryBound(to: UInt8.self),
              let dst = output.data?.assumingMemoryBound(to: UInt8.self) else { throw SVGError.limitExceeded }
        let alpha = UnsafeMutablePointer<Float>.allocate(capacity: 3 * count)
        defer { alpha.deallocate() }
        for channel in [3, 0, 1, 2] {
            var plane = alpha + count, scratch = alpha + 2 * count
            for row in 0..<input.height {
                try Task.checkCancellation()
                let pixels = src + row * input.bytesPerRow
                for col in 0..<input.width {
                    let a = pixels[col * 4 + 3]
                    let value = channel == 3 ? 1 : decodeChannel(pixels[col * 4 + channel], a, linear: linear)
                    plane[row * input.width + col] = Float(value * Double(a) / 255)
                }
            }
            try apply(&plane, &scratch)
            for row in 0..<output.height {
                try Task.checkCancellation()
                let pixels = dst + row * output.bytesPerRow
                for col in 0..<output.width {
                    let i = row * output.width + col
                    if channel == 3 {
                        alpha[i] = min(1, max(0, plane[i]))
                        pixels[col * 4 + 3] = UInt8((alpha[i] * 255).rounded())
                    } else {
                        let value = alpha[i] > 0 ? Double(plane[i] / alpha[i]) : 0
                        pixels[col * 4 + channel] = encodeChannel(value, Double(alpha[i]), linear: linear)
                    }
                }
            }
        }
    }
}
