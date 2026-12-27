import Foundation
import Metal

extension VectorRenderer {
    /// Copies a completed texture returned by render(). For display via Metal,
    /// sample the returned texture directly instead of reading it back.
    public static func snapshotBytes(_ texture: MTLTexture) throws -> Data {
        guard texture.storageMode == .shared, texture.textureType == .type2D,
            texture.pixelFormat == .rgba8Unorm
        else { throw VectorError.invalidPaint }
        let w = texture.width
        let h = texture.height
        var data = Data(count: w * h * 4)
        data.withUnsafeMutableBytes {
            texture.getBytes(
                $0.baseAddress!, bytesPerRow: w * 4, from: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0)
        }
        return data
    }
}
