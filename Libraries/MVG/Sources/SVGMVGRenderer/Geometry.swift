import Foundation
import GraphicsCore
import MVG

func matrix(_ t: Affine2D) -> Matrix64 {
    Matrix64(a: t.a, b: t.b, c: t.c, d: t.d, tx: t.tx, ty: t.ty)
}

func rect(_ r: Rect2D) -> CGRect {
    CGRect(x: r.origin.x, y: r.origin.y, width: r.size.width, height: r.size.height)
}

func point(_ p: Point2D) -> Point64 { .init(p.x, p.y) }

func path(_ elements: [PathElement2D], _ t: Matrix64 = .identity) -> Path64 {
    func p(_ v: Point2D) -> Point64 {
        Point64(t.a * v.x + t.c * v.y + t.tx, t.b * v.x + t.d * v.y + t.ty)
    }
    return elements.map {
        switch $0 {
        case .move(let v): return .move(p(v))
        case .line(let v): return .line(p(v))
        case .quad(let v, let w): return .quad(p(v), p(w))
        case .cubic(let u, let v, let w): return .cubic(p(u), p(v), p(w))
        case .close: return .close
        }
    }
}

func rule(_ value: GraphicsCore.FillRule) -> MVG.FillRule { value == .evenOdd ? .evenOdd : .nonZero }

func stroke(_ s: StrokeStyle) -> Stroke64 {
    func cap(_ c: LineCap) -> Stroke.Cap { c == .round ? .round : c == .square ? .square : .butt }
    return Stroke64(width: s.width, join: s.join == .miter ? .miter : s.join == .bevel ? .bevel : .round,
                    startCap: cap(s.startCap), endCap: cap(s.endCap), miterLimit: s.miterLimit,
                    dash: s.dash, phase: s.phase)
}

private func rgba(_ c: SIMD4<Double>) throws -> RGBA {
    guard c.min() >= 0, c.max() <= 1 else { throw MVGError.unsupportedFeature }
    return RGBA(Float(c.x), Float(c.y), Float(c.z), Float(c.w))
}

private func color(_ c: ColorValue) throws -> RGBA {
    guard c.space == .sRGB else { throw MVGError.unsupportedFeature }
    return try rgba(c.channels)
}

// Geometry is lowered into paint space only after stroke expansion.
struct Ink {
    let brush: MVG.Brush
    var placement = Matrix64.identity

    init(_ source: GraphicsCore.Brush) throws {
        switch source {
        case .solid(let c): brush = .solid(try rgba(c.components))
        case .color(let c): brush = .solid(try color(c))
        case .gradient(let shape, let stops, let space, let spread, let t):
            guard space == .sRGB || space == .linearSRGB else { throw MVGError.unsupportedFeature }
            let values = try stops.map { Gradient.Stop(Float($0.offset), try color($0.color)) }
            var gradient = Gradient(values, extend: spread == .pad ? .pad : spread == .reflect ? .reflect : .repeatPattern)
            gradient.linearLight = space == .linearSRGB
            placement = matrix(t)
            switch shape {
            case .linear(let start, let end):
                brush = .linear(gradient, from: point(start), to: point(end))
            case .radial(let center, let radius, let focus, let inner):
                let offset = point(focus) - point(center)
                gradient.innerRatio = inner / radius
                gradient.focalOffset = offset / radius
                if center == focus, inner == radius {
                    guard let last = stops.last else { throw MVGError.invalidResource }
                    brush = .solid(try color(last.color))
                    return
                }
                brush = .radial(gradient, center: point(center), radius: radius)
            case .sweep(let center, let start, let end):
                let local = Matrix64(translationX: center.x, y: center.y).rotated(by: start)
                placement = local.concatenating(placement)
                brush = .sweep(gradient, center: .zero, startRadians: 0, endRadians: end - start)
            }
        default: throw MVGError.unsupportedFeature
        }
    }
}
