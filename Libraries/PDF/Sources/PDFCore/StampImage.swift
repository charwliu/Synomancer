import Foundation
import GraphicsCore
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
    @_spi(PDFRendering) public static func decode(_ data: Data) throws -> (image: Self, size: Size2D) {
        try Task.checkCancellation()
        guard let pixels = ImageDecoder.decode(data, maxSize: 2048)?.pixels else {
            try Task.checkCancellation()
            throw PDFUnsupported("Cannot load image")
        }
        return (try Self(pixels), Size2D(width: Double(pixels.width), height: Double(pixels.height)))
    }

    public init(_ pixels: RasterPixels) throws {
        try self.init(pixels, tint: nil, opacity: 1)
    }

    @_spi(PDFRendering) public init(_ pixels: RasterPixels, tint: PDFInkColor?, opacity: Double) throws {
        try Self.checkDimensions(width: pixels.width, height: pixels.height)
        guard pixels.space == .sRGB, !pixels.isMask else { throw PDFUnsupported("stamp pixel format") }
        var (samples, mask) = try pixels.unassociatedSamples()
        if let tint {
            guard (0...1).contains(opacity) else { throw PDFUnsupported("stamp tint") }
            let channels = try tint.checkedComponents().map { UInt8(($0 * 255).rounded()) }
            var alpha = mask ?? Array(repeating: 255, count: pixels.width * pixels.height)
            for i in alpha.indices {
                if i.isMultiple(of: 16384) { try Task.checkCancellation() }
                alpha[i] = UInt8((Double(alpha[i]) * opacity).rounded())
                for c in 0..<3 { samples[3 * i + c] = alpha[i] == 0 ? 0 : channels[c] }
            }
            mask = alpha.allSatisfy { $0 == 255 } ? nil : alpha
        }
        try self.init(width: pixels.width, height: pixels.height, samples: samples, alpha: mask)
    }

    static func checkDimensions(width: Int, height: Int) throws {
        guard (1...4096).contains(width), (1...4096).contains(height), width * height <= 4_194_304 else {
            throw PDFUnsupported("stamp image dimensions")
        }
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

    /// Encode the library's portable sRGB PNG representation, including coverage.
    @_spi(PDFRendering) public static func pngData(for pixels: RasterPixels) throws -> Data {
        try checkDimensions(width: pixels.width, height: pixels.height)
        guard pixels.space == .sRGB, !pixels.isMask else { throw PDFUnsupported("stamp pixel format") }
        let (rgb, alpha) = try pixels.unassociatedSamples()
        let channels = alpha == nil ? 3 : 4
        let stride = pixels.width * channels + 1
        var rows = [UInt8](repeating: 0, count: stride * pixels.height)
        for y in 0..<pixels.height {
            try Task.checkCancellation()
            let first = y * stride
            rows[first] = 1  // PNG Sub filter
            var previous = [UInt8](repeating: 0, count: channels)
            for x in 0..<pixels.width {
                let i = y * pixels.width + x
                for c in 0..<channels {
                    let value = c == 3 ? alpha?[i] ?? 255 : rgb[3 * i + c]
                    rows[first + 1 + x * channels + c] = value &- previous[c]
                    previous[c] = value
                }
            }
        }
        func packed(_ value: UInt32) -> Data {
            withUnsafeBytes(of: value.bigEndian) { Data($0) }
        }
        var data = Data([137, 80, 78, 71, 13, 10, 26, 10])
        func append(_ name: String, _ contents: Data) {
            var chunk = Data(name.utf8)
            chunk.append(contents)
            data.append(packed(UInt32(contents.count)))
            data.append(chunk)
            let checksum = chunk.withUnsafeBytes {
                crc32(0, $0.bindMemory(to: UInt8.self).baseAddress, uInt($0.count))
            }
            data.append(packed(UInt32(checksum)))
        }
        let header = packed(UInt32(pixels.width)) + packed(UInt32(pixels.height))
            + Data([8, channels == 3 ? 2 : 6, 0, 0, 0])
        append("IHDR", header)
        append("sRGB", Data([0]))
        append("IDAT", try compress(rows))
        append("IEND", Data())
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

    func paint(in box: Rect2D, signature: Bool, rotation: Int, transform: Affine2D) throws -> String {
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
        let t = Affine2D(translationX: box.midX, y: box.midY)
            .rotated(by: Double(rotation) * .pi / 180)
            .scaledBy(x: w, y: h).translatedBy(x: -0.5, y: -0.5).concatenating(transform)
        return try [t.a, t.b, t.c, t.d, t.tx, t.ty].map(numberString).joined(separator: " ") + " cm /StampImage Do"
    }
}
