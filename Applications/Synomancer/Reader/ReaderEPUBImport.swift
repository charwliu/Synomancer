import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

enum ReaderEPUBImport {
    @concurrent
    static func read(file: URL) async throws -> ReaderPublicationMetadata {
        do {
            let package = try ReaderEPUBPackage(file: file)
            // Validate each spine reference, then check the first linear chapter's bytes and CRC.
            // Later chapters and optional resources can be read on demand.
            var first: ReaderEPUBReference?
            var firstLinear: ReaderEPUBReference?
            for item in package.spine {
                try Task.checkCancellation()
                guard let reference = package.contentResource(for: item)?.reference else {
                    throw ReaderEPUBError.invalidPackage
                }
                if first == nil { first = reference }
                if item.isLinear, firstLinear == nil { firstLinear = reference }
            }
            guard let start = firstLinear ?? first, try package.data(for: start) != nil else {
                throw ReaderEPUBError.invalidPackage
            }
            let cover = package.cover.flatMap { reference in
                (try? package.data(for: reference, limit: 8 * 1024 * 1024)).flatMap(coverPreview)
            }
            try Task.checkCancellation()
            return ReaderPublicationMetadata(title: package.title, author: package.authors.joined(separator: ", "),
                                             language: package.language, coverPreview: cover)
        } catch ReaderEPUBError.invalidArchive, ReaderEPUBError.invalidPackage {
            throw ReaderFailure.invalidFormat
        } catch ReaderEPUBError.protectedBook {
            throw ReaderFailure.protectedBook
        } catch ReaderEPUBError.resourceLimit {
            throw ReaderFailure.publicationResourceLimit
        }
    }

    private static func coverPreview(_ data: Data) -> Data? {
        let sourceOptions = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let source = CGImageSourceCreateWithData(data as CFData, sourceOptions),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let rawWidth = properties[kCGImagePropertyPixelWidth] as? Int,
              let rawHeight = properties[kCGImagePropertyPixelHeight] as? Int,
              (1...32_768).contains(rawWidth), (1...32_768).contains(rawHeight),
              rawWidth * rawHeight <= 32_000_000 else { return nil }
        let orientation = properties[kCGImagePropertyOrientation] as? Int ?? 1
        let swapsAxes = (5...8).contains(orientation)
        let width = Double(swapsAxes ? rawHeight : rawWidth)
        let height = Double(swapsAxes ? rawWidth : rawHeight)
        let scale = min(144 / width, 320 / height)
        let targetWidth = max(1, Int((scale * width).rounded()))
        let targetHeight = max(1, Int((scale * height).rounded()))
        let options = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: max(targetWidth, targetHeight)
        ] as CFDictionary
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options),
              let canvas = CGContext(data: nil, width: targetWidth, height: targetHeight, bitsPerComponent: 8,
                                     bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                     bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
        let bounds = CGRect(x: 0, y: 0, width: targetWidth, height: targetHeight)
        canvas.setFillColor(CGColor(gray: 1, alpha: 1))
        canvas.fill(bounds)
        canvas.draw(image, in: bounds)
        guard let cover = canvas.makeImage() else { return nil }
        let buffer = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(buffer, UTType.jpeg.identifier as CFString, 1, nil) else {
            return nil
        }
        CGImageDestinationAddImage(destination, cover, [kCGImageDestinationLossyCompressionQuality: 0.70] as CFDictionary)
        guard CGImageDestinationFinalize(destination), buffer.length <= ReaderPublicationMetadata.maximumCoverBytes else {
            return nil
        }
        return buffer as Data
    }
}
