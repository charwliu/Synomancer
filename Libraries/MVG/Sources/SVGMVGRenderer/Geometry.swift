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

// A fill can be expressed in gradient space by applying the inverse to its
// geometry. Strokes retain their user-space width, so only transform the brush.
struct Ink {
    let brush: MVG.Brush
    var placement = Matrix64.identity

    init(_ source: GraphicsCore.Brush, stroke: Bool = false) throws {
        switch source {
        case .solid(let c): brush = .solid(try rgba(c.components))
        case .color(let c): brush = .solid(try color(c))
        case .gradient(let shape, let stops, let space, let spread, let t):
            guard space == .sRGB else { throw MVGError.unsupportedFeature }
            let values = try stops.map { Gradient.Stop(Float($0.offset), try color($0.color)) }
            let gradient = Gradient(values, extend: spread == .pad ? .pad : spread == .reflect ? .reflect : .repeatPattern)
            let inverse = try Geometry64.inverse(t)
            if !stroke { placement = matrix(t) }
            switch shape {
            case .linear(let start, let end):
                if stroke {
                    // Gradient parameter is a covector under shear and nonuniform scale.
                    let delta = point(end) - point(start)
                    let n = Point64(inverse.a * delta.x + inverse.b * delta.y,
                                    inverse.c * delta.x + inverse.d * delta.y)
                    let a = Point64(t.a * start.x + t.c * start.y + t.tx, t.b * start.x + t.d * start.y + t.ty)
                    let b = a + n * ((delta * delta).sum() / (n * n).sum())
                    brush = .linear(gradient, from: a, to: b)
                } else { brush = .linear(gradient, from: point(start), to: point(end)) }
            case .radial(let center, let radius, let focus, let inner):
                guard center == focus, inner == 0 else { throw MVGError.unsupportedFeature }
                if stroke {
                    guard t.a * t.c + t.b * t.d == 0, hypot(t.a,t.b) == hypot(t.c,t.d)
                    else { throw MVGError.unsupportedFeature }
                    let c = Point64(t.a * center.x + t.c * center.y + t.tx, t.b * center.x + t.d * center.y + t.ty)
                    brush = .radial(gradient, center: c, radius: radius * hypot(t.a,t.b))
                } else { brush = .radial(gradient, center: point(center), radius: radius) }
            case .sweep: throw MVGError.unsupportedFeature
            }
        default: throw MVGError.unsupportedFeature
        }
    }
}
