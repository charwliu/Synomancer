import Foundation

/// Immutable, top-down pixels with an explicit row stride. Four-channel images
/// are premultiplied RGBA8. Coverage masks carry one byte per pixel.
public final class RasterPixels: Sendable {
    public let width, height, bytesPerRow: Int
    public let space: RGBColor.Space
    public let bytes: Data
    public let isMask: Bool

    public init?(width: Int, height: Int, bytesPerRow: Int, space: RGBColor.Space = .sRGB,
                 bytes: Data, isMask: Bool = false) {
        guard width > 0, height > 0, bytesPerRow > 0, width <= bytesPerRow / (isMask ? 1 : 4),
              height <= bytes.count / bytesPerRow else { return nil }
        self.width = width
        self.height = height
        self.bytesPerRow = bytesPerRow
        self.space = space
        self.bytes = bytes
        self.isMask = isMask
    }
}
