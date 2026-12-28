import CoreGraphics
import GraphicsCore
import GraphicsCoreCG

extension Gradient {
    /// Half-plane or nested disk containing all parameters up to a stitch.
    func maskPrefix(_ offset: Double, in bounds: CGRect) throws -> CGPath {
        var transform = try GraphicsCG.transform(toUser)
        switch geometry {
        case .linear(let start, let end):
            let dx = end.x - start.x, dy = end.y - start.y
            let length = hypot(dx, dy)
            guard length > 0 else { throw PDFUnsupported("mask shading axis") }
            transform = CGAffineTransform(a: dx / length, b: dy / length, c: -dy / length,
                                          d: dx / length, tx: start.x, ty: start.y).concatenating(transform)
            let box = bounds.applying(transform.inverted()).insetBy(dx: -1, dy: -1)
            let limit = min(box.maxX, length * offset)
            guard limit > box.minX else { return CGMutablePath() }
            return CGPath(rect: CGRect(x: box.minX, y: box.minY, width: limit - box.minX, height: box.height),
                          transform: &transform)
        case .radial(let end, let outer, let start, let inner):
            let radius = inner + (outer - inner) * offset
            let x = start.x + (end.x - start.x) * offset
            let y = start.y + (end.y - start.y) * offset
            return CGPath(ellipseIn: CGRect(x: x - radius, y: y - radius, width: 2 * radius, height: 2 * radius),
                          transform: &transform)
        case .sweep: throw PDFUnsupported("sweep mask shading")
        }
    }

    /// A connected visible component projects onto one continuous interval of
    /// the ramp. Keep only those intervals, including their interpolated edges.
    /// Fill gaps from the new endpoints so the PDF cannot reveal hidden stops
    /// even if its clipping operators are subsequently removed.
    func retainingColors(in path: CGPath, rule: CGPathFillRule, budget: inout Int) throws -> Gradient {
        var inverse = try GraphicsCG.transform(toUser).inverted()
        let local = try require(path.copy(using: &inverse))
        var intervals = [ClosedRange<Double>]()
        let components = local.componentsSeparated(using: rule)
        guard !components.isEmpty, components.count <= 4096 else { throw PDFUnsupported("shading components") }
        for component in components {
            try Task.checkCancellation()
            switch geometry {
            case .linear(let a, let b):
                let dx = b.x - a.x, dy = b.y - a.y
                let length = hypot(dx, dy)
                var axis = CGAffineTransform(a: dx / length, b: dy / length, c: -dy / length,
                                             d: dx / length, tx: a.x, ty: a.y).inverted()
                let box = try require(component.copy(using: &axis)).boundingBoxOfPath
                guard box.minX.isFinite, box.maxX.isFinite else { throw PDFUnsupported("shading projection") }
                intervals.append(max(0, min(1, box.minX / length))...max(0, min(1, box.maxX / length)))
            case .radial(let end, let outer, let start, let inner):
                intervals.append(try radialInterval(component, start, inner, end, outer, &budget))
            case .sweep: throw PDFUnsupported("sweep shading")
            }
        }

        var visible = [ClosedRange<Double>]()
        for range in intervals.sorted(by: { $0.lowerBound < $1.lowerBound }) {
            if let last = visible.last, range.lowerBound <= last.upperBound {
                visible[visible.count - 1] = last.lowerBound...max(last.upperBound, range.upperBound)
            } else {
                visible.append(range)
            }
        }
        budget -= stops.count + visible.count * 2
        guard budget >= 0 else { throw PDFUnsupported("shading color budget") }
        if visible == [0...1] { return self }

        // Walk the sorted stops once. At a discontinuity take the right
        // color for a lower bound and the left color for an upper bound.
        var index = 0
        var kept = [ColorStop]()
        func edge(_ t: Double) throws -> ColorStop {
            if index == 0 { return try ColorStop(offset: t, color: stops[0].color) }
            let a = stops[index - 1]
            if a.offset == t || index == stops.count { return try ColorStop(offset: t, color: a.color) }
            let b = stops[index]
            if b.offset == t { return b }
            let u = (t - a.offset) / (b.offset - a.offset)
            let channels = a.color.channels + (b.color.channels - a.color.channels) * u
            return try ColorStop(offset: t, color: ColorValue(channels, in: .sRGB))
        }
        for range in visible {
            let lo = range.lowerBound, hi = range.upperBound
            while index < stops.count && stops[index].offset <= lo { index += 1 }
            kept.append(try edge(lo))
            if lo == hi { continue }
            while index < stops.count && stops[index].offset < hi {
                kept.append(stops[index])
                index += 1
            }
            kept.append(try edge(hi))
        }
        if let first = kept.first, first.offset > 0 { kept.insert(try ColorStop(offset: 0, color: first.color), at: 0) }
        if let last = kept.last, last.offset < 1 { kept.append(try ColorStop(offset: 1, color: last.color)) }
        return Gradient(geometry: geometry, stops: kept, interpolation: interpolation, spread: spread, toUser: toUser)
    }

    /// PDFCore accepts strictly nested circles. As the parameter increases
    /// their disks grow monotonically, even when their centers move. Find the
    /// first disk touching this component and the first enclosing it.
    private func radialInterval(_ path: CGPath, _ a: Point2D, _ r0: Double, _ b: Point2D, _ r1: Double,
                                _ budget: inout Int) throws -> ClosedRange<Double> {
        var scale = CGAffineTransform(scaleX: 1 / r1, y: 1 / r1)
        let normalized = try require(path.copy(using: &scale))
        let start = SIMD2(a.x / r1, a.y / r1), delta = SIMD2((b.x - a.x) / r1, (b.y - a.y) / r1)
        let inner = r0 / r1
        var edges = [(SIMD2<Double>, SIMD2<Double>)]()
        var first = SIMD2<Double>.zero, last = first
        var invalid = false
        normalized.flattened(threshold: 0.000001).applyWithBlock { item in
            guard edges.count < 100_000 else { invalid = true; return }
            let element = item.pointee
            switch element.type {
            case .moveToPoint, .addLineToPoint:
                let p = SIMD2(Double(element.points[0].x), Double(element.points[0].y))
                if element.type == .moveToPoint { first = p } else { edges.append((last, p)) }
                last = p
            case .closeSubpath: edges.append((last, first))
            default: invalid = true
            }
        }
        budget -= edges.count * 64
        guard !invalid, !edges.isEmpty, budget >= 0 else { throw PDFUnsupported("radial shading complexity") }
        func boundary(enclosing: Bool) -> Double {
            if !enclosing && normalized.contains(CGPoint(x: start.x, y: start.y)) { return 0 }
            var lo = 0.0, hi = 1.0
            for _ in 0..<32 {
                let t = (lo + hi) * 0.5
                let center = start + delta * t
                let radius = inner + (1 - inner) * t
                var hit = enclosing
                for (p, q) in edges {
                    var v = p - center
                    if !enclosing {
                        let direction = q - p
                        let length2 = (direction * direction).sum()
                        if length2 > 0 { v += direction * max(0, min(1, -(v * direction).sum() / length2)) }
                    }
                    if ((v * v).sum() <= radius * radius) != enclosing {
                        hit = !enclosing
                        break
                    }
                }
                if hit { hi = t } else { lo = t }
            }
            return enclosing ? hi : lo
        }
        let low = boundary(enclosing: false), high = boundary(enclosing: true)
        guard low <= high else { throw PDFUnsupported("radial shading interval") }
        return low...high
    }
}
