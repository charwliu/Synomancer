import Accelerate
import CoreGraphics
import Foundation
import GraphicsCore
import GraphicsCoreCG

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
        var filters = [String]()
        var parameters: [Operand]?
        var mask = false, smooth = false
        var bits: Int?
        var space: Operand?
        var decode: [Double]?
        var seen = Set<String>()
        let keys = ["F": "Filter", "W": "Width", "H": "Height", "IM": "ImageMask", "BPC": "BitsPerComponent",
                    "D": "Decode", "I": "Interpolate", "CS": "ColorSpace", "DP": "DecodeParms"]
        while true {
            let item = try require(lexer.next())
            if case .op("ID") = item { break }
            let name = try item.key()
            let key = keys[name] ?? name
            guard seen.insert(key).inserted else { throw PDFUnsupported("duplicate inline image key") }
            let value = try require(lexer.next(decodeParms: key == "DecodeParms"))
            switch key {
            case "Filter":
                if case .array(let items) = value {
                    guard (1...8).contains(items.count) else { throw PDFUnsupported("inline filter count") }
                    filters = try items.map { try $0.key() }
                } else {
                    filters = [try value.key()]
                }
            case "DecodeParms":
                switch value {
                case .array(let items): parameters = items
                case .op("null"): break
                default: parameters = [value]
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
        let raster: PDFDeviceRaster?
        let length: Int
        if mask {
            guard space == nil, bits == nil || bits == 1, decode == nil || decode == [0, 1] || decode == [1, 0]
            else { throw PDFUnsupported("inline mask parameters") }
            raster = nil
            length = maskLength
        } else {
            guard type3Stencil != true else { throw PDFUnsupported("color image in Type 3 stencil") }
            let layout = try PDFDeviceRaster(width: width, bits: require(bits), space: require(space),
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
        let samples = try lexer.inlineSamples(filters: filters, parameters: parameters, length: length,
                                              width: width, height: height, jpegComponents: raster?.jpegComponents,
                                              budget: &inlineFilterBudget)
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
        let rgba = try raster.expand(samples, width: width, height: height, intent: state.intent)
        images.append(try ImageResource(id: id, width: width, height: height, rowBytes: width * 4,
            format: .premultipliedRGBA8, space: .sRGB, orientation: .up, bytes: rgba))
        let transform = CGAffineTransform(a: 1, b: 0, c: 0, d: -1, tx: 0, ty: 1).concatenating(state.ctm)
        try appendPaint(.image(id, try GraphicsCG.transform(transform), !smooth), opacity: color.components.w)
    }
}

/// The inline stream has no Length. Compute the packed row size before consuming ID data.
struct PDFDeviceRaster {
    let bits, channels, rowBytes: Int
    let palette: [UInt8]?
    let decode: [Double]
    var jpegComponents: Int? { bits == 8 && palette == nil ? channels : nil }

    init(width: Int, bits: Int, space: Operand, decode: [Double]?, resources: Dict?) throws {
        guard [1, 2, 4, 8, 16].contains(bits) else { throw PDFUnsupported("inline image depth") }
        self.bits = bits
        func components(_ token: Operand) throws -> Int {
            let key = try token.key()
            let table = resources.flatMap { dict($0, "ColorSpace") }
            switch table.flatMap({ name($0, key) }) ?? key {
            case "G", "DeviceGray": return 1
            case "RGB", "DeviceRGB": return 3
            case "CMYK", "DeviceCMYK": return 4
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

    /// Rows are byte-aligned. Color keys compare the original integers,
    /// before Decode, palette lookup or color conversion.
    func rawSample(_ data: Data, row: Int, index: Int) -> Int {
        let offset = data.startIndex + row * rowBytes + index * bits / 8
        if bits == 16 { return Int(data[offset]) * 256 + Int(data[offset + 1]) }
        return (Int(data[offset]) >> (8 - bits - index * bits % 8)) & ((1 << bits) - 1)
    }

    func expand(_ data: Data, width: Int, height: Int, intent: CGColorRenderingIntent,
                colorKey: [ClosedRange<Int>]? = nil) throws -> [UInt8] {
        guard data.count == rowBytes * height else { throw PDFUnsupported("image sample length") }
        let maximum = (1 << bits) - 1
        var rgba = [UInt8](repeating: 255, count: width * height * 4)
        for y in 0..<height {
            if y % 128 == 0 { try Task.checkCancellation() }
            func component(_ index: Int, _ channel: Int, limit: Int) -> Int {
                let sample = rawSample(data, row: y, index: index)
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
        if channels == 4 {
            // The fourth channel is black ink. Convert after Decode and indexed
            // lookup, before applying page opacity or image soft masks.
            let ink = Data(rgba) as CFData
            guard let provider = CGDataProvider(data: ink),
                  let input = CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
                    bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceCMYK(),
                    bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue), provider: provider,
                    decode: nil, shouldInterpolate: false, intent: intent),
                  let rgb = CGColorSpace(name: CGColorSpace.sRGB),
                  var target = vImage_CGImageFormat(bitsPerComponent: 8, bitsPerPixel: 32, colorSpace: rgb,
                    bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue))
            else { throw PDFUnsupported("CMYK image format") }
            target.renderingIntent = intent
            try rgba.withUnsafeMutableBytes { ptr in
                var buffer = vImage_Buffer(data: ptr.baseAddress, height: vImagePixelCount(height),
                                          width: vImagePixelCount(width), rowBytes: width * 4)
                guard vImageBuffer_InitWithCGImage(&buffer, &target, nil, input, vImage_Flags(kvImageNoAllocate))
                        == kvImageNoError else { throw PDFUnsupported("CMYK image conversion") }
            }
        }
        if let colorKey {
            let n = palette == nil ? channels : 1
            guard colorKey.count == n else { throw PDFUnsupported("color key components") }
            for y in 0..<height {
                if y.isMultiple(of: 128) { try Task.checkCancellation() }
                for x in 0..<width {
                    guard colorKey.indices.allSatisfy({ c in
                        colorKey[c].contains(rawSample(data, row: y, index: x * n + c))
                    }) else { continue }
                    let dest = (y * width + x) * 4
                    for c in 0..<4 { rgba[dest + c] = 0 }
                }
            }
        }
        return rgba
    }
}
