import Foundation
@_spi(Rendering) import GraphicsCore

/// Stops stay in the interpolation space until a ramp sample is ready for packing.
struct InputConversion {
    private let transform: RGBTransform?
    private let encodeLinear: Bool
    private let decodeLinear: Bool

    init(from source: ColorSpace, to destination: ColorSpace) throws {
        encodeLinear = source == .linearSRGB && destination == .sRGB
        decodeLinear = source == .sRGB && destination == .linearSRGB
        if source == destination || encodeLinear || decodeLinear {
            transform = nil
        } else {
            transform = try RGBTransform(from: source, to: destination)
        }
    }

    func apply(_ rgba: SIMD4<Float>) throws -> SIMD4<Float> {
        guard rgba.x.isFinite, rgba.y.isFinite, rgba.z.isFinite else { throw MVGError.unsupportedFeature }
        if decodeLinear { return try Self.linear(rgba) }
        var result = rgba
        if encodeLinear {
            for index in 0..<3 {
                let x = rgba[index]
                let magnitude = abs(x)
                result[index] = magnitude <= 0.0031308 ? x * 12.92 : copysign(1.055 * pow(magnitude, 1 / 2.4) - 0.055, x)
            }
        } else if let transform {
            let v = try transform.convert(.init(Double(rgba.x), Double(rgba.y), Double(rgba.z)))
            for i in 0..<3 { result[i] = Float(v[i]) }
        }
        guard result.x.isFinite, result.y.isFinite, result.z.isFinite else { throw MVGError.unsupportedFeature }
        return result
    }

    static func linear(_ c: SIMD4<Float>) throws -> SIMD4<Float> {
        var result = c
        for i in 0..<3 {
            let x = abs(c[i])
            result[i] = x <= 0.04045 ? c[i] / 12.92 : copysign(pow((x + 0.055) / 1.055, 2.4), c[i])
        }
        guard result.x.isFinite, result.y.isFinite, result.z.isFinite,
              (0...1).contains(c.w) else { throw MVGError.unsupportedFeature }
        return result
    }

    func workingColor(_ channels: SIMD4<Float>) throws -> RGBA {
        let v = try apply(channels)
        return RGBA(max(0, min(1, v.x)), max(0, min(1, v.y)), max(0, min(1, v.z)), v.w)
    }
}
