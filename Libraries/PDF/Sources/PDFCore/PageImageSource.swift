import CoreGraphics
import Foundation
import PDFObjectStore
import zlib

/// An immutable revision's page resources. Resolve compressed images lazily,
/// without retaining decompressed samples between page recordings.
@_spi(PDFRendering) public final class PageImageSource {
    private let document: CGPDFDocument
    private let data: Data
    private var index: PDFDocumentRef?
    private var unsupported = false

    public init(document: CGPDFDocument, data: Data) {
        self.document = document
        self.data = data
    }

    private func objects() throws -> PDFDocumentRef? {
        if let index { return index }
        guard !unsupported else { return nil }
        // An interrupted first thumbnail must not disable direct decoding
        // for the rest of the document's lifetime.
        do {
            let store = try PDFDocumentRef(data: data)
            index = store
            return store
        } catch is CancellationError { throw CancellationError() } catch {
            unsupported = true
            return nil
        }
    }

    func content(_ page: CGPDFPage) throws -> Data? {
        guard page.document === document, !document.isEncrypted,
              let store = try objects(), store.numberOfPages == document.numberOfPages,
              let ref = store.page(at: page.pageNumber) else { return nil }
        return try ref.dictionary.pageContent()
    }

    // Restrict direct access to unambiguous page-local resources. Nested Forms,
    // inherited resources and predictor filters keep the existing decoder.
    private func compressed(_ page: CGPDFPage, key: String, info: Dict, width: Int, height: Int) throws -> Data? {
        var length = 0
        guard page.document === document, !document.isEncrypted,
              name(info, "Filter") == "FlateDecode", !has(info, "F"),
              CGPDFDictionaryGetInteger(info, "Length", &length), length > 0,
              let source = try objects(), source.numberOfPages == document.numberOfPages,
              let pageFields = source.page(at: page.pageNumber)?.dictionary,
              let ref = pageFields["Resources"]?["XObject"]?[key]?.reference else { return nil }
        let objects = pageFields.store
        let value = try objects.object(ref)
        guard let fields = value.dictionary, fields["Subtype"]?.name == "Image",
              fields["Width"]?.integer == width, fields["Height"]?.integer == height,
              fields["BitsPerComponent"]?.integer == 8, fields["Filter"]?.name == "FlateDecode",
              fields["Length"]?.integer == length else { return nil }
        if let parameters = fields["DecodeParms"] {
            let settings = try objects.dictionary(parameters)
            if let predictor = settings["Predictor"], predictor.integer != 1 { return nil }
        }
        return try objects.encodedStream(ref, value: value)
    }

    func samples(_ page: CGPDFPage, key: String, info: Dict, width: Int, height: Int,
                 channels: Int, output: (width: Int, height: Int), lowerTies: Bool = false) throws -> Data? {
        let bytes: Data
        do {
            guard let encoded = try compressed(page, key: key, info: info, width: width, height: height) else {
                return nil
            }
            bytes = encoded
        } catch is PDFObjectError { return nil }
        return try Self.inflate(bytes, width: width, height: height, channels: channels, output: output, lowerTies: lowerTies)
    }

    // Decode whole rows. Even when downsizing, consume the complete stream
    // and verify its checksum and size before publishing any pixels.
    static func inflate(_ bytes: Data, width: Int, height: Int, channels: Int,
                        output: (width: Int, height: Int), lowerTies: Bool = false) throws -> Data {
        guard (1...65535).contains(width), (1...65535).contains(height),
              (1...4).contains(channels), width * height <= 64 << 20,
              (1...width).contains(output.width), (1...height).contains(output.height),
              output.width * output.height <= 16 << 20, !bytes.isEmpty, bytes.count <= 64 << 20
        else { throw PDFUnsupported("Flate image dimensions") }
        let stride = width * channels
        let rows = max(1, (256 << 10) / stride)
        // An exact device-pixel reduction must agree with Metal's nearest_texel.
        // Keep the existing sampling convention for approximate oversized previews.
        let bias = lowerTies ? 1 : 0
        let offsets = (0..<output.width).map { (((2 * $0 + 1) * width - bias) / (2 * output.width)) * channels }
        var result = Data(count: output.width * output.height * channels)
        var scratch = [UInt8](repeating: 0, count: rows * stride)
        try bytes.withUnsafeBytes { input in
            var stream = z_stream()
            guard inflateInit_(&stream, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size)) == Z_OK else {
                throw PDFUnsupported("Flate image initialization")
            }
            defer { inflateEnd(&stream) }
            stream.next_in = UnsafeMutablePointer(mutating: input.bindMemory(to: UInt8.self).baseAddress)
            stream.avail_in = uInt(bytes.count)
            try result.withUnsafeMutableBytes { (destination: UnsafeMutableRawBufferPointer) in
                var first = 0, target = 0
                while true {
                    try Task.checkCancellation()
                    let status = scratch.withUnsafeMutableBufferPointer { buffer in
                        stream.next_out = buffer.baseAddress
                        stream.avail_out = uInt(buffer.count)
                        return zlib.inflate(&stream, Z_NO_FLUSH)
                    }
                    let produced = scratch.count - Int(stream.avail_out)
                    let end = first + produced / stride
                    guard (status == Z_OK && produced == scratch.count || status == Z_STREAM_END),
                          produced.isMultiple(of: stride), end <= height else {
                        throw PDFUnsupported("Flate image samples")
                    }
                    if output.width == width && output.height == height {
                        if produced > 0 {
                            scratch.withUnsafeBytes { source in
                                destination.baseAddress!.advanced(by: first * stride)
                                    .copyMemory(from: source.baseAddress!, byteCount: produced)
                            }
                        }
                        target = end
                    } else {
                        while target < output.height {
                            let row = ((2 * target + 1) * height - bias) / (2 * output.height)
                            if row >= end { break }
                            scratch.withUnsafeBytes { source in
                                let src = source.baseAddress!.advanced(by: (row - first) * stride)
                                var dst = destination.baseAddress!.advanced(by: target * output.width * channels)
                                if output.width == width {
                                    dst.copyMemory(from: src, byteCount: stride)
                                } else {
                                    var x = 0
                                    while x < output.width {
                                        memcpy(dst, src.advanced(by: offsets[x]), channels)
                                        dst = dst.advanced(by: channels)
                                        x += 1
                                    }
                                }
                            }
                            target += 1
                        }
                    }
                    first = end
                    if status == Z_STREAM_END { break }
                }
                guard first == height, target == output.height else { throw PDFUnsupported("Flate image length") }
            }
        }
        return result
    }
}
