import CoreGraphics
import Foundation
import GraphicsCore
import GraphicsCoreCG
import PDFObjectStore
#if os(macOS)
import AppKit
#else
import UIKit
#endif

extension PDFPage {
    public struct ImageInitializationOption: RawRepresentable, Hashable, Sendable {
        public let rawValue: String
        public init(rawValue: String) { self.rawValue = rawValue }
        public static let mediaBox = Self(rawValue: "PDFPageImageInitializationOptionMediaBox")
        public static let rotation = Self(rawValue: "PDFPageImageInitializationOptionRotation")
        public static let upscaleIfSmaller = Self(rawValue: "PDFPageImageInitializationOptionUpscaleIfSmaller")
        public static let compressionQuality = Self(rawValue: "PDFPageImageInitializationOptionCompressionQuality")
    }
}

enum ImagePage {
    typealias Key = PDFPage.ImageInitializationOption

    static func make(_ image: PDFThumbnailImage, options: [Key: Any]) throws -> Data {
        try Task.checkCancellation()
        let invalid = PDFUnsupported("image page options")
        func number(_ key: Key, default fallback: NSNumber) throws -> NSNumber {
            guard let value = options[key] else { return fallback }
            guard let result = value as? NSNumber, result.doubleValue.isFinite else { throw invalid }
            return result
        }
        guard let degrees = Int(exactly: try number(.rotation, default: 0)),
              degrees.isMultiple(of: 90) else { throw invalid }
        let quality = try number(.compressionQuality, default: 1).doubleValue
        guard (0...1).contains(quality) else { throw invalid }
        let upscale = try number(.upscaleIfSmaller, default: false).boolValue
        var turns = (degrees / 90 % 4 + 4) % 4
        var mirror = false
        #if os(macOS)
        guard let raster = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else { throw invalid }
        #else
        guard let raster = image.cgImage else { throw invalid }
        switch image.imageOrientation {
        case .up, .upMirrored: break
        case .left, .leftMirrored: turns += 1
        case .down, .downMirrored: turns += 2
        case .right, .rightMirrored: turns += 3
        @unknown default: throw invalid
        }
        mirror = [.upMirrored, .downMirrored, .leftMirrored, .rightMirrored].contains(image.imageOrientation)
        turns %= 4
        #endif
        let w = Double(raster.width), h = Double(raster.height)
        let size = turns.isMultiple(of: 2) ? Size2D(width: w, height: h) : Size2D(width: h, height: w)
        var box = Rect2D(origin: .init(x: 0, y: 0), size: size)
        if let value = options[.mediaBox] {
            guard let rect = value as? CGRect, rect.size.width > 0, rect.size.height > 0 else { throw invalid }
            box = try GraphicsCG.rect(rect)
        }
        let x = box.origin.x, y = box.origin.y, width = box.size.width, height = box.size.height
        let media = try [x, y, x + width, y + height].map { try numberString(CGFloat($0)) }.joined(separator: " ")
        let fit = min(width / size.width, height / size.height)
        let scale = upscale ? fit : min(1, fit)
        // Place the unit image in unrotated PDF user space. Keep /Rotate for later page edits.
        let u = w * scale * (mirror ? -1 : 1), v = h * scale
        let cos = [1.0, 0, -1, 0][turns], sin = [0.0, 1, 0, -1][turns]
        let a = u * cos, b = u * sin, c = -v * sin, d = v * cos
        let tx = x + (width - a - c) / 2, ty = y + (height - b - d) / 2
        let matrix = try [a, b, c, d, tx, ty].map { try numberString(CGFloat($0)) }.joined(separator: " ")
        let content = "q \(matrix) cm /Im1 Do Q"
        let store = try PDFObjectStore(PDFPage.blank)
        let (samples, alpha) = try PDFStampImage.samples(raster)
        let bytes = try quality < 1 ? jpeg(samples, raster.width, raster.height, quality) : PDFStampImage.compress(samples)
        let token = try PDFStampImage.writeImage(to: store, width: raster.width, height: raster.height,
            rgb: bytes, mask: alpha.map(PDFStampImage.compress), jpeg: quality < 1)
        let page = store.pages[0]
        let fields = try store.dictionary(page.value)
        let stream = try store.allocate()
        try store.replace(stream, with: Data("<< /Length \(content.utf8.count) >>\nstream\n\(content)\nendstream".utf8))
        try store.replace(page, with: PDFObjectStore.encode(fields, replacing: [
            "MediaBox": Data("[\(media)]".utf8), "Contents": stream.value.raw,
            "Resources": Data("<< /XObject << /Im1 \(token) >> >>".utf8)
        ]))
        return try store.export()
    }

    private static func jpeg(_ samples: [UInt8], _ width: Int, _ height: Int, _ quality: Double) throws -> Data {
        let provider = try require(CGDataProvider(data: Data(samples) as CFData))
        let image = try require(CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 24,
            bytesPerRow: width * 3, space: require(CGColorSpace(name: CGColorSpace.sRGB)),
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue), provider: provider,
            decode: nil, shouldInterpolate: true, intent: .defaultIntent))
        #if os(macOS)
        return try require(NSBitmapImageRep(cgImage: image).representation(using: .jpeg, properties: [.compressionFactor: quality]))
        #else
        return try require(UIImage(cgImage: image).jpegData(compressionQuality: quality))
        #endif
    }
}
