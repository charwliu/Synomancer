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
        try appendPaint(.image(id, try GraphicsCG.transform(transform), !smooth))
    }

    /// Use row stride or a self-terminating filter to consume the precise
    /// payload length, even when its bytes spell an operator or whitespace.
    func inlineImage(_ lexer: inout Lexer, resources: Dict?) throws {
        var width = 0, height = 0
        var filter: String?
        var mask = false, smooth = false
        var bits: Int?
        var space: Operand?
        var decode: [Double]?
        var seen = Set<String>()
        let keys = ["F": "Filter", "W": "Width", "H": "Height", "IM": "ImageMask", "BPC": "BitsPerComponent",
                    "D": "Decode", "I": "Interpolate", "CS": "ColorSpace"]
        while true {
            let item = try require(lexer.next())
            if case .op("ID") = item { break }
            let name = try item.key()
            let key = keys[name] ?? name
            guard seen.insert(key).inserted else { throw PDFUnsupported("duplicate inline image key") }
            let value = try require(lexer.next())
            switch key {
            case "Filter":
                if case .array(let filters) = value, filters.count == 1 {
                    filter = try filters[0].key()
                } else {
                    filter = try value.key()
                }
            case "ColorSpace": space = value
            case "Width": width = try require(Int(exactly: value.scalar()))
            case "Height": height = try require(Int(exactly: value.scalar()))
            case "BitsPerComponent":
                bits = try require(Int(exactly: value.scalar()))
            case "ImageMask", "Interpolate":
                guard case .op(let flag) = value, flag == "true" || flag == "false" else {
                    throw PDFUnsupported("inline image boolean")
                }
                if key == "ImageMask" { mask = flag == "true" } else { smooth = flag == "true" }
            case "Decode":
                guard case .array(let items) = value, items.count <= 8 else { throw PDFUnsupported("inline decode") }
                decode = try items.map { try $0.scalar() }
            default: throw PDFUnsupported("unsupported inline image field")
            }
        }
        let maskLength = try reserveStencil(width, height)
        let raster: InlineRaster?
        let length: Int
        if mask {
            guard space == nil, bits == nil || bits == 1, decode == nil || decode == [0, 1] || decode == [1, 0]
            else { throw PDFUnsupported("inline mask parameters") }
            raster = nil
            length = maskLength
        } else {
            guard type3Stencil != true else { throw PDFUnsupported("color image in Type 3 stencil") }
            let layout = try InlineRaster(width: width, bits: require(bits), space: require(space),
                                          decode: decode, resources: resources)
            raster = layout
            length = layout.rowBytes * height
            guard length <= 64 << 20, reading || width * height * 4 <= (64 << 20) - imageBytes else {
                throw PDFUnsupported("inline image budget")
            }
        }
        let separator = try lexer.take()
        guard lexer.space(separator) else { throw PDFUnsupported("inline image header") }
        if separator == 13, lexer.byte == 10 { lexer.i += 1 }
        let start = lexer.i
        let samples: Data
        switch filter {
        case nil:
            guard length < lexer.data.count - start else { throw PDFUnsupported("truncated inline image") }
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
            guard status == Z_OK, written == length else { throw PDFUnsupported("inline Flate image") }
            lexer.i += Int(available)
            samples = buffer
        case "AHx", "ASCIIHexDecode":
            var buffer = Data()
            var high: UInt8?
            while true {
                let byte = try lexer.take()
                if byte == 62 { break }
                if lexer.space(byte) { continue }
                guard buffer.count < length else { throw PDFUnsupported("long inline hex image") }
                let digit = try lexer.hex(byte)
                if let first = high {
                    buffer.append(first << 4 | digit)
                    high = nil
                } else {
                    high = digit
                }
            }
            if let high { buffer.append(high << 4) }
            guard buffer.count == length else { throw PDFUnsupported("short inline hex image") }
            samples = buffer
        case "RL", "RunLengthDecode":
            var buffer = Data()
            buffer.reserveCapacity(length)
            while true {
                let control = Int(try lexer.take())
                if control == 128 { break }
                let count = control < 128 ? control + 1 : 257 - control
                guard count <= length - buffer.count else { throw PDFUnsupported("long inline run") }
                if control < 128 {
                    guard count <= lexer.data.count - lexer.i else { throw PDFUnsupported("short inline run") }
                    buffer.append(contentsOf: lexer.data[lexer.i..<(lexer.i + count)])
                    lexer.i += count
                } else {
                    buffer.append(contentsOf: repeatElement(try lexer.take(), count: count))
                }
            }
            guard buffer.count == length else { throw PDFUnsupported("short inline image") }
            samples = buffer
        default: throw PDFUnsupported("inline image filter")
        }
        let terminator = try lexer.take()
        guard lexer.space(terminator), case .op("EI") = try lexer.next() else {
            throw PDFUnsupported("inline image terminator")
        }
        guard !reading else { return }
        guard let raster else {
            try stencil(width: width, height: height, samples: samples, decode: decode ?? [0, 1], smooth: smooth)
            return
        }
        guard case .solid(let color) = state.fill else { throw PDFUnsupported("inline image opacity") }
        imageBytes += width * height * 4
        let id = try ImageID(scope: scope, key: String(images.count), revision: 0)
        let rgba = try raster.expand(samples, width: width, height: height)
        images.append(try ImageResource(id: id, width: width, height: height, rowBytes: width * 4,
            format: .premultipliedRGBA8, space: .sRGB, orientation: .up, bytes: rgba))
        let transform = CGAffineTransform(a: 1, b: 0, c: 0, d: -1, tx: 0, ty: 1).concatenating(state.ctm)
        try appendPaint(.image(id, try GraphicsCG.transform(transform), !smooth), opacity: color.components.w)
    }
}

/// The inline stream has no Length. Compute the packed row size before consuming ID data.
private struct InlineRaster {
    let bits, channels, rowBytes: Int
    let palette: [UInt8]?
    let decode: [Double]

    init(width: Int, bits: Int, space: Operand, decode: [Double]?, resources: Dict?) throws {
        guard [1, 2, 4, 8, 16].contains(bits) else { throw PDFUnsupported("inline image depth") }
        self.bits = bits
        func components(_ token: Operand) throws -> Int {
            let key = try token.key()
            let table = resources.flatMap { dict($0, "ColorSpace") }
            switch table.flatMap({ name($0, key) }) ?? key {
            case "G", "DeviceGray": return 1
            case "RGB", "DeviceRGB": return 3
            default: throw PDFUnsupported("inline image color space")
            }
        }
        let count: Int
        if case .array(let entries) = space {
            guard entries.count == 4, try ["I", "Indexed"].contains(entries[0].key()), bits <= 8,
                  let last = try Int(exactly: entries[2].scalar()), (0...255).contains(last),
                  case .bytes(let bytes) = entries[3] else { throw PDFUnsupported("inline indexed color space") }
            channels = try components(entries[1])
            guard bytes.count == (last + 1) * channels else { throw PDFUnsupported("inline color table") }
            palette = bytes
            count = 1
        } else {
            channels = try components(space)
            palette = nil
            count = channels
        }
        rowBytes = (width * count * bits + 7) / 8
        let upper = palette == nil ? 1.0 : Double((1 << bits) - 1)
        let ranges = decode ?? Array(repeating: [0.0, upper], count: count).flatMap { $0 }
        guard ranges.count == count * 2, ranges.allSatisfy({ $0.isFinite && abs($0) <= 1e9 }) else {
            throw PDFUnsupported("inline image decode")
        }
        self.decode = ranges
    }

    func expand(_ data: Data, width: Int, height: Int) throws -> [UInt8] {
        let maximum = (1 << bits) - 1
        var rgba = [UInt8](repeating: 255, count: width * height * 4)
        for y in 0..<height {
            if y % 128 == 0 { try Task.checkCancellation() }
            func component(_ index: Int, _ channel: Int, limit: Int) -> Int {
                let offset = y * rowBytes + index * bits / 8
                let sample: Int
                if bits == 16 {
                    sample = Int(data[offset]) * 256 + Int(data[offset + 1])
                } else {
                    sample = (Int(data[offset]) >> (8 - bits - index * bits % 8)) & maximum
                }
                let t = Double(sample) / Double(maximum)
                let value = decode[2 * channel] * (1 - t) + decode[2 * channel + 1] * t
                return Int(min(Double(limit), max(0, palette == nil ? value * 255 : value)).rounded())
            }
            for x in 0..<width {
                let dest = (y * width + x) * 4
                if let palette {
                    let start = component(x, 0, limit: palette.count / channels - 1) * channels
                    for c in 0..<channels { rgba[dest + c] = palette[start + c] }
                } else {
                    for c in 0..<channels {
                        rgba[dest + c] = UInt8(component(x * channels + c, c, limit: 255))
                    }
                }
                if channels == 1 {
                    rgba[dest + 1] = rgba[dest]
                    rgba[dest + 2] = rgba[dest]
                }
            }
        }
        return rgba
    }
}
