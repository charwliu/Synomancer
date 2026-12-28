/**
 * @file SVGSystemRenderer/Paint.swift
 * @brief 提供 CoreGraphics 色彩空间转换、路径填充与描边绘制以及线性/径向/扫描渐变渲染规划。
 */

import Foundation
import CoreGraphics
@_spi(Rendering) import GraphicsCore
@_spi(Rendering) import GraphicsCoreCG
import SVG

/**
 * @brief 将抽象色彩空间描述转换为对应的 CoreGraphics `CGColorSpace`。
 *
 * @param value 抽象色彩空间描述（sRGB、linearSRGB、Display P3 或自定义 ICC 配置数据）。
 * @return 对应的 `CGColorSpace` 实例。
 * @throws SVGError.unsupported 当平台无法创建目标色彩空间或 ICC 配置数据无效时抛出。
 */
private func space(_ value: ColorSpace, extended: Bool = false) throws -> CGColorSpace {
    let result: CGColorSpace?
    switch value {
    case .sRGB: result = CGColorSpace(name: extended ? CGColorSpace.extendedSRGB : CGColorSpace.sRGB)
    case .linearSRGB: result = CGColorSpace(name: extended ? CGColorSpace.extendedLinearSRGB : CGColorSpace.linearSRGB)
    case .displayP3: result = CGColorSpace(name: extended ? CGColorSpace.extendedDisplayP3 : CGColorSpace.displayP3)
    case .icc(let bytes): result = CGColorSpace(iccData: Data(bytes) as CFData)
    }
    guard let result else { throw SVGError.unsupported("color space") }
    return result
}

/**
 * @brief 将 `ColorValue` 转换为其所属色彩空间下的 `CGColor`。
 *
 * @param value 包含色彩空间与四通道分量的颜色值。
 * @return 构造完成的 `CGColor` 实例。
 * @throws 当色彩空间不受支持时抛出 `SVGError.unsupported`，当颜色分量构造失败时抛出 `SVGError.invalidDocument`。
 */
func color(_ value: ColorValue, extended: Bool = false) throws -> CGColor {
    let c = value.channels
    guard let result = CGColor(colorSpace: try space(value.space, extended: extended), components: [c.x,c.y,c.z,c.w])
    else { throw SVGError.invalidDocument }
    return result
}

extension Planner {
    /**
     * @brief 根据填充与描边样式为 `CGPath` 生成预先解析的绘制闭包。
     *
     * @param path 待绘制的 CoreGraphics 路径。
     * @param paint 包含填充画刷、描边画刷、填充规则与描边样式的绘制配置。
     * @param device 当前从用户空间到设备空间的仿射变换，用于渐变光栅化采样尺度估算。
     * @param fixed 非缩放描边对应的局部到视口仿射变换；为 `nil` 时按当前坐标系正常描边。
     * @return 依次执行填充与描边操作的 `Drawing` 闭包。
     * @throws 当画刷类型不受支持、颜色或变换无效、渐变色标或离屏预算超限或任务取消时抛出相应错误。
     */
    func painted(_ path: CGPath, _ paint: Paint, device: CGAffineTransform, fixed: CGAffineTransform? = nil) throws -> Drawing {
        var ops: [Drawing] = []
        for (optional, stroke) in [(paint.fill, false), (paint.stroke, true)] {
            guard let brush = optional else { continue }
            let style = stroke ? paint.style : nil
            var pointCaps: CGPath?
            let outline = try style.flatMap { style -> CGPath? in
                let join = style.outlineJoin
                let cap: CGLineCap = style.startCap == .butt ? .butt : style.startCap == .round ? .round : .square
                // Quartz ends a zero-gap pattern at the closing vertex even
                // when the phase places that vertex inside an uninterrupted dash.
                let zeroGap = style.dash.indices.contains { !$0.isMultiple(of: 2) && style.dash[$0] == 0 }
                guard join != nil || cap == .square || zeroGap else { return nil }
                var pen = fixed ?? .identity
                guard let centerline = path.copy(using: &pen) else { throw SVGError.invalidGeometry }
                let ink: CGPath
                do {
                    if cap == .square, let parts = try GraphicsCG.squarePointStrokeParts(centerline, style: style, join: join) {
                        if parts.body.isEmpty {
                            ink = parts.caps
                        } else {
                            var inverse = pen.inverted()
                            guard let caps = parts.caps.copy(using: &inverse) else { throw SVGError.invalidGeometry }
                            pointCaps = caps
                            ink = parts.body
                        }
                    } else if let join {
                        ink = try GraphicsCG.outlinedStroke(centerline, style: style, join: join, cap: cap)
                    } else if zeroGap {
                        let elements = try GraphicsCG.path(centerline)
                        // Keep native curve dashing and open paths unchanged.
                        guard elements.contains(.close), elements.allSatisfy({
                            switch $0 {
                            case .move, .line, .close: true
                            case .quad, .cubic: false
                            }
                        }) else { return nil }
                        let runs = try GraphicsCG.path(style.dashedPath(elements))
                        ink = runs.copy(strokingWithWidth: style.width, lineCap: cap,
                            lineJoin: style.join == .miter ? .miter : style.join == .round ? .round : .bevel,
                            miterLimit: style.miterLimit)
                    } else {
                        return nil
                    }
                } catch ResourceError.limitExceeded {
                    throw SVGError.limitExceeded
                }
                var user = pen.inverted()
                guard let mapped = ink.copy(using: &user) else { throw SVGError.invalidGeometry }
                return mapped
            }
            if outline?.isEmpty == true { continue }
            var bounds = (outline ?? path).boundingBoxOfPath
            if let pointCaps { bounds = bounds.union(pointCaps.boundingBoxOfPath) }
            if let style, outline == nil {
                let margin = style.width * style.miterLimit
                bounds = bounds.insetBy(dx: -margin, dy: -margin)
            }
            let ink: Drawing
            let rule: CGPathFillRule = !stroke && paint.rule == .evenOdd ? .evenOdd : .winding
            switch brush {
            case .solid, .color:
                let cg: CGColor
                if case .solid(let v) = brush { cg = try GraphicsCG.color(v) }
                else if case .color(let v) = brush { cg = try color(v) }
                else { throw SVGError.invalidDocument }
                ink = { ctx in
                    ctx.setFillColor(cg)
                    ctx.fillPath(using: rule)
                }
            case .gradient(let definition):
                let t = try GraphicsCG.transform(definition.toUser)
                let gradient = try gradientDrawing(definition, bounds.applying(t.inverted()),
                                                   device: t.concatenating(device))
                ink = { ctx in
                    ctx.clip(using: rule)
                    ctx.concatenate(t)
                    gradient(ctx)
                }
            default: throw SVGError.unsupported("brush")
            }
            ops.append { [pointCaps] ctx in
                ctx.saveGState()
                ctx.addPath(outline ?? path)
                if let pointCaps, !pointCaps.isEmpty, let outline {
                    // Quartz can truncate edge coverage on a compound fill. Only
                    // separate solid ink when even a shared edge pixel is excluded.
                    switch brush {
                    case .solid, .color:
                        var ctm = ctx.ctm
                        let guardBox = pointCaps.boundingBoxOfPath.applying(ctm).insetBy(dx: -1, dy: -1)
                        if !guardBox.isInfinite, !guardBox.isNull,
                           let body = outline.copy(using: &ctm),
                           !body.intersects(CGPath(rect: guardBox, transform: nil), using: .winding) {
                            ink(ctx)
                        }
                    default: break
                    }
                    ctx.addPath(pointCaps)
                }
                if let style, outline == nil {
                    if let fixed { ctx.concatenate(fixed.inverted()) }
                    ctx.setLineWidth(style.width)
                    ctx.setMiterLimit(style.miterLimit)
                    ctx.setLineJoin(style.join == .miter ? .miter : style.join == .round ? .round : .bevel)
                    ctx.setLineCap(style.startCap == .butt ? .butt : style.startCap == .round ? .round : .square)
                    ctx.setLineDash(phase: style.phase, lengths: style.dash.map { CGFloat($0) })
                    ctx.replacePathWithStrokedPath()
                    if let fixed { ctx.concatenate(fixed) }
                }
                ink(ctx)
                ctx.restoreGState()
            }
        }
        return { ctx in for op in ops { op(ctx) } }
    }

    /**
     * @brief 构造线性、径向或扫描渐变的 CoreGraphics 绘制闭包，并按扩散模式展开重复或镜像周期。
     *
     * @param definition 共享渐变定义。
     * @param bounds 渐变空间内待覆盖的绘制边界矩形。
     * @param device 从渐变空间到设备空间的仿射变换，用于计算扫描渐变离屏采样分辨率。
     * @return 在当前裁剪区域内绘制该渐变的 `Drawing` 闭包。
     * @throws 当扩散周期、色标数或表面预算超限、径向扩散无界、几何参数非法或任务取消时抛出相应错误。
     */
    private func gradientDrawing(_ definition: GraphicsCore.Gradient, _ bounds: CGRect,
                                 device: CGAffineTransform) throws -> Drawing {
        let stops = definition.stops, interpolation = definition.interpolation, spread = definition.spread
        let corners = [bounds.minX, bounds.maxX].flatMap { x in
            [bounds.minY, bounds.maxY].map { y in CGPoint(x: x, y: y) }
        }
        var lo = 0, hi = 1
        let draw: (CGContext, CGGradient) -> Void
        let options: CGGradientDrawingOptions = [.drawsBeforeStartLocation, .drawsAfterEndLocation]
        switch definition.geometry {
        case .linear(let a, let b):
            let dx = b.x - a.x, dy = b.y - a.y
            if spread != .pad {
                for p in corners {
                    let u = ((p.x - a.x) * dx + (p.y - a.y) * dy) / (dx * dx + dy * dy)
                    guard abs(u) < 4096 else { throw SVGError.limitExceeded }
                    lo = min(lo, Int(floor(u)))
                    hi = max(hi, Int(ceil(u)))
                }
            }
            let start = CGPoint(x: a.x + dx * Double(lo), y: a.y + dy * Double(lo))
            let end = CGPoint(x: a.x + dx * Double(hi), y: a.y + dy * Double(hi))
            draw = { $0.drawLinearGradient($1, start: start, end: end, options: options) }
        case .radial(let c, let r, let f, let fr):
            let dx = c.x - f.x, dy = c.y - f.y
            if spread != .pad {
                let step = r - fr - hypot(dx, dy)
                guard step > 0 else { throw SVGError.unsupported("unbounded radial spread") }
                for p in corners {
                    let u = hypot(p.x - f.x, p.y - f.y) / step
                    guard u < 4096 else { throw SVGError.limitExceeded }
                    hi = max(hi, Int(ceil(u)))
                }
            }
            let start = try GraphicsCG.point(f)
            let end = CGPoint(x: f.x + dx * Double(hi), y: f.y + dy * Double(hi))
            let radius = fr + (r - fr) * Double(hi)
            draw = { $0.drawRadialGradient($1, startCenter: start, startRadius: fr,
                                            endCenter: end, endRadius: radius, options: options) }
        case .sweep:
            draw = { $0.drawLinearGradient($1, start: .init(x: 0.5, y: 0),
                                           end: .init(x: CGFloat($0.width) - 0.5, y: 0), options: options) }
        }
        let count = hi - lo
        guard stops.count + 2 <= min(65536, remainingStops) / count else { throw SVGError.limitExceeded }
        remainingStops -= (stops.count + 2) * count
        var colors: [CGColor] = [], locations: [CGFloat] = []
        let base = try stops.map { try color($0.color) }
        for cycle in lo..<hi {
            try Task.checkCancellation()
            let reverse = spread == .reflect && !cycle.isMultiple(of: 2)
            colors.append(base[reverse ? stops.count - 1 : 0])
            locations.append(CGFloat(cycle - lo) / CGFloat(count))
            for i in stops.indices {
                let j = reverse ? stops.count - 1 - i : i
                colors.append(base[j])
                let offset = reverse ? 1 - stops[j].offset : stops[j].offset
                locations.append((Double(cycle - lo) + offset) / Double(hi - lo))
            }
            colors.append(base[reverse ? 0 : stops.count - 1])
            locations.append(CGFloat(cycle + 1 - lo) / CGFloat(count))
        }
        guard let gradient = CGGradient(colorsSpace: try space(interpolation), colors: colors as CFArray, locations: locations)
        else { throw SVGError.invalidGeometry }
        if case .sweep(let center, let start, let end) = definition.geometry {
            // Sample a Core Graphics ramp in polar coordinates on the device grid.
            guard remaining >= 4096, end > start else { throw SVGError.limitExceeded }
            remaining -= 4096
            let ramp = try bitmap(1024, 1)
            draw(ramp, gradient)
            let output = try surface(bounds, device)
            guard let colors = ramp.data?.assumingMemoryBound(to: UInt32.self),
                  let pixels = output.data?.assumingMemoryBound(to: UInt32.self) else { throw SVGError.limitExceeded }
            let dx = bounds.width / Double(output.width), dy = bounds.height / Double(output.height)
            for y in 0..<output.height {
                try Task.checkCancellation()
                let py = bounds.minY + (Double(y) + 0.5) * dy - center.y
                for x in 0..<output.width {
                    let px = bounds.minX + (Double(x) + 0.5) * dx - center.x
                    var angle = (atan2(py, px) - start).truncatingRemainder(dividingBy: 2 * .pi)
                    if angle < 0 { angle += 2 * .pi }
                    var u = angle / (end - start)
                    guard u.isFinite else { throw SVGError.invalidGeometry }
                    switch spread {
                    case .pad: u = min(1, u)
                    case .reflect: u = 1 - abs(u.truncatingRemainder(dividingBy: 2) - 1)
                    default: u -= floor(u)
                    }
                    pixels[y * output.width + x] = colors[Int((u * 1023).rounded())]
                }
            }
            guard let image = output.makeImage() else { throw SVGError.limitExceeded }
            return { blit(image, in: bounds, to: $0) }
        }
        return { draw($0, gradient) }
    }
}
