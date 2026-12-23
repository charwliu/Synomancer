import Foundation
import GraphicsCore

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
    let brush: RasterBrush
    private(set) var placement = Affine2D.identity

    init(_ source: GraphicsCore.Brush) throws {
        _ = try GraphicsCore.Paint(fill: source)
        switch source {
        case .solid(let c): brush = .solid(try rgba(c.components))
        case .color(let c): brush = .solid(try color(c))
        case .gradient(let shape, let stops, let space, let spread, let t):
            guard space == .sRGB || space == .linearSRGB else { throw MVGError.unsupportedFeature }
            let values = try stops.map { Gradient.Stop(Float($0.offset), try color($0.color)) }
            var gradient = Gradient(values, extend: spread == .pad ? .pad : spread == .reflect ? .reflect : .repeatPattern)
            gradient.linearLight = space == .linearSRGB
            placement = t
            switch shape {
            case .linear(let start, let end):
                brush = .linear(gradient, from: start, to: end)
            case .radial(let center, let radius, let focus, let inner):
                // Reject shrinking circles before committing any part of the draw.
                guard inner <= radius else { throw MVGError.unsupportedFeature }
                let offset = SIMD2(focus.x - center.x, focus.y - center.y)
                gradient.innerRatio = inner / radius
                gradient.focalOffset = offset / radius
                if center == focus, inner == radius {
                    guard let last = stops.last else { throw MVGError.invalidResource }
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
