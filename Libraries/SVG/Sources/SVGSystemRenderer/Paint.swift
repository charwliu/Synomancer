import Foundation
import CoreGraphics
import GraphicsCore
import GraphicsCoreCG
import SVG

private func space(_ value: GraphicsSpace) throws -> CGColorSpace {
    let result: CGColorSpace?
    switch value {
    case .sRGB: result = CGColorSpace(name: CGColorSpace.sRGB)
    case .linearSRGB: result = CGColorSpace(name: CGColorSpace.linearSRGB)
    case .displayP3: result = CGColorSpace(name: CGColorSpace.displayP3)
    case .icc(let bytes): result = CGColorSpace(iccData: Data(bytes) as CFData)
    }
    guard let result else { throw SVGError.unsupported("color space") }
    return result
}

private func color(_ value: ColorValue) throws -> CGColor {
    let c = value.channels
    guard let result = CGColor(colorSpace: try space(value.space), components: [c.x,c.y,c.z,c.w])
    else { throw SVGError.invalidDocument }
    return result
}

extension Planner {
    func painted(_ path: CGPath, _ paint: Paint, device: CGAffineTransform, fixed: CGAffineTransform? = nil) throws -> Drawing {
        var ops: [Drawing] = []
        for (optional, stroke) in [(paint.fill, false), (paint.stroke, true)] {
            guard let brush = optional else { continue }
            let style = stroke ? paint.style : nil
            var bounds = path.boundingBoxOfPath
            if let style {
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
            case .gradient(let geometry, let stops, let interpolation, let spread, let placement):
                let t = try GraphicsCG.transform(placement)
                let gradient = try gradientDrawing(geometry, stops, interpolation, spread, bounds.applying(t.inverted()),
                                                   device: t.concatenating(device))
                ink = { ctx in
                    ctx.clip(using: rule)
                    ctx.concatenate(t)
                    gradient(ctx)
                }
            default: throw SVGError.unsupported("brush")
            }
            ops.append { ctx in
                ctx.saveGState()
                ctx.addPath(path)
                if let style {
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

    private func gradientDrawing(_ geometry: GradientGeometry, _ stops: [ColorStop], _ interpolation: GraphicsSpace,
                                 _ spread: SpreadMode, _ bounds: CGRect, device: CGAffineTransform) throws -> Drawing {
        let corners = [bounds.minX, bounds.maxX].flatMap { x in
            [bounds.minY, bounds.maxY].map { y in CGPoint(x: x, y: y) }
        }
        var lo = 0, hi = 1
        let draw: (CGContext, CGGradient) -> Void
        let options: CGGradientDrawingOptions = [.drawsBeforeStartLocation, .drawsAfterEndLocation]
        switch geometry {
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
        if case .sweep(let center, let start, let end) = geometry {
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
