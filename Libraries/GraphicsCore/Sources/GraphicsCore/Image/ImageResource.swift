public enum PixelFormat: Sendable { case alpha8, rgba8, premultipliedRGBA8, premultipliedRGBA16Float }
public enum ImageOrientation: Sendable { case up, down, left, right, upMirrored, downMirrored, leftMirrored, rightMirrored }
public struct ImageResource: Sendable {
    public let id: ImageID
    public let width, height, rowBytes: Int
    public let format: PixelFormat
    public let space: GraphicsSpace
    public let orientation: ImageOrientation
    public let bytes: [UInt8]
    public init(id: ImageID, width: Int, height: Int, rowBytes: Int, format: PixelFormat,
        space: GraphicsSpace, orientation: ImageOrientation, bytes: [UInt8]) throws {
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
