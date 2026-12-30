import CoreGraphics
import Foundation
import enum GraphicsCore.ImageDecoder
import PDFObjectStore
import zlib

/// Unassociated sRGB samples, with an optional PDF soft mask. Keep the original
/// resolution when the mark is moved, resized or rotated.
public struct PDFStampImage: Sendable, Equatable {
    public let width: Int
    public let height: Int
    let rgb: Data
    let mask: Data?

    /// Import the oriented first frame directly from CImageCodec's packed sRGB pixels.
    @_spi(PDFRendering) public static func decode(_ data: Data) throws -> (image: Self, size: CGSize) {
        try Task.checkCancellation()
        guard let pixels = ImageDecoder.decode(data, maxSize: 2048)?.pixels else {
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
        guard w > 0, h > 0, w <= 4096, h <= 4096, w * h <= 4_194_304 else {
            throw PDFUnsupported("stamp image dimensions")
        }
        let (samples, alpha) = try Self.samples(image, tint: tint)
        try self.init(width: w, height: h, samples: samples, alpha: alpha)
    }

    static func samples(_ image: CGImage, tint: CGColor? = nil) throws -> ([UInt8], [UInt8]?) {
        let w = image.width, h = image.height
        guard w > 0, h > 0, w < 65536, h < 65536, w <= (64 << 20) / h,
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
        return try Self.split(width: w, height: h, rgba: UnsafeRawBufferPointer(start: buffer, count: w * h * 4))
    }

    private init(width w: Int, height h: Int, rgba bytes: UnsafeRawBufferPointer) throws {
        let (samples, alpha) = try Self.split(width: w, height: h, rgba: bytes)
        try self.init(width: w, height: h, samples: samples, alpha: alpha)
    }

    static func split(width w: Int, height h: Int, rgba bytes: UnsafeRawBufferPointer,
                      stride: Int? = nil, preserveAlpha: Bool = false) throws -> ([UInt8], [UInt8]?) {
        let row = stride ?? w * 4
        guard w > 0, h > 0, row >= 4 * w, h <= bytes.count / row else { throw PDFUnsupported("RGBA dimensions") }
        var samples = [UInt8](repeating: 0, count: 3 * w * h)
        var alpha = [UInt8](repeating: 255, count: w * h)
        for i in 0..<(w * h) {
            if i.isMultiple(of: 16384) { try Task.checkCancellation() }
            let offset = (i / w) * row + (i % w) * 4
            let a = Int(bytes[offset + 3])
            alpha[i] = UInt8(a)
            if a > 0 {
                for j in 0..<3 {
                    samples[i * 3 + j] = UInt8(clamping: (Int(bytes[offset + j]) * 255 + a / 2) / a)
                }
            }
        }
        return (samples, !preserveAlpha && alpha.allSatisfy { $0 == 255 } ? nil : alpha)
    }

    /// Preserve unassociated samples on a PDF round trip, including the soft mask.
    init(width: Int, height: Int, samples: [UInt8], alpha: [UInt8]?) throws {
        guard (1...4096).contains(width), (1...4096).contains(height), width * height <= 4_194_304,
              samples.count == width * height * 3, alpha == nil || alpha?.count == width * height
        else { throw PDFUnsupported("stamp samples") }
        self.width = width
        self.height = height
        rgb = try Self.compress(samples)
        mask = try alpha.map(Self.compress)
    }

    func tinted(_ ink: PDFInkColor) throws -> Self {
        let pixel = try ink.checkedComponents().map { UInt8(clamping: Int(($0 * 255).rounded())) }
        var samples = [UInt8]()
        samples.reserveCapacity(width * height * 3)
        for _ in 0..<(width * height) { samples.append(contentsOf: pixel) }
        return try Self(width: width, height: height, solid: samples, mask: mask)
    }

    private init(width: Int, height: Int, solid: [UInt8], mask: Data?) throws {
        self.width = width
        self.height = height
        self.rgb = try Self.compress(solid)
        self.mask = mask
    }

    static func compress(_ bytes: [UInt8]) throws -> Data {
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
        try Self.writeImage(to: store, width: width, height: height, rgb: rgb, mask: mask, jpeg: false)
    }

    static func writeImage(to store: PDFObjectStore, width: Int, height: Int, rgb: Data,
                           mask: Data?, jpeg: Bool) throws -> String {
        try writeImage(width: width, height: height, rgb: rgb, mask: mask, jpeg: jpeg, interpolate: true) { data in
            let id = try store.allocate()
            try store.replace(id, with: data)
            return id.token
        }
    }

    static func writeImage(width: Int, height: Int, rgb: Data, mask: Data?, jpeg: Bool,
                           interpolate: Bool, append: (Data) throws -> String) throws -> String {
        func image(_ bytes: Data, _ space: String, _ extra: String = "", lossy: Bool = false) throws -> String {
            var data = Data("""
                << /Type /XObject /Subtype /Image /Width \(width) /Height \(height)
                /ColorSpace /\(space) /BitsPerComponent 8 /Interpolate \(interpolate) \(extra)
                /Filter /\(lossy ? "DCTDecode" : "FlateDecode") /Length \(bytes.count) >>
                stream\n
                """.utf8)
            data.append(bytes)
            data.append(Data("\nendstream".utf8))
            return try append(data)
        }
        let softMask = try mask.map { try "/SMask \(image($0, "DeviceGray"))" } ?? ""
        return try image(rgb, "DeviceRGB", softMask, lossy: jpeg)
    }

    func paint(in box: CGRect, signature: Bool, rotation: Int, transform: CGAffineTransform) throws -> String {
        guard [0, 90, 180, 270].contains(rotation), !box.isEmpty, !box.isInfinite else {
            throw PDFUnsupported("stamp geometry")
        }
        var w = rotation.isMultiple(of: 180) ? box.width : box.height
        var h = rotation.isMultiple(of: 180) ? box.height : box.width
        if signature {
            let inset = min(3, min(w, h) / 6)
            let scale = min((w - 2 * inset) / Double(width), (h - 2 * inset) / Double(height))
            w = Double(width) * scale
            h = Double(height) * scale
        }
        let t = CGAffineTransform(translationX: box.midX, y: box.midY)
            .rotated(by: Double(rotation) * .pi / 180)
            .scaledBy(x: w, y: h).translatedBy(x: -0.5, y: -0.5).concatenating(transform)
        return try [t.a, t.b, t.c, t.d, t.tx, t.ty].map(numberString).joined(separator: " ") + " cm /StampImage Do"
    }
}
