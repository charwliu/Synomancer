import Foundation

/// Unassociated, extended-range RGB for CSS and SVG paint. The components
/// retain their authored transfer function until sampling or raster export.
public struct RGBColor: Hashable, Sendable {
    public enum Space: Sendable {
        case sRGB, extendedSRGB, linearSRGB, displayP3, linearP3

        private var profile: ColorSpace {
            switch self {
            case .sRGB, .extendedSRGB: return .sRGB
            case .linearSRGB: return .linearSRGB
            case .displayP3, .linearP3: return .displayP3
            }
        }

        fileprivate func transform(to target: Self, rgb: SIMD3<Double>) throws -> SIMD3<Double> {
            if self == target { return rgb }
            var result = rgb
            if self == .linearP3 {
                // P3 and sRGB use the same transfer curve.
                result = try RGBTransform(from: .linearSRGB, to: .sRGB).convert(result)
            }
            if profile != target.profile {
                result = try RGBTransform(from: profile, to: target.profile).convert(result)
            }
            if target == .linearP3 {
                result = try RGBTransform(from: .sRGB, to: .linearSRGB).convert(result)
            }
            return result
        }
    }

    public let space: Space
    public let channels: SIMD4<Double>
    public var alpha: Double { channels.w }

    public init?(_ channels: SIMD4<Double>, in space: Space) {
        guard channels.indices.allSatisfy({ channels[$0].isFinite }), (0...1).contains(channels.w) else { return nil }
        self.channels = channels
        self.space = space
    }

    public init(red: Double, green: Double, blue: Double, alpha: Double) {
        self.space = .sRGB
        func unit(_ value: Double) -> Double { value.isFinite ? min(1, max(0, value)) : 0 }
        channels = .init(unit(red), unit(green), unit(blue), unit(alpha))
    }

    public init(gray: Double, alpha: Double) {
        self.init(red: gray, green: gray, blue: gray, alpha: alpha)
    }

    public func withAlpha(_ opacity: Double) -> Self? {
        Self(.init(channels.x, channels.y, channels.z, opacity), in: space)
    }

    public func converted(to target: Space) -> Self? {
        guard let rgb = try? space.transform(to: target, rgb: .init(channels.x, channels.y, channels.z)) else { return nil }
        return Self(.init(rgb, alpha), in: target)
    }

    public func boundedSRGBA() throws -> SRGBA {
        guard let c = converted(to: .sRGB)?.channels else { throw ResourceError.invalid }
        return try SRGBA(min(1, max(0, c.x)), min(1, max(0, c.y)), min(1, max(0, c.z)), alpha)
    }
}
