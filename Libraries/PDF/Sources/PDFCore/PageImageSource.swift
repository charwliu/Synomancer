import CoreGraphics
import Foundation
import zlib

/// An immutable revision's page resources. Resolve compressed images lazily,
/// without retaining decompressed samples between page recordings.
@_spi(PDFRendering) public final class PageImageSource {
    private let document: PDFDocumentRef
    private let matches: Bool

    public init(document: PDFDocumentRef, data: Data) {
        self.document = document
        matches = document.catalog.store.source == data
    }

    func nativePage(_ page: PDFPageRef) throws -> PDFPageRef? {
        try Task.checkCancellation()
        return matches && page.document === document ? page : nil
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
