import CoreGraphics
import Foundation
import enum GraphicsCore.RasterDecoder
import PDFObjectStore
import zlib

/// Unassociated sRGB samples, with an optional PDF soft mask. Keep the original
/// resolution when the mark is moved, resized or rotated.
public struct PDFStampImage: Sendable {
    let width: Int
    let height: Int
    let rgb: Data
    let mask: Data?

    /// Import the oriented first frame directly from CRasterCodec's packed sRGB pixels.
    @_spi(PDFRendering) public static func decode(_ data: Data) throws -> (image: Self, size: CGSize) {
        try Task.checkCancellation()
        guard let pixels = RasterDecoder.decode(data, maxSize: 2048)?.pixels else {
            try Task.checkCancellation()
            throw PDFUnsupported("Cannot load image")
        }
        let image = try pixels.bytes.withUnsafeBytes { raw in
            try Self(width: pixels.width, height: pixels.height, rgba: raw)
        }
        return (image, CGSize(width: pixels.width, height: pixels.height))
    }

    public init(_ image: CGImage, tint: CGColor? = nil) throws {
        let w = image.width, h = image.height
        guard w > 0, h > 0, w <= 4096, h <= 4096, w * h <= 4_194_304,
              let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8,
                                      bytesPerRow: w * 4, space: space,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
              let buffer = context.data else { throw PDFUnsupported("stamp image dimensions") }
        let box = CGRect(x: 0, y: 0, width: w, height: h)
        context.setBlendMode(.copy)
        context.draw(image, in: box)
        if let tint {
            context.setBlendMode(.sourceIn)
            context.setFillColor(tint)
            context.fill(box)
        }
        defer { withExtendedLifetime(context) {} }
        try self.init(width: w, height: h, rgba: UnsafeRawBufferPointer(start: buffer, count: w * h * 4))
    }

    private init(width w: Int, height h: Int, rgba bytes: UnsafeRawBufferPointer) throws {
        var samples = [UInt8](repeating: 0, count: 3 * w * h)
        var alpha = [UInt8](repeating: 255, count: w * h)
        for i in 0..<(w * h) {
            if i.isMultiple(of: 16384) { try Task.checkCancellation() }
            let a = Int(bytes[i * 4 + 3])
            alpha[i] = UInt8(a)
            if a > 0 {
                for j in 0..<3 {
                    samples[i * 3 + j] = UInt8(clamping: (Int(bytes[i * 4 + j]) * 255 + a / 2) / a)
                }
            }
        }
        width = w
        height = h
        rgb = try Self.compress(samples)
        mask = alpha.allSatisfy { $0 == 255 } ? nil : try Self.compress(alpha)
    }

    private static func compress(_ bytes: [UInt8]) throws -> Data {
        var count = compressBound(uLong(bytes.count))
        var data = Data(count: Int(count))
        let result = data.withUnsafeMutableBytes { output in
            compress2(output.bindMemory(to: Bytef.self).baseAddress, &count, bytes, uLong(bytes.count), Z_DEFAULT_COMPRESSION)
        }
        guard result == Z_OK else { throw PDFUnsupported("stamp compression") }
        data.count = Int(count)
        return data
    }

    func write(to store: PDFObjectStore) throws -> String {
        func image(_ bytes: Data, _ space: String, _ extra: String = "") throws -> String {
            let id = try store.allocate()
            var data = Data("""
                << /Type /XObject /Subtype /Image /Width \(width) /Height \(height)
                /ColorSpace /\(space) /BitsPerComponent 8 /Interpolate true \(extra)
                /Filter /FlateDecode /Length \(bytes.count) >>
                stream\n
                """.utf8)
            data.append(bytes)
            data.append(Data("\nendstream".utf8))
            try store.replace(id, with: data)
            return id.token
        }
        let softMask = try mask.map { try "/SMask \(image($0, "DeviceGray"))" } ?? ""
        return try image(rgb, "DeviceRGB", softMask)
    }

    func paint(in box: CGRect, signature: Bool, rotation: Int, transform: CGAffineTransform) throws -> String {
        guard [0, 90, 180, 270].contains(rotation), !box.isEmpty, !box.isInfinite else {
            throw PDFUnsupported("stamp geometry")
        }
        var w = rotation.isMultiple(of: 180) ? box.width : box.height
        var h = rotation.isMultiple(of: 180) ? box.height : box.width
        if signature {
            let inset = min(3, min(w, h) / 6)
            let scale = min((w - 2 * inset) / CGFloat(width), (h - 2 * inset) / CGFloat(height))
            w = CGFloat(width) * scale
            h = CGFloat(height) * scale
        }
        let t = CGAffineTransform(translationX: box.midX, y: box.midY)
            .rotated(by: CGFloat(rotation) * .pi / 180)
            .scaledBy(x: w, y: h).translatedBy(x: -0.5, y: -0.5).concatenating(transform)
        return try [t.a, t.b, t.c, t.d, t.tx, t.ty].map(numberString).joined(separator: " ") + " cm /StampImage Do"
    }
}
