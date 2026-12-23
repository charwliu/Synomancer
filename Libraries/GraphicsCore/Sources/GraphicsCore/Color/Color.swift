public struct SRGBA: Hashable, Sendable {
    public let components: SIMD4<Double>

    public init(_ r: Double, _ g: Double, _ b: Double, _ a: Double = 1) throws {
        try requireFinite(r, g, b, a)
        let rgba = SIMD4(r, g, b, a)
        guard rgba.min() >= 0, rgba.max() <= 1 else { throw GraphicsValueError.outOfRange }
        components = rgba
    }

    public func interpolated(to other: SRGBA, fraction: Double) throws -> SRGBA {
        try requireFinite(fraction)
        guard (0...1).contains(fraction) else { throw GraphicsValueError.outOfRange }
        let l = components.w * (1 - fraction), r = other.components.w * fraction
        let alpha = l + r
        guard alpha > 0 else { return try SRGBA(0, 0, 0, 0) }
        // Start from the dominant color so a small contribution is never
        // rounded away by subtracting its weight from one.
        let rgb = l >= r
            ? components + (other.components - components) * (r / alpha)
            : other.components + (components - other.components) * (l / alpha)
        return try SRGBA(rgb.x, rgb.y, rgb.z, alpha)
    }
}

public enum GraphicsSpace: Hashable, Sendable {
    case sRGB, linearSRGB, displayP3, icc(profile: [UInt8])

    func validate() throws {
        if case let .icc(profile) = self { try RGBProfile.validate(profile) }
    }
}

public struct ColorValue: Hashable, Sendable {
    public let space: GraphicsSpace
    public let channels: SIMD4<Double>

    public init(_ channels: SIMD4<Double>, in space: GraphicsSpace) throws {
        try requireFinite(channels.x, channels.y, channels.z, channels.w)
        guard (0...1).contains(channels.w) else { throw GraphicsValueError.outOfRange }
        try space.validate()
        self.channels = channels
        self.space = space
    }
}
