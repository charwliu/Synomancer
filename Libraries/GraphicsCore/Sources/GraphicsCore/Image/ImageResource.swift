/**
 * @file ImageResource.swift
 * @brief 定义位图像素格式、显示方向以及已解码图像资源数据结构。
 */

/**
 * @brief 表示位图图像缓冲区的像素通道排列与位深格式。
 */
public enum PixelFormat: Sendable {
    /// @brief 每像素 1 字节的 8 位单通道透明度格式。
    case alpha8
    /// @brief 每像素 4 字节的非预乘 8 位 RGBA 格式。
    case rgba8
    /// @brief 每像素 4 字节的预乘 Alpha 8 位 RGBA 格式。
    case premultipliedRGBA8
    /// @brief 每像素 8 字节的预乘 Alpha 16 位半精度浮点 RGBA 格式。
    case premultipliedRGBA16Float
}

/**
 * @brief 表示位图图像对应 EXIF 语义的逻辑旋转与镜像显示方向。
 */
public enum ImageOrientation: Sendable {
    /// @brief 默认正向（无旋转、无镜像）。
    case up
    /// @brief 旋转 180 度。
    case down
    /// @brief 逆时针旋转 90 度。
    case left
    /// @brief 顺时针旋转 90 度。
    case right
    /// @brief 水平镜像的正向。
    case upMirrored
    /// @brief 水平镜像并旋转 180 度。
    case downMirrored
    /// @brief 水平镜像并逆时针旋转 90 度。
    case leftMirrored
    /// @brief 水平镜像并顺时针旋转 90 度。
    case rightMirrored
}

/**
 * @brief 封装已解码的不可变位图图像资源及其像素元数据与色彩空间信息。
 */
public struct ImageResource: Sendable {
    /// @brief 图像资源在作用域内的唯一版本标识。
    public let id: ImageID
    /// @brief 分别表示图像像素宽度 `width`、像素高度 `height` 与每行字节步长 `rowBytes`。
    public let width, height, rowBytes: Int
    /// @brief 像素缓冲区的通道格式。
    public let format: PixelFormat
    /// @brief 像素数据所关联的色彩空间。
    public let space: ColorSpace
    /// @brief 图像的逻辑显示方向。
    public let orientation: ImageOrientation
    /// @brief 长度为 `rowBytes * height` 的原始像素字节数组。
    public let bytes: [UInt8]

    /**
     * @brief 初始化位图图像资源并校验尺寸、行步长、缓冲区长度及色彩空间合法性。
     *
     * @param id 图像唯一标识。
     * @param width 图像宽度（像素），必须大于 `0`。
     * @param height 图像高度（像素），必须大于 `0`。
     * @param rowBytes 每行像素占用的字节数，必须足以容纳一行像素且不发生整数乘法溢出。
     * @param format 像素存储格式。
     * @param space 图像色彩空间。
     * @param orientation 图像显示方向。
     * @param bytes 原始像素字节数组，长度必须等于 `rowBytes * height`。
     * @throws ResourceError.invalid 当尺寸、行步长、字节数不匹配或 ICC 配置文件非法时抛出。
     * @throws ResourceError.unsupported 当色彩空间包含不受支持的 ICC 配置文件时抛出。
     * @throws ResourceError.limitExceeded 当 ICC 配置文件超出大小上限时抛出。
     */
    public init(id: ImageID, width: Int, height: Int, rowBytes: Int, format: PixelFormat,
        space: ColorSpace, orientation: ImageOrientation, bytes: [UInt8]) throws {
        let stride: Int
        switch format {
        case .alpha8: stride = 1
        case .rgba8, .premultipliedRGBA8: stride = 4
        case .premultipliedRGBA16Float: stride = 8
        }
        guard width > 0, height > 0, rowBytes > 0,
              width <= rowBytes / stride, height <= Int.max / rowBytes,
              bytes.count == rowBytes * height else { throw ResourceError.invalid }
        try space.validate()
        self.id = id
        self.width = width
        self.height = height
        self.rowBytes = rowBytes
        self.format = format
        self.space = space
        self.orientation = orientation
        self.bytes = bytes
    }
}
