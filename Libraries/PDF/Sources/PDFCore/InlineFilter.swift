import Foundation
@_spi(PDFRendering) import GraphicsCore
import zlib

extension Lexer {
    /// Only the outer filter consumes page content. Each inner filter gets
    /// exactly the preceding result and must consume it completely.
    mutating func inlineSamples(filters: [String], parameters: [Operand]?, length: Int,
                                width: Int, height: Int, jpegComponents: Int?, budget: inout Int,
                                discard: Bool = false) throws -> Data {
        guard parameters == nil || parameters?.count == filters.count else {
            throw PDFUnsupported("inline filter parameters")
        }
        guard !filters.isEmpty else {
            guard length < data.count - i else { throw PDFUnsupported("truncated inline image") }
            i += length
            return discard ? Data() : Data(data[(i - length)..<i])
        }
        // A binary payload may contain whitespace-delimited EI. Advance only
        // by a validated byte count, never by scanning for the terminator.
        if discard, filters.count == 1, filters[0] == "Fl" || filters[0] == "FlateDecode" {
            let predictor = try InlinePredictor(parameters?.first)
            if predictor.kind == 1 {
                guard length <= budget else { throw PDFUnsupported("inline filter budget") }
                try discardFlate(length)
                budget -= length
                return Data()
            }
        }
        var result = Data()
        for (index, name) in filters.enumerated() {
            try Task.checkCancellation()
            let final = index + 1 == filters.count
            if name == "DCT" || name == "DCTDecode" {
                guard final, let components = jpegComponents, length <= budget else {
                    throw PDFUnsupported("inline JPEG layout")
                }
                let transform = try jpegTransform(parameters?[index])
                if index == 0 {
                    let input = UnsafeRawBufferPointer(rebasing: data[i...])
                    let decoded = try require(ImageDecoder.jpegSamples(input, width: width, height: height,
                        components: components, transform: transform,
                        target: discard ? (1, 1) : (width, height)), "inline JPEG")
                    i += decoded.consumed
                    if discard {
                        budget -= length
                        return Data()
                    }
                    result = decoded.samples
                } else {
                    let decoded = result.withUnsafeBytes {
                        ImageDecoder.jpegSamples($0, width: width, height: height, components: components, transform: transform)
                    }
                    guard let decoded, decoded.consumed == result.count else { throw PDFUnsupported("filtered JPEG") }
                    result = decoded.samples
                }
                budget -= result.count
                break
            }
            let predictor = try InlinePredictor(parameters?[index])
            let expected = final ? try predictor.encodedLength(length) : 64 << 20
            let limit = min(expected, budget)
            guard limit > 0, !final || limit == expected else { throw PDFUnsupported("inline filter budget") }
            if index == 0 {
                result = try filtered(name, limit: limit, exact: final)
            } else {
                result = try result.withUnsafeBytes { bytes in
                    var inner = Lexer(data: bytes)
                    let decoded = try inner.filtered(name, limit: limit, exact: final)
                    guard inner.i == bytes.count else { throw PDFUnsupported("trailing inline filter bytes") }
                    return decoded
                }
            }
            budget -= result.count
            if predictor.kind != 1 {
                guard name == "Fl" || name == "FlateDecode" else { throw PDFUnsupported("inline predictor filter") }
                try predictor.undo(&result)
            }
        }
        guard result.count == length else { throw PDFUnsupported("inline sample length") }
        return result
    }

    private mutating func discardFlate(_ length: Int) throws {
        guard i < data.count, let source = data.baseAddress?.advanced(by: i) else {
            throw PDFUnsupported("empty inline Flate stream")
        }
        var stream = z_stream()
        guard inflateInit_(&stream, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size)) == Z_OK else {
            throw PDFUnsupported("inline Flate initialization")
        }
        defer { inflateEnd(&stream) }
        stream.next_in = UnsafeMutablePointer(mutating: source.assumingMemoryBound(to: UInt8.self))
        stream.avail_in = uInt(data.count - i)
        var scratch = [UInt8](repeating: 0, count: min(length, 64 << 10))
        try scratch.withUnsafeMutableBufferPointer { buffer in
            while true {
                try Task.checkCancellation()
                stream.next_out = buffer.baseAddress
                stream.avail_out = uInt(buffer.count)
                let status = zlib.inflate(&stream, Z_NO_FLUSH)
                guard stream.total_out <= length, status == Z_OK || status == Z_STREAM_END else {
                    throw PDFUnsupported("inline Flate image")
                }
                if status == Z_STREAM_END { break }
            }
        }
        guard stream.total_out == length else { throw PDFUnsupported("inline sample length") }
        i += Int(stream.total_in)
    }

    private func jpegTransform(_ item: Operand?) throws -> Int? {
        switch item {
        case nil, .op("null"): return nil
        case .properties(let fields):
            if fields.isEmpty { return nil }
            guard fields.count == 1, let value = fields["ColorTransform"],
                  let mode = try Int(exactly: value.scalar()), mode == 0 || mode == 1 else {
                throw PDFUnsupported("JPEG color transform")
            }
            return mode
        default: throw PDFUnsupported("JPEG DecodeParms")
        }
    }

    mutating func filtered(_ name: String, limit: Int, exact: Bool, allowEmpty: Bool = false) throws -> Data {
        var buffer = Data()
        switch name {
        case "Fl", "FlateDecode":
            guard i < data.count, let source = data.baseAddress?.advanced(by: i) else {
                throw PDFUnsupported("empty inline Flate stream")
            }
            var size = exact ? limit : min(4096, limit)
            while true {
                try Task.checkCancellation()
                buffer = Data(count: size)
                var available = uLong(data.count - i)
                var written = uLongf(size)
                let status = buffer.withUnsafeMutableBytes { output in
                    uncompress2(output.bindMemory(to: UInt8.self).baseAddress, &written,
                                source.assumingMemoryBound(to: UInt8.self), &available)
                }
                if status == Z_BUF_ERROR, size < limit {
                    size = min(limit, size * 2)
                    continue
                }
                guard status == Z_OK else { throw PDFUnsupported("inline Flate image") }
                i += Int(available)
                buffer.count = Int(written)
                break
            }
        case "AHx", "ASCIIHexDecode":
            var high: UInt8?
            while true {
                let byte = try take()
                if byte == 62 { break }
                if space(byte) { continue }
                guard buffer.count < limit else { throw PDFUnsupported("long inline hex image") }
                let digit = try hex(byte)
                if let first = high {
                    buffer.append(first << 4 | digit)
                    high = nil
                } else {
                    high = digit
                }
            }
            if let high { buffer.append(high << 4) }
        case "A85", "ASCII85Decode":
            var word: UInt64 = 0
            var digits = 0
            func emit(_ count: Int) throws {
                guard word <= UInt32.max, count <= limit - buffer.count else {
                    throw PDFUnsupported("inline ASCII85 overflow")
                }
                for offset in 0..<count { buffer.append(UInt8(truncatingIfNeeded: word >> (24 - offset * 8))) }
                word = 0
                digits = 0
            }
            while true {
                let byte = try take()
                if space(byte) { continue }
                if byte == 126 {
                    guard try take() == 62, digits != 1 else { throw PDFUnsupported("inline ASCII85 end") }
                    if digits > 0 {
                        for _ in digits..<5 { word = word * 85 + 84 }
                        try emit(digits - 1)
                    }
                    break
                }
                if byte == 122, digits == 0 {
                    try emit(4)
                    continue
                }
                guard (33...117).contains(byte) else { throw PDFUnsupported("inline ASCII85 digit") }
                word = word * 85 + UInt64(byte - 33)
                digits += 1
                if digits == 5 { try emit(4) }
            }
        case "RL", "RunLengthDecode":
            while true {
                let control = Int(try take())
                if control == 128 { break }
                let count = control < 128 ? control + 1 : 257 - control
                guard count <= limit - buffer.count else { throw PDFUnsupported("long inline run") }
                if control < 128 {
                    guard count <= data.count - i else { throw PDFUnsupported("short inline run") }
                    buffer.append(contentsOf: data[i..<(i + count)])
                    i += count
                } else {
                    buffer.append(contentsOf: repeatElement(try take(), count: count))
                }
            }
        default: throw PDFUnsupported("inline image filter")
        }
        guard allowEmpty || !buffer.isEmpty, !exact || buffer.count == limit else { throw PDFUnsupported("inline filter length") }
        return buffer
    }
}

struct InlinePredictor {
    let kind, colors, bits, samples, stride: Int

    init(_ item: Operand?) throws {
        let fields: [String: Operand]
        switch item {
        case nil, .op("null"): fields = [:]
        case .properties(let values): fields = values
        default: throw PDFUnsupported("inline DecodeParms")
        }
        func integer(_ key: String, _ fallback: Int) throws -> Int {
            guard let value = fields[key] else { return fallback }
            return try require(Int(exactly: value.scalar()))
        }
        kind = try integer("Predictor", 1)
        colors = try integer("Colors", 1)
        bits = try integer("BitsPerComponent", 8)
        let columns = try integer("Columns", 1)
        guard fields.keys.allSatisfy({ ["Predictor", "Colors", "BitsPerComponent", "Columns"].contains($0) }),
              kind == 1 || kind == 2 || (10...15).contains(kind), (1...32).contains(colors),
              [1, 2, 4, 8, 16].contains(bits), (1...(16 << 20)).contains(columns) else {
            throw PDFUnsupported("inline predictor parameters")
        }
        samples = colors * columns
        stride = (samples * bits + 7) / 8
    }

    func encodedLength(_ length: Int) throws -> Int {
        guard kind != 1 else { return length }
        guard length % stride == 0 else { throw PDFUnsupported("inline predictor row length") }
        return kind == 2 ? length : length + length / stride
    }

    func undo(_ bytes: inout Data) throws {
        let step = (colors * bits + 7) / 8
        let rowSize = stride + (kind == 2 ? 0 : 1)
        guard bytes.count % rowSize == 0 else { throw PDFUnsupported("inline predictor rows") }
        let rows = bytes.count / rowSize
        try bytes.withUnsafeMutableBytes { (raw: UnsafeMutableRawBufferPointer) in
            for y in 0..<rows {
                if y % 128 == 0 { try Task.checkCancellation() }
                let dest = y * stride
                if kind == 2 {
                    // TIFF differences are per component, including packed
                    // samples and big-endian 16-bit carries. Preserve row padding.
                    let mask = (1 << bits) - 1
                    func sample(_ n: Int) -> Int {
                        let p = dest + n * bits / 8
                        if bits == 16 { return Int(raw[p]) * 256 + Int(raw[p + 1]) }
                        return (Int(raw[p]) >> (8 - bits - n * bits % 8)) & mask
                    }
                    for n in colors..<samples {
                        let value = (sample(n) + sample(n - colors)) & mask
                        let p = dest + n * bits / 8
                        if bits == 16 {
                            raw[p] = UInt8(value >> 8)
                            raw[p + 1] = UInt8(truncatingIfNeeded: value)
                        } else {
                            let shift = 8 - bits - n * bits % 8
                            raw[p] = (raw[p] & ~UInt8(mask << shift)) | UInt8(value << shift)
                        }
                    }
                    continue
                }
                // Compact PNG rows over their filter bytes as we go. The
                // preceding row is already reconstructed at the output stride.
                let src = y * rowSize
                let tag = raw[src]
                for x in 0..<stride {
                    let p = dest + x
                    let left = x >= step ? Int(raw[p - step]) : 0
                    let above = y > 0 ? Int(raw[p - stride]) : 0
                    let prediction: Int
                    switch tag {
                    case 0: prediction = 0
                    case 1: prediction = left
                    case 2: prediction = above
                    case 3: prediction = (left + above) / 2
                    case 4:
                        let corner = y > 0 && x >= step ? Int(raw[p - stride - step]) : 0
                        let a = abs(above - corner), b = abs(left - corner), c = abs(left + above - 2 * corner)
                        prediction = a <= b && a <= c ? left : (b <= c ? above : corner)
                    default: throw PDFUnsupported("inline PNG predictor")
                    }
                    raw[p] = raw[src + 1 + x] &+ UInt8(prediction)
                }
            }
        }
        bytes.count = rows * stride
    }
}
