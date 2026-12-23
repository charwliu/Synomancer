import CoreGraphics
import Foundation
import GraphicsCore

extension ResourceSnapshot {
    /// Keep only direct references. Children and masks own their own sealed snapshots.
    func selecting(images ids: Set<ImageID>, fonts used: Set<FontID>) throws -> ResourceSnapshot {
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
        return try ResourceSnapshot(scope: scope, images: selected, fonts: used.isEmpty ? nil : fonts,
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
    func mvgImage() throws -> CGImage {
        guard orientation == .up, space == .sRGB else { throw MVGError.unsupportedFeature }
        let alpha: CGImageAlphaInfo
        switch format {
        case .premultipliedRGBA8: alpha = .premultipliedLast
        case .rgba8: alpha = .last
        case .alpha8: return try coverageImage(bytes, width, height, rowBytes)
        default: throw MVGError.unsupportedFeature
        }
        return try makeImage(bytes, width, height, rowBytes, alpha)
    }
}

private func makeImage(_ bytes: [UInt8], _ width: Int, _ height: Int, _ stride: Int,
                       _ alpha: CGImageAlphaInfo) throws -> CGImage {
    let info = CGBitmapInfo.byteOrder32Big.rawValue | alpha.rawValue
    guard let provider = CGDataProvider(data: Data(bytes) as CFData),
          let space = CGColorSpace(name: CGColorSpace.sRGB),
          let image = CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
              bytesPerRow: stride, space: space, bitmapInfo: CGBitmapInfo(rawValue: info),
              provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
    else { throw MVGError.invalidResource }
    return image
}

struct GlyphBitmap {
    let image: CGImage
    let boundsInEm: Rect2D
    let isColor: Bool

    init(_ glyph: GlyphImage) throws {
        boundsInEm = glyph.emBounds
        isColor = glyph.format == .premultipliedSRGBA8
        if isColor {
            image = try makeImage(glyph.bytes, glyph.width, glyph.height, glyph.width * 4, .premultipliedLast)
        } else {
            image = try coverageImage(glyph.bytes, glyph.width, glyph.height, glyph.width)
        }
    }
}

private func coverageImage(_ bytes: [UInt8], _ width: Int, _ height: Int, _ stride: Int) throws -> CGImage {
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
    return try makeImage(pixels, width, height, width * 4, .premultipliedLast)
}
