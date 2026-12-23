/**
 * @file Color.swift
 * @brief 定义 sRGB 颜色值、色彩空间与带色彩空间标注的通用四通道颜色表示。
 */

/**
 * @brief 表示分量归一化至 `[0, 1]` 区间的 sRGB + Alpha 颜色值。
 */
public struct SRGBA: Hashable, Sendable {
    /// @brief 依次存储 `(r, g, b, a)` 四个分量的向量，各分量均位于 `[0, 1]` 范围内。
    public let components: SIMD4<Double>

    /**
     * @brief 使用红、绿、蓝及透明度分量初始化 sRGB 颜色值。
     *
     * @param r 红色分量，取值范围 `[0, 1]`。
     * @param g 绿色分量，取值范围 `[0, 1]`。
     * @param b 蓝色分量，取值范围 `[0, 1]`。
     * @param a 不透明度分量，取值范围 `[0, 1]`，默认为 `1`。
     * @throws GraphicsValueError.nonFinite 当任意分量为 NaN 或无穷大时抛出。
     * @throws GraphicsValueError.outOfRange 当任意分量超出 `[0, 1]` 区间时抛出。
     */
    public init(_ r: Double, _ g: Double, _ b: Double, _ a: Double = 1) throws {
        try requireFinite(r, g, b, a)
        let rgba = SIMD4(r, g, b, a)
        guard rgba.min() >= 0, rgba.max() <= 1 else { throw GraphicsValueError.outOfRange }
        components = rgba
    }

    /**
     * @brief 在预乘透明度空间中将当前颜色按指定比例向目标颜色线性插值。
     *
     * @param other 插值终点的目标颜色。
     * @param fraction 插值比例，取值范围 `[0, 1]`，`0` 和 `1` 分别对应起点和终点。若所选端点完全透明，结果为透明黑色。
     * @return 插值后的非预乘 sRGB 颜色值；当合成透明度为 `0` 时返回全透明黑色。
     * @throws GraphicsValueError.nonFinite 当 `fraction` 为非有限值时抛出。
     * @throws GraphicsValueError.outOfRange 当 `fraction` 超出 `[0, 1]` 区间时抛出。
     */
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

/**
 * @brief 表示颜色值或图像资源所使用的色彩空间。
 */
public enum ColorSpace: Hashable, Sendable {
    /// @brief 标准 sRGB 色彩空间。
    case sRGB
    /// @brief 线性光 sRGB 色彩空间。
    case linearSRGB
    /// @brief Apple Display P3 广色域色彩空间。
    case displayP3
    /// @brief 由嵌入的 ICC 配置文件字节定义的自定义 RGB 色彩空间。
    case icc(profile: [UInt8])

    /**
     * @brief 校验当前色彩空间配置是否合法。
     *
     * @note 仅当色彩空间为 `.icc` 时执行 ICC 配置文件二进制结构与可逆性校验。
     * @throws ResourceError 当嵌入的 ICC 配置文件无效、不受支持或超出大小限制时抛出。
     */
    func validate() throws {
        if case let .icc(profile) = self { try RGBProfile.validate(profile) }
    }
}

/**
 * @brief 表示绑定特定色彩空间的四通道颜色值（支持宽色域或扩展动态范围通道值）。
 */
public struct ColorValue: Hashable, Sendable {
    /// @brief 颜色通道所处的色彩空间。
    public let space: ColorSpace
    /// @brief 四通道向量 `(c0, c1, c2, alpha)`，其中前三个通道为色彩分量，第四通道为位于 `[0, 1]` 的透明度。
    public let channels: SIMD4<Double>

    /**
     * @brief 使用四通道分量和目标色彩空间初始化颜色值。
     *
     * @param channels 四通道数值向量，所有分量必须有限且 `channels.w` 必须在 `[0, 1]` 范围内。
     * @param space 该颜色所属的色彩空间。
     * @throws GraphicsValueError.nonFinite 当任意通道为非有限值时抛出。
     * @throws GraphicsValueError.outOfRange 当透明度通道 `channels.w` 超出 `[0, 1]` 区间时抛出。
     * @throws ResourceError 当 `space` 包含非法或不受支持的 ICC 配置文件时抛出。
     */
    public init(_ channels: SIMD4<Double>, in space: ColorSpace) throws {
        try requireFinite(channels.x, channels.y, channels.z, channels.w)
        guard (0...1).contains(channels.w) else { throw GraphicsValueError.outOfRange }
        try space.validate()
        self.channels = channels
        self.space = space
    }
}
