import Foundation
import GraphicsCore

extension ResourceTable {
    /// Keep only direct references. Children and masks retain their own sealed resource tables.
    func selecting(images ids: Set<ImageID>, fonts used: Set<FontID>) throws -> ResourceTable {
        let complete = ids.count == images.count && (fonts == nil || !used.isEmpty)
        var selected = [ImageResource]()
        if !complete { selected.reserveCapacity(ids.count) }
        for id in ids {
            try Task.checkCancellation()
            do {
                let resource = try image(id)
                if !complete { selected.append(resource) }
            } catch ResourceError.stale {
                throw MVGError.staleResource
            } catch {
                throw MVGError.invalidResource
            }
        }
        try validateFonts(used)
        if complete { return self }
        return try ResourceTable(scope: scope, images: selected, fonts: used.isEmpty ? nil : fonts,
                                    maxImageBytes: imageBytes)
    }

    func validateFonts(_ used: Set<FontID>) throws {
        guard !used.isEmpty else { return }
        guard let fonts, used.isSubset(of: fonts.fonts) else { throw MVGError.invalidResource }
        for id in used {
            try Task.checkCancellation()
            guard id.scope == scope, try fonts.face(id).id == id else { throw MVGError.invalidResource }
        }
    }

}

extension ImageResource {
    func mvgImage() throws -> RasterImage {
        let half = format == .premultipliedRGBA16Float
        let pixelBytes = format == .alpha8 ? 1 : half ? 8 : 4
        let swapsAxes: Bool
        switch orientation {
        case .left, .right, .leftMirrored, .rightMirrored: swapsAxes = true
        default: swapsAxes = false
        }
        let w = swapsAxes ? height : width, h = swapsAxes ? width : height
        if format == .alpha8, width * height > (16 << 20) { throw MVGError.capacityExceeded }
        if half { try validateHalfPixels() }
        // Keep the original provider on the common path. Some producers pad
        // half-float rows to odd strides, which require repacking for Metal.
        let copy = orientation != .up || rowBytes % pixelBytes != 0
        let stride = copy ? w * pixelBytes : rowBytes
        let data = copy ? try uprightBytes(pixelBytes) : bytes
        if format == .alpha8 { return try coverageImage(data, w, h, stride) }
        return RasterImage(data, w, h, stride, format == .rgba8,
                             space: space, half: half)
    }

    private func validateHalfPixels() throws {
        try bytes.withUnsafeBytes { raw in
            for y in 0..<height {
                try Task.checkCancellation()
                for x in 0..<width {
                    for channel in 0..<4 {
                        let bits = raw.loadUnaligned(fromByteOffset: y * rowBytes + x * 8 + channel * 2, as: UInt16.self)
                        let value = Float16(bitPattern: UInt16(littleEndian: bits))
                        guard value.isFinite, channel != 3 || (0...1).contains(value) else {
                            throw MVGError.invalidResource
                        }
                    }
                }
            }
        }
    }

    private func uprightBytes(_ size: Int) throws -> [UInt8] {
        var output = [UInt8](repeating: 0, count: width * height * size)
        try bytes.withUnsafeBytes { source in
            try output.withUnsafeMutableBytes { destination in
                for y in 0..<height {
                    try Task.checkCancellation()
                    for x in 0..<width {
                        let rx = width - 1 - x, ry = height - 1 - y
                        let index: Int
                        switch orientation {
                        case .up: index = y * width + x
                        case .down: index = ry * width + rx
                        case .upMirrored: index = y * width + rx
                        case .downMirrored: index = ry * width + x
                        case .left: index = rx * height + y
                        case .right: index = x * height + ry
                        case .leftMirrored: index = x * height + y
                        case .rightMirrored: index = rx * height + ry
                        }
                        destination.baseAddress!.advanced(by: index * size).copyMemory(
                            from: source.baseAddress!.advanced(by: y * rowBytes + x * size), byteCount: size)
                    }
                }
            }
        }
        return output
    }
}

/// Identity is shared between resource accounting, contour caching and upload.
final class RasterImage: Sendable {
    let bytes: [UInt8]
    let width, height, bytesPerRow: Int
    let straight, half: Bool
    let space: ColorSpace

    init(_ bytes: [UInt8], _ width: Int, _ height: Int, _ stride: Int,
         _ straight: Bool, space: ColorSpace = .sRGB, half: Bool = false) {
        self.bytes = bytes
        self.width = width
        self.height = height
        bytesPerRow = stride
        self.straight = straight
        self.space = space
        self.half = half
    }
}

struct GlyphBitmap {
    let image: RasterImage
    let boundsInEm: Rect2D
    let isColor: Bool

    init(_ glyph: GlyphImage) throws {
        boundsInEm = glyph.emBounds
        isColor = glyph.format == .premultipliedSRGBA8
        if isColor {
            image = RasterImage(glyph.bytes, glyph.width, glyph.height, glyph.width * 4, false)
        } else {
            image = try coverageImage(glyph.bytes, glyph.width, glyph.height, glyph.width)
        }
    }
}

private func coverageImage(_ bytes: [UInt8], _ width: Int, _ height: Int, _ stride: Int) throws -> RasterImage {
    guard width * height <= (16 << 20) else { throw MVGError.capacityExceeded }
    var pixels = [UInt8]()
    pixels.reserveCapacity(width * height * 4)
    for y in 0..<height {
        try Task.checkCancellation()
        let start = y * stride
        for alpha in bytes[start..<(start + width)] {
            pixels.append(alpha)
            pixels.append(alpha)
            pixels.append(alpha)
            pixels.append(alpha)
        }
    }
    return RasterImage(pixels, width, height, width * 4, false)
}
