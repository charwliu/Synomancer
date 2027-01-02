import Foundation
@_spi(Rendering) @_spi(PDFRendering) import GraphicsCore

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
        // Knockout needs the stencil bits even when the ink is transparent.
        // Cache an opaque tint and apply the graphics state alpha at replay.
        let tint = color.components
        let ink = state.insideKnockout ? try SRGBA(tint.x, tint.y, tint.z) : color
        let key = StencilImage(width: width, height: height, samples: samples, inverted: decode[0] == 1, color: ink)
        let id: ImageID
        if let cached = stencilImages[key] {
            id = cached
        } else {
            let count = width * height
            guard count * 4 <= remainingImageBytes else {
                throw PDFUnsupported("image stencil budget")
            }
            imageBytes += count * 4
            let v = ink.components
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
        let transform = Affine2D(a: 1, b: 0, c: 0, d: -1, tx: 0, ty: 1).concatenating(state.ctm)
        if state.insideKnockout { hardKnockoutImages.insert(id) }
        try appendPaint(.image(id, try Geometry64.checked(transform), !smooth || imageQuality == .none),
                        opacity: state.insideKnockout ? tint.w : 1)
    }

    /// Use row stride or a self-terminating filter to consume the precise
    /// payload length, even when its bytes spell an operator or whitespace.
    func inlineImage(_ lexer: inout Lexer, resources: ResourceDict?, paint: Bool,
                     skipImage: () -> Bool) throws -> Bool {
        var width = 0, height = 0
        var filters = [String]()
        var parameters: [Operand]?
        var intent = state.intent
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
            case "Intent": intent = renderingIntent(try value.key())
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
        var profile: PDFColorProfile?
        var nonmarking = false
        var tint: PDFTint?
        let raster: PDFDeviceRaster?
        let length: Int
        if mask {
            guard space == nil, bits == nil || bits == 1, decode == nil || decode == [0, 1] || decode == [1, 0]
            else { throw PDFUnsupported("inline mask parameters") }
            raster = nil
            length = maskLength
        } else {
            guard type3Stencil != true else { throw PDFUnsupported("color image in Type 3 stencil") }
            let colors = resources.flatMap { dict($0, "ColorSpace") }
            var resolved = try require(space)
            if case .name(let key) = resolved, let colors, let array = list(colors, key) {
                var tag: String?
                guard resourceName(array, 0, &tag), let tag else { throw PDFUnsupported("inline color space") }
                if tag == "Indexed" {
                    resolved = try indexedImageSpace(array, intent: intent)
                } else if tag == "Separation" || tag == "DeviceN" {
                    nonmarking = isNonmarkingColorant(array)
                    if !nonmarking { tint = try singleInkTint(array) }
                    resolved = .name("DeviceGray")
                } else {
                    let base = try colorProfile(array)
                    profile = base
                    resolved = .name(base.deviceName)
                }
            } else if case .array(let entries) = resolved, entries.count == 4,
                      try ["I", "Indexed"].contains(entries[0].key()), case .name(let key) = entries[1],
                      let colors, let array = list(colors, key), case .bytes(let bytes) = entries[3] {
                let last = try require(Int(exactly: entries[2].scalar()))
                resolved = try colorProfile(array).indexedPalette(last: last, bytes: bytes, intent: intent)
            }
            let layout = try PDFDeviceRaster(width: width, bits: require(bits), space: resolved,
                                             decode: decode ?? profile?.limits, resources: profile == nil && tint == nil && !nonmarking ? resources : nil)
            raster = layout
            length = layout.rowBytes * height
            guard length <= 64 << 20 else {
                throw PDFUnsupported("inline image budget")
            }
        }
        let skipped = paint && !mask && !nonmarking && !reading && skipImage()
        guard mask || reading || skipped || width * height * 4 <= remainingImageBytes else {
            throw PDFUnsupported("inline image budget")
        }
        let separator = try lexer.take()
        guard lexer.space(separator) else { throw PDFUnsupported("inline image header") }
        if separator == 13, lexer.byte == 10 { lexer.i += 1 }
        let samples = try lexer.inlineSamples(filters: filters, parameters: parameters, length: length,
                                              width: width, height: height, jpegComponents: raster?.jpegComponents,
                                              budget: &inlineFilterBudget, discard: skipped)
        let terminator = try lexer.take()
        guard lexer.space(terminator), case .op("EI") = try lexer.next() else {
            throw PDFUnsupported("inline image terminator")
        }
        guard !nonmarking, !mask || state.fillSpace.marks else { return false }
        guard paint, !reading, !skipped else { return true }
        guard let raster else {
            try stencil(width: width, height: height, samples: samples, decode: decode ?? [0, 1], smooth: smooth)
            return true
        }
        guard case .solid(let color) = state.fill else { throw PDFUnsupported("inline image opacity") }
        imageBytes += width * height * 4
        let id = try ImageID(scope: scope, key: String(images.count), revision: 0)
        let rgba: [UInt8]
        if let profile {
            rgba = try raster.convert(samples, width: width, height: height, profile: profile, intent: intent)
        } else {
            rgba = try raster.expand(samples, width: width, height: height, intent: intent, tint: tint)
        }
        images.append(try ImageResource(id: id, width: width, height: height, rowBytes: width * 4,
            format: .premultipliedRGBA8, space: .sRGB, orientation: .up, bytes: rgba))
        let transform = Affine2D(a: 1, b: 0, c: 0, d: -1, tx: 0, ty: 1).concatenating(state.ctm)
        try appendPaint(.image(id, try Geometry64.checked(transform), !smooth || imageQuality == .none), opacity: color.components.w)
        return true
    }
}

extension PDFColorProfile {
    var deviceName: String {
        switch space.numberOfComponents {
        case 1: "DeviceGray"
        case 3: "DeviceRGB"
        default: "DeviceCMYK"
        }
    }

    // Convert only the lookup table. Decode and color keys still act on
    // the packed indices, never on the converted RGB components.
    func indexedPalette(last: Int, bytes: [UInt8], intent: RasterProfile.Intent) throws -> Operand {
        guard (0...255).contains(last), bytes.count == (last + 1) * space.numberOfComponents else {
            throw PDFUnsupported("profile palette size")
        }
        let raster = try PDFDeviceRaster(width: last + 1, bits: 8, space: .name(deviceName),
                                         decode: limits, resources: nil)
        let rgba = try raster.convert(Data(bytes), width: last + 1, height: 1, profile: self, intent: intent)
        var rgb = [UInt8]()
        for i in stride(from: 0, to: rgba.count, by: 4) { rgb.append(contentsOf: rgba[i..<(i + 3)]) }
        return .array([.name("Indexed"), .name("DeviceRGB"), .value(Double(last)), .bytes(rgb)])
    }
}

/// The inline stream has no Length. Compute the packed row size before consuming ID data.
struct PDFDeviceRaster {
    let bits, channels, rowBytes: Int
    let palette: [UInt8]?
    let decode: [Double]
    var jpegComponents: Int? { bits == 8 && palette == nil ? channels : nil }
    var isPackedCMYK: Bool {
        channels == 4 && bits == 8 && palette == nil && decode == [0, 1, 0, 1, 0, 1, 0, 1]
    }

    init(width: Int, bits: Int, space: Operand, decode: [Double]?, resources: ResourceDict?) throws {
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

    func convert(_ data: Data, width: Int, height: Int, profile: PDFColorProfile,
                 intent: RasterProfile.Intent) throws -> [UInt8] {
        let samples = try profileSamples(data, width: width, height: height, profile: profile, coverage: nil)
        return try profile.rgba(samples, intent: intent)
    }

    /// Rows are byte-aligned. Color keys compare the original integers,
    /// before Decode, palette lookup or color conversion.
    func rawSample(_ data: Data, row: Int, index: Int) -> Int {
        let offset = data.startIndex + row * rowBytes + index * bits / 8
        if bits == 16 { return Int(data[offset]) * 256 + Int(data[offset + 1]) }
        return (Int(data[offset]) >> (8 - bits - index * bits % 8)) & ((1 << bits) - 1)
    }

    /// Decode the original single component before evaluating the tint.
    /// Batch the alternate profile conversion rather than converting one
    /// color object per pixel, and keep 16-bit source codes until after lookup.
    private func tinted(_ data: Data, width: Int, height: Int, intent: RasterProfile.Intent,
                        tint: PDFTint) throws -> [UInt8] {
        guard channels == 1, palette == nil else { throw PDFUnsupported("tint raster layout") }
        let maximum = Double((1 << bits) - 1)
        let count = tint.alternate.count
        var samples = Data(count: width * height * count)
        try samples.withUnsafeMutableBytes { (bytes: UnsafeMutableRawBufferPointer) in
            for y in 0..<height {
                try Task.checkCancellation()
                for x in 0..<width {
                    let t = Double(rawSample(data, row: y, index: x)) / maximum
                    let v = tint.ramp.evaluate(decode[0] * (1 - t) + decode[1] * t)
                    let start = (y * width + x) * count
                    for c in 0..<count {
                        bytes[start + c] = UInt8((min(1, max(0, v[c])) * 255).rounded())
                    }
                }
            }
        }
        if case .profile(let profile) = tint.alternate {
            let output = try PDFDeviceRaster(width: width, bits: 8, space: .name(profile.deviceName),
                                             decode: nil, resources: nil)
            return try output.convert(samples, width: width, height: height, profile: profile, intent: intent)
        }
        let output = try PDFDeviceRaster(width: width, bits: 8, space: .name(count == 1 ? "DeviceGray" : "DeviceRGB"),
                                         decode: nil, resources: nil)
        return try output.expand(samples, width: width, height: height, intent: intent)
    }

    func expand(_ data: Data, width: Int, height: Int, intent: RasterProfile.Intent,
                colorKey: [ClosedRange<Int>]? = nil, tint: PDFTint? = nil) throws -> [UInt8] {
        guard data.count == rowBytes * height else { throw PDFUnsupported("image sample length") }
        if let tint {
            var rgba = try tinted(data, width: width, height: height, intent: intent, tint: tint)
            if let colorKey { try applyKey(colorKey, data: data, width: width, height: height, to: &rgba) }
            return rgba
        }
        // An identity Decode leaves packed 8-bit CMYK ready for the profile.
        if isPackedCMYK, colorKey == nil {
            return try PDFColorProfile.deviceCMYK.rgba(data, intent: intent)
        }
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
            rgba = try PDFColorProfile.deviceCMYK.rgba(Data(rgba), intent: intent)
        }
        if let colorKey { try applyKey(colorKey, data: data, width: width, height: height, to: &rgba) }
        return rgba
    }

    func applyKey(_ colorKey: [ClosedRange<Int>], data: Data, width: Int, height: Int,
                  to rgba: inout [UInt8]) throws {
        guard data.count == rowBytes * height, rgba.count == 4 * width * height else {
            throw PDFUnsupported("color key dimensions")
        }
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

    /// Undo preblending in the source components before any nonlinear profile conversion.
    func profileSamples(_ data: Data, width: Int, height: Int, profile: PDFColorProfile,
                        coverage: PDFImageCoverage?) throws -> Data {
        guard data.count == rowBytes * height, channels == profile.space.numberOfComponents, palette == nil else {
            throw PDFUnsupported("profile sample dimensions")
        }
        if bits == 8 && coverage?.sourceMatte == nil {
            return try profile.imageSamples(data, decode: decode)
        }
        var result = Data(count: width * height * channels)
        let maximum = Double((1 << bits) - 1)
        try result.withUnsafeMutableBytes { (output: UnsafeMutableRawBufferPointer) in
            for i in 0..<(width * height) {
                if i.isMultiple(of: 16384) { try Task.checkCancellation() }
                let x = i % width, y = i / width
                let matte = coverage?.sourceMatte
                let alpha = matte == nil ? 1 : coverage?.opacity(x, y) ?? 1
                for c in 0..<channels {
                    let t = Double(rawSample(data, row: y, index: x * channels + c)) / maximum
                    var value = decode[2 * c] * (1 - t) + decode[2 * c + 1] * t
                    if let matte {
                        value = alpha > 0 ? (value - (1 - alpha) * matte[c]) / alpha : 0
                    }
                    output[i * channels + c] = UInt8((profile.clipped(value, channel: c) * 255).rounded())
                }
            }
        }
        return result
    }
}

/// An explicit image mask has stencil polarity, while a soft mask supplies opacity.
/// Both cover the same unit square as the parent, even at a different resolution.
struct PDFImageCoverage {
    let width, height: Int
    private let plane: PDFDeviceRaster
    private let bytes: Data
    private let smooth: Bool
    private let matte: [Double]?
    let sourceMatte: [Double]?

    init(_ stream: ResourceStream, soft: Bool, parentSpace: String?, profile: PDFColorProfile?,
         width w: Int, height h: Int, budget: Int) throws {
        let info = try require(resourceDictionary(stream))
        width = try integer(info, "Width")
        height = try integer(info, "Height")
        guard width > 0, height > 0, width <= min(budget, 16 << 20) / height,
              name(info, "Subtype") == "Image", !["Mask", "SMask", "OC"].contains(where: { has(info, $0) })
        else { throw PDFUnsupported("image mask dictionary") }
        var stencil = false, interpolate = false
        guard !has(info, "ImageMask") || resourceBoolean(info, "ImageMask", &stencil),
              !has(info, "Interpolate") || resourceBoolean(info, "Interpolate", &interpolate)
        else { throw PDFUnsupported("image mask flags") }
        smooth = interpolate
        let jpx = soft && PDFJPX.applies(to: info)
        var range = try !jpx && has(info, "Decode") ? numbers(list(info, "Decode"), 2) : [0, 1]
        let depth: Int
        if soft {
            guard !stencil, name(info, "ColorSpace") == "DeviceGray" else { throw PDFUnsupported("soft mask color") }
            depth = try jpx ? 8 : integer(info, "BitsPerComponent")
        } else {
            guard stencil, !has(info, "ColorSpace"), range == [0, 1] || range == [1, 0],
                  try !has(info, "BitsPerComponent") || integer(info, "BitsPerComponent") == 1
            else { throw PDFUnsupported("explicit image mask") }
            depth = 1
            range.reverse()
        }
        if has(info, "Matte") {
            guard soft, width == w, height == h, profile != nil || parentSpace == "DeviceGray" || parentSpace == "DeviceRGB"
            else { throw PDFUnsupported("image matte space or dimensions") }
            let values = try numbers(list(info, "Matte"), profile?.space.numberOfComponents ?? (parentSpace == "DeviceGray" ? 1 : 3))
            guard values.allSatisfy({ (0...1).contains($0) }) else { throw PDFUnsupported("image matte range") }
            if let profile {
                guard values.indices.allSatisfy({ profile.clipped(values[$0], channel: $0) == values[$0] })
                else { throw PDFUnsupported("profile matte range") }
                sourceMatte = values
                matte = nil
            } else {
                sourceMatte = nil
                matte = values.count == 1 ? Array(repeating: values[0], count: 3) : values
            }
        } else {
            sourceMatte = nil
            matte = nil
        }
        plane = try PDFDeviceRaster(width: width, bits: depth, space: .name("DeviceGray"), decode: range, resources: nil)
        var format = ImagePayloadFormat.raw
        let data = try stream.imagePayload(format: &format)
        guard data.count <= 32 << 20 else { throw PDFUnsupported("oversized image mask") }
        if jpx {
            bytes = try PDFJPX.samples(data, format: format, dictionary: info,
                                       width: width, height: height, components: 1)
        } else if format == .jpegEncoded, soft, depth == 8 {
            let samples = data.withUnsafeBytes { [wMask = width, hMask = height] in
                ImageDecoder.jpegSamples($0, width: wMask, height: hMask, components: 1, transform: nil)
            }
            bytes = try require(samples, "grayscale JPEG soft mask").samples
        } else {
            guard format == .raw else { throw PDFUnsupported("image mask encoding") }
            bytes = data
        }
        guard bytes.count == plane.rowBytes * height else { throw PDFUnsupported("image mask length") }
    }

    func opacity(_ x: Int, _ y: Int) -> Double {
        let t = Double(plane.rawSample(bytes, row: y, index: x)) / Double((1 << plane.bits) - 1)
        return min(1, max(0, plane.decode[0] * (1 - t) + plane.decode[1] * t))
    }

    /// Only visible pixels need the CMYK profile transform when a byte mask
    /// shares the pixel grid. Process bounded batches and leave the source
    /// pixel positions and the mask's precision intact.
    func composePackedCMYK(_ ink: Data, width w: Int, height h: Int, intent: RasterProfile.Intent) throws -> [UInt8]? {
        guard w == width, h == height, plane.bits == 8, plane.decode == [0, 1], matte == nil, sourceMatte == nil else { return nil }
        let count = w * h
        guard ink.count == count * 4 else { throw PDFUnsupported("image sample length") }
        let profile = PDFColorProfile.deviceCMYK
        if bytes.allSatisfy({ $0 == 255 }) { return try profile.rgba(ink, intent: intent) }
        let capacity = min(32_768, count)
        let packed = UnsafeMutableRawPointer.allocate(byteCount: capacity * 4, alignment: 16)
        defer { packed.deallocate() }
        var output = [UInt8](repeating: 0, count: ink.count)
        try bytes.withUnsafeBytes { (mask: UnsafeRawBufferPointer) in
            try ink.withUnsafeBytes { (samples: UnsafeRawBufferPointer) in
                try output.withUnsafeMutableBufferPointer { pixels in
                    for start in stride(from: 0, to: count, by: capacity) {
                        try Task.checkCancellation()
                        let end = min(start + capacity, count)
                        var visible = 0
                        for i in start..<end where mask[i] != 0 {
                            let value = samples.loadUnaligned(fromByteOffset: i * 4, as: UInt32.self)
                            packed.storeBytes(of: value, toByteOffset: visible * 4, as: UInt32.self)
                            visible += 1
                        }
                        guard visible > 0 else { continue }
                        let input = Data(bytesNoCopy: packed, count: visible * 4, deallocator: .none)
                        let colors = try profile.rgba(input, intent: intent)
                        var offset = 0
                        for i in start..<end where mask[i] != 0 {
                            let a = Int(mask[i]), target = i * 4
                            for c in 0..<3 { pixels[target + c] = Self.premultiply(colors[offset + c], alpha: a) }
                            pixels[target + 3] = UInt8(a)
                            offset += 4
                        }
                    }
                }
            }
        }
        return output
    }

    private static func premultiply(_ value: UInt8, alpha: Int) -> UInt8 {
        UInt8((Int(value) * alpha + 127) / 255)
    }

    func apply(to rgba: inout [UInt8], width w: Int, height h: Int, smooth imageSmooth: Bool) throws {
        if w == width, h == height, plane.bits == 8, matte == nil {
            // The grids already coincide. Round the same premultiplication
            // directly in bytes, with no resampling of the image or the mask.
            let alpha = (0...255).map { sample in
                let t = Double(sample) / 255
                let value = min(1, max(0, plane.decode[0] * (1 - t) + plane.decode[1] * t))
                return UInt8((255 * value).rounded())
            }
            try bytes.withUnsafeBytes { (mask: UnsafeRawBufferPointer) in
                try rgba.withUnsafeMutableBufferPointer { pixels in
                    for i in 0..<(w * h) {
                        if i.isMultiple(of: 16384) { try Task.checkCancellation() }
                        let a = Int(alpha[Int(mask[i])])
                        let offset = 4 * i
                        if a < 255 {
                            for c in 0..<3 {
                                pixels[offset + c] = Self.premultiply(pixels[offset + c], alpha: a)
                            }
                        }
                        pixels[offset + 3] = UInt8(a)
                    }
                }
            }
            return
        }
        let cols = max(w, width), rows = max(h, height)
        let expanded = cols != w || rows != h
        let original = expanded ? rgba : []
        if expanded { rgba = Array(repeating: 0, count: cols * rows * 4) }
        for i in 0..<(cols * rows) {
            if i.isMultiple(of: 16384) { try Task.checkCancellation() }
            let x = i % cols, y = i / cols
            func sample(_ sw: Int, _ sh: Int, _ linear: Bool, _ read: (Int, Int) -> Double) -> Double {
                if sw == cols && sh == rows { return read(x, y) }
                let u = (Double(x) + 0.5) * Double(sw) / Double(cols)
                let v = (Double(y) + 0.5) * Double(sh) / Double(rows)
                if !linear { return read(Int(u), Int(v)) }
                let a = max(0, u - 0.5), b = max(0, v - 0.5)
                let l = Int(a), t = Int(b), r = min(l + 1, sw - 1), d = min(t + 1, sh - 1)
                let dx = a - Double(l), dy = b - Double(t)
                return (read(l, t) * (1 - dx) + read(r, t) * dx) * (1 - dy)
                    + (read(l, d) * (1 - dx) + read(r, d) * dx) * dy
            }
            let alpha = sample(width, height, smooth, opacity)
            let a = Int((255 * alpha).rounded())
            for c in 0..<3 {
                let offset = 4 * i + c
                let value = expanded ? sample(w, h, imageSmooth) { Double(original[($1 * w + $0) * 4 + c]) }
                                     : Double(rgba[offset])
                // Recover premultiplied color directly, including the zero-alpha case.
                let component = matte.map { value - 255 * (1 - alpha) * $0[c] } ?? (value * Double(a) / 255)
                rgba[offset] = UInt8(min(a, max(0, Int(component.rounded()))))
            }
            rgba[4 * i + 3] = UInt8(a)
        }
    }
}
