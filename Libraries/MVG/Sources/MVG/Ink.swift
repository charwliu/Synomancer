import Foundation
import GraphicsCore

private func rgba(_ c: SIMD4<Double>) throws -> RGBA {
    guard c.min() >= 0, c.max() <= 1 else { throw MVGError.unsupportedFeature }
    return RGBA(Float(c.x), Float(c.y), Float(c.z), Float(c.w))
}

private func color(_ c: ColorValue) throws -> RGBA {
    // A recording may be prepared for multiple targets. Delay gamut clipping until encoding.
    let v = try InputConversion(from: c.space, to: .sRGB).apply(SIMD4<Float>(c.channels))
    return RGBA(v.x, v.y, v.z, v.w)
}

// Geometry is lowered into paint space only after stroke expansion.
struct Ink {
    let brush: RasterBrush
    private(set) var placement = Affine2D.identity

    init(_ source: GraphicsCore.Brush, alpha: Gradient.AlphaInterpolation = .premultiplied) throws {
        _ = try GraphicsCore.Paint(fill: source)
        switch source {
        case .solid(let c): brush = .solid(try rgba(c.components))
        case .color(let c): brush = .solid(try color(c))
        case .gradient(let definition):
            let space = definition.interpolation, spread = definition.spread
            var previous: (ColorSpace, InputConversion)?
            let values = try definition.stops.map { stop in
                let conversion: InputConversion
                if let cached = previous, cached.0 == stop.color.space {
                    conversion = cached.1
                } else {
                    conversion = try InputConversion(from: stop.color.space, to: space)
                    previous = (stop.color.space, conversion)
                }
                let v = try conversion.apply(SIMD4<Float>(stop.color.channels))
                return Gradient.Stop(position: stop.offset, RGBA(v.x, v.y, v.z, v.w))
            }
            var gradient = Gradient(values, extend: spread == .pad ? .pad : spread == .reflect ? .reflect : .repeatPattern)
            gradient.interpolation = space
            gradient.alphaInterpolation = alpha
            placement = definition.toUser
            switch definition.geometry {
            case .linear(let start, let end):
                brush = .linear(gradient, from: start, to: end)
            case .radial(let center, let radius, let focus, let inner):
                let offset = SIMD2(focus.x - center.x, focus.y - center.y)
                gradient.innerRatio = inner / radius
                gradient.focalOffset = offset / radius
                if center == focus, inner == radius {
                    guard let last = definition.stops.last else { throw MVGError.invalidResource }
                    brush = .solid(try color(last.color))
                    return
                }
                brush = .radial(gradient, center: center, radius: radius)
            case .sweep(let center, let start, let end):
                let local = Affine2D(translationX: center.x, y: center.y).rotated(by: start)
                placement = try placement.compose(local)
                brush = .sweep(gradient, center: .init(x: 0, y: 0), startRadians: 0, endRadians: end - start)
            }
        case .image(let id, let transform):
            brush = .image(id, imageToUser: transform, extend: .pad)
        case .pattern(let pattern):
            let unit = try pattern.toUser.scaledBy(x: pattern.step.width, y: pattern.step.height).checked()
            brush = .image(pattern.tile, imageToUser: unit, extend: .repeatPattern)
        }
    }
}
