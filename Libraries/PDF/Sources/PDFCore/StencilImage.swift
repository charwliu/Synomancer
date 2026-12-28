import CoreGraphics
import Foundation
import GraphicsCore
import GraphicsCoreCG
import zlib

struct StencilImage: Hashable {
    let width, height: Int
    let samples: Data
    let inverted: Bool
    let color: SRGBA

    static func length(_ w: Int, _ h: Int) throws -> Int {
        guard w > 0, h > 0, w <= (16 << 20) / h else { throw PDFUnsupported("image stencil dimensions") }
        return ((w + 7) / 8) * h
    }
}

extension Interpreter {
    func reserveStencil(_ width: Int, _ height: Int) throws -> Int {
        let length = try StencilImage.length(width, height)
        guard width * height <= (256 << 20) - sourcePixels else { throw PDFUnsupported("expanded mask budget") }
        sourcePixels += width * height
        return length
    }

    func stencil(width: Int, height: Int, samples: Data, decode: [Double], smooth: Bool) throws {
        guard try samples.count == StencilImage.length(width, height), decode == [0, 1] || decode == [1, 0],
              case .solid(let color) = state.fill else { throw PDFUnsupported("image stencil data") }
        let key = StencilImage(width: width, height: height, samples: samples, inverted: decode[0] == 1, color: color)
        let id: ImageID
        if let cached = stencilImages[key] {
            id = cached
        } else {
            let count = width * height
            guard count * 4 <= (64 << 20) - imageBytes else {
                throw PDFUnsupported("image stencil budget")
            }
            imageBytes += count * 4
            let v = color.components
            let pixel = [v.x * v.w, v.y * v.w, v.z * v.w, v.w].map { UInt8(($0 * 255).rounded()) }
            var bytes = [UInt8](repeating: 0, count: count * 4)
            let stride = (width + 7) / 8
            for y in 0..<height {
                if y % 256 == 0 { try Task.checkCancellation() }
                for x in 0..<width {
                    let bit = samples[y * stride + x / 8] & (128 >> (x % 8))
                    if (bit != 0) == key.inverted {
                        let start = (y * width + x) * 4
                        for i in 0..<4 { bytes[start + i] = pixel[i] }
                    }
                }
            }
            id = try ImageID(scope: scope, key: String(images.count), revision: 0)
            images.append(try ImageResource(id: id, width: width, height: height, rowBytes: width * 4,
                format: .premultipliedRGBA8, space: .sRGB, orientation: .up, bytes: bytes))
            stencilImages[key] = id
        }
        let transform = CGAffineTransform(a: 1, b: 0, c: 0, d: -1, tx: 0, ty: 1).concatenating(state.ctm)
        commands.append(.image(id, try GraphicsCG.transform(transform), !smooth))
    }

    /// Use row stride or a self-terminating filter to consume the precise
    /// payload length, even when its bytes spell an operator or whitespace.
    func inlineStencil(_ lexer: inout Lexer) throws {
        var width = 0, height = 0
        var filter: String?
        var mask = false, smooth = false
        var decode = [0.0, 1.0]
        var seen = Set<String>()
        let keys = ["F": "Filter", "W": "Width", "H": "Height", "IM": "ImageMask", "BPC": "BitsPerComponent",
                    "D": "Decode", "I": "Interpolate"]
        while true {
            let item = try require(lexer.next())
            if case .op("ID") = item { break }
            let name = try item.key()
            let key = keys[name] ?? name
            guard seen.insert(key).inserted else { throw PDFUnsupported("duplicate inline image key") }
            let value = try require(lexer.next())
            switch key {
            case "Filter": filter = try value.key()
            case "Width": width = try require(Int(exactly: value.scalar()))
            case "Height": height = try require(Int(exactly: value.scalar()))
            case "BitsPerComponent":
                guard try value.scalar() == 1 else { throw PDFUnsupported("inline mask depth") }
            case "ImageMask", "Interpolate":
                guard case .op(let flag) = value, flag == "true" || flag == "false" else {
                    throw PDFUnsupported("inline image boolean")
                }
                if key == "ImageMask" { mask = flag == "true" } else { smooth = flag == "true" }
            case "Decode":
                guard case .array(let items) = value, items.count == 2 else { throw PDFUnsupported("inline decode") }
                decode = try items.map { try $0.scalar() }
            default: throw PDFUnsupported("unsupported inline image field")
            }
        }
        let length = try reserveStencil(width, height)
        let separator = try lexer.take()
        guard mask, lexer.space(separator) else { throw PDFUnsupported("inline mask header") }
        if separator == 13, lexer.byte == 10 { lexer.i += 1 }
        let start = lexer.i
        let samples: Data
        switch filter {
        case nil:
            guard length < lexer.data.count - start else { throw PDFUnsupported("truncated inline mask") }
            lexer.i += length
            samples = Data(lexer.data[start..<lexer.i])
        case "Fl", "FlateDecode":
            var buffer = Data(count: length)
            var available = uLong(lexer.data.count - start)
            var written = uLongf(length)
            guard available > 0, let source = lexer.data.baseAddress?.advanced(by: start) else {
                throw PDFUnsupported("empty inline Flate stream")
            }
            let status = buffer.withUnsafeMutableBytes { output in
                uncompress2(output.bindMemory(to: UInt8.self).baseAddress, &written,
                            source.assumingMemoryBound(to: UInt8.self), &available)
            }
            guard status == Z_OK, written == length else { throw PDFUnsupported("inline Flate mask") }
            lexer.i += Int(available)
            samples = buffer
        case "AHx", "ASCIIHexDecode":
            var buffer = Data()
            var high: UInt8?
            while true {
                let byte = try lexer.take()
                if byte == 62 { break }
                if lexer.space(byte) { continue }
                guard buffer.count < length else { throw PDFUnsupported("long inline hex mask") }
                let digit = try lexer.hex(byte)
                if let first = high {
                    buffer.append(first << 4 | digit)
                    high = nil
                } else {
                    high = digit
                }
            }
            if let high { buffer.append(high << 4) }
            guard buffer.count == length else { throw PDFUnsupported("short inline hex mask") }
            samples = buffer
        default: throw PDFUnsupported("inline mask filter")
        }
        let terminator = try lexer.take()
        guard lexer.space(terminator), case .op("EI") = try lexer.next() else {
            throw PDFUnsupported("inline mask terminator")
        }
        if !reading {
            try stencil(width: width, height: height, samples: samples,
                        decode: decode, smooth: smooth)
        }
    }
}
