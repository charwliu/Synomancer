import CoreGraphics
import Foundation
import GraphicsCore

extension ColorSpace {
    func inputSpace(extended: Bool = false) throws -> CGColorSpace {
        let result: CGColorSpace?
        switch self {
        case .sRGB: result = CGColorSpace(name: extended ? CGColorSpace.extendedSRGB : CGColorSpace.sRGB)
        case .linearSRGB: result = CGColorSpace(name: extended ? CGColorSpace.extendedLinearSRGB : CGColorSpace.linearSRGB)
        case .displayP3: result = CGColorSpace(name: extended ? CGColorSpace.extendedDisplayP3 : CGColorSpace.displayP3)
        case .icc(let profile): result = CGColorSpace(iccData: Data(profile) as CFData)
        }
        guard let result, result.model == .rgb else { throw MVGError.unsupportedFeature }
        return result
    }
}

/// Stops stay in the interpolation space until a ramp sample is ready for packing.
struct InputConversion {
    private let spaces: (CGColorSpace, CGColorSpace)?
    private let encodeLinear: Bool
    private let decodeLinear: Bool

    init(from source: ColorSpace, to destination: ColorSpace) throws {
        encodeLinear = source == .linearSRGB && destination == .sRGB
        decodeLinear = source == .sRGB && destination == .linearSRGB
        if source == destination || encodeLinear || decodeLinear {
            spaces = nil
        } else {
            spaces = try (source.inputSpace(extended: true), destination.inputSpace(extended: true))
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
        } else if let (source, destination) = spaces {
            let components = [CGFloat(rgba.x), CGFloat(rgba.y), CGFloat(rgba.z), 1]
            guard let color = CGColor(colorSpace: source, components: components),
                  let values = color.converted(to: destination, intent: .relativeColorimetric, options: nil)?.components,
                  values.count == 4 else { throw MVGError.unsupportedFeature }
            for index in 0..<3 { result[index] = Float(values[index]) }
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
