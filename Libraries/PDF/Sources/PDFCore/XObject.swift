import Accelerate
import CoreGraphics
import Foundation
@_spi(PDFRendering) import GraphicsCore
import GraphicsCoreCG
import ImageIO

extension Interpreter {
    /// Return the displayed clip bounds for a Form invocation.
    @discardableResult
    func object(_ s: Stream, _ resources: Dict?, _ depth: Int) throws -> CGRect? {
        let d = try require(CGPDFStreamGetDictionary(s))
        if has(d, "OC"), try !layerVisible(require(dict(d, "OC"))) { return nil }
        switch name(d, "Subtype") {
        case "Form":
            guard !has(d, "Ref") else {
                throw PDFUnsupported("referenced Form")
            }
            let saved = state
            let backdrop = needsBackdrop
            defer {
                state = saved
                needsBackdrop = backdrop
            }
            if has(d, "Matrix") { state.ctm = try matrix(numbers(list(d, "Matrix"), 6)).concatenating(state.ctm) }
            let b = try numbers(list(d, "BBox"), 4)
            let rect = CGRect(x: b[0], y: b[1], width: b[2] - b[0], height: b[3] - b[1])
            var t = state.ctm
            commands.append(.save)
            let local = dict(d, "Resources") ?? resources
            let grouped = try beginTransparency(d, resources: local, pageGroup: false)
            commands.append(.clip(try GraphicsCG.path(CGPath(rect: rect, transform: &t)), .nonZero))
            try run(decoded(s), local, depth: depth + 1, formStream: s)
            try endTransparency(grouped)
            commands.append(.restore)
            return rect.applying(t)
        case "Image":
            if reading { return nil }
            let w = try integer(d, "Width")
            let h = try integer(d, "Height")
            var mask: CGPDFBoolean = 0
            if has(d, "ImageMask") {
                guard CGPDFDictionaryGetBoolean(d, "ImageMask", &mask) else { throw PDFUnsupported("ImageMask flag") }
            }
            if mask != 0 {
                guard !["ColorSpace", "Mask", "SMask"].contains(where: { has(d, $0) }),
                      try !has(d, "BitsPerComponent") || integer(d, "BitsPerComponent") == 1 else {
                    throw PDFUnsupported("invalid image stencil")
                }
                let decode = try has(d, "Decode") ? numbers(list(d, "Decode"), 2) : [0, 1]
                var interpolate: CGPDFBoolean = 0
                CGPDFDictionaryGetBoolean(d, "Interpolate", &interpolate)
                let length = try reserveStencil(w, h)
                let samples: Data
                if let cached = maskSamples[s] {
                    samples = cached
                } else {
                    samples = try decoded(s)
                    guard samples.count == length else { throw PDFUnsupported("image stencil size") }
                    maskSamples[s] = samples
                }
                try stencil(width: w, height: h, samples: samples, decode: decode, smooth: interpolate != 0)
                return nil
            }
            guard type3Stencil != true else { throw PDFUnsupported("color image in Type 3 stencil") }
            let jpx = name(d, "Filter") == "JPXDecode"
            let bits = try jpx && !has(d, "BitsPerComponent") ? 8 : integer(d, "BitsPerComponent")
            guard w > 0, h > 0, w <= (16 << 20) / h, w <= ((256 << 20) - sourcePixels) / h,
                  [1, 2, 4, 8, 16].contains(bits),
                  !has(d, "Mask") || has(d, "SMask") || list(d, "Mask") != nil || stream(d, "Mask") != nil
            else { throw PDFUnsupported("image mask, bits or budget") }
            guard case .solid(let color) = state.fill else {
                throw PDFUnsupported("image opacity")
            }
            var profile: PDFColorProfile?
            let channels: Int
            var indexed: Operand?
            var tint: PDFTint?
            // JPEG 2000 can carry its own color space and component depth.
            // Check dimensions before asking ImageIO to materialize pixels.
            var embedded: CGImage?
            if jpx {
                var format = CGPDFDataFormat.raw
                guard try !has(d, "SMaskInData") || integer(d, "SMaskInData") == 0,
                      let data = CGPDFStreamCopyData(s, &format), format == .JPEG2000,
                      CFDataGetLength(data) <= 32 << 20,
                      let source = CGImageSourceCreateWithData(data, [kCGImageSourceShouldCache: false] as CFDictionary),
                      let info = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
                      info[kCGImagePropertyPixelWidth] as? Int == w, info[kCGImagePropertyPixelHeight] as? Int == h,
                      let image = CGImageSourceCreateImageAtIndex(source, 0, [kCGImageSourceShouldCache: false] as CFDictionary),
                      image.width == w, image.height == h,
                      [.none, .noneSkipFirst, .noneSkipLast].contains(image.alphaInfo)
                else { throw PDFUnsupported("JPEG 2000 dimensions or alpha") }
                embedded = image
            }
            switch name(d, "ColorSpace") {
            case nil where !has(d, "ColorSpace") && embedded != nil:
                let space = try require(embedded?.colorSpace, "JPEG 2000 color space")
                guard [.rgb, .monochrome, .cmyk].contains(space.model) else { throw PDFUnsupported("JPEG 2000 color model") }
                profile = PDFColorProfile(space)
                channels = space.numberOfComponents
            case "DeviceRGB": channels = 3
            case "DeviceGray": channels = 1
            case "DeviceCMYK": channels = 4
            default:
                var tag: UnsafePointer<CChar>?
                guard let space = list(d, "ColorSpace"), CGPDFArrayGetName(space, 0, &tag), let tag else {
                    throw PDFUnsupported("image color space")
                }
                switch String(cString: tag) {
                case "Separation":
                    tint = try separation(space)
                    channels = 1
                case "Indexed":
                    indexed = try indexedImageSpace(space, intent: name(d, "Intent").map(renderingIntent) ?? state.intent)
                    channels = 1
                case "ICCBased", "CalGray", "CalRGB":
                    let resolved = try colorProfile(space)
                    profile = resolved
                    channels = resolved.space.numberOfComponents
                default: throw PDFUnsupported("image color space")
                }
            }
            let decode = try has(d, "Decode") ? numbers(list(d, "Decode"), channels * 2) : nil
            let ranges = decode ?? profile?.limits ?? Array(repeating: [0.0, 1.0], count: channels).flatMap { $0 }
            let colorKey = try (has(d, "SMask") ? nil : list(d, "Mask")).map { values -> [ClosedRange<Int>] in
                let pairs = try numbers(values, channels * 2)
                return try (0..<channels).map { c in
                    guard let lo = Int(exactly: pairs[2 * c]), let hi = Int(exactly: pairs[2 * c + 1]),
                          lo >= 0, lo <= hi, hi < 1 << bits else { throw PDFUnsupported("image color key") }
                    return lo...hi
                }
            }
            var interpolate: CGPDFBoolean = 0
            CGPDFDictionaryGetBoolean(d, "Interpolate", &interpolate)
            // Keep native samples for semantic programs, nearest sampling and zoomed views.
            // A high-DPI tiled page can far exceed the scene budget at its source resolution.
            var width = w, height = h
            if let scale, interpolate != 0, w * h >= 512 * 512 {
                let t = state.ctm
                let dx = hypot(t.a * scale.width, t.b * scale.height)
                let dy = hypot(t.c * scale.width, t.d * scale.height)
                if dx > 0, dy > 0, dx * 1.5 < CGFloat(w), dy * 1.5 < CGFloat(h) {
                    width = Int(ceil(dx * 1.5))
                    height = Int(ceil(dy * 1.5))
                }
            }
            // SMask takes precedence over both explicit and color-key masks.
            let soft = has(d, "SMask")
            let maskStream = try soft ? require(stream(d, "SMask"), "image soft mask") : stream(d, "Mask")
            if soft, channels == 4, profile == nil, let maskStream,
               let info = CGPDFStreamGetDictionary(maskStream), has(info, "Matte") {
                profile = PDFColorProfile(CGColorSpaceCreateDeviceCMYK())
            }
            let coverage = try maskStream.map {
                try PDFImageCoverage($0, soft: soft, parentSpace: name(d, "ColorSpace"), profile: profile,
                                     width: w, height: h, budget: (256 << 20) - sourcePixels - w * h)
            }
            let gridWidth = max(w, coverage?.width ?? 0), gridHeight = max(h, coverage?.height ?? 0)
            guard gridWidth <= (16 << 20) / gridHeight else { throw PDFUnsupported("combined mask dimensions") }
            if width == w && height == h { width = gridWidth; height = gridHeight }
            if let coverage { sourcePixels += coverage.width * coverage.height }
            guard width * height * 4 <= (64 << 20) - imageBytes else { throw PDFUnsupported("image budget") }
            sourcePixels += w * h
            var format = CGPDFDataFormat.raw
            let decodedSamples = embedded == nil ? CGPDFStreamCopyData(s, &format) : nil
            imageBytes += width * height * 4
            let expand = embedded == nil && profile == nil && (bits != 8 || channels == 4 || indexed != nil || tint != nil || colorKey != nil)
            var rgba = expand ? [] : [UInt8](repeating: 255, count: w * h * 4)
            if let embedded {
                guard embedded.colorSpace?.numberOfComponents == channels, indexed == nil, tint == nil,
                      colorKey == nil, coverage?.sourceMatte == nil, profile?.limits == nil else {
                    throw PDFUnsupported("JPEG 2000 component mapping")
                }
                let intent = name(d, "Intent").map(renderingIntent) ?? state.intent
                let input = try profile.map { try require(embedded.copy(colorSpace: $0.space), "JPEG 2000 profile") } ?? embedded
                try PDFDeviceRaster.convertToSRGB(input, intent: intent, into: &rgba)
            } else if expand {
                let samples = try require(decodedSamples)
                let space: Operand = try tint != nil ? .name("DeviceGray") : indexed ?? .name(require(name(d, "ColorSpace")))
                let raster = try PDFDeviceRaster(width: w, bits: bits, space: space, decode: decode, resources: nil)
                var ink = samples as Data
                if format == .jpegEncoded {
                    let components = try require(raster.jpegComponents, "JPEG image components")
                    let params = dict(d, "DecodeParms")
                    let transform = try params.flatMap { try has($0, "ColorTransform") ? integer($0, "ColorTransform") : nil }
                    let decoded = ink.withUnsafeBytes {
                        RasterDecoder.jpegSamples($0, width: w, height: h, components: components, transform: transform)
                    }
                    ink = try require(decoded, "image JPEG").samples
                } else if format != .raw {
                    throw PDFUnsupported("device image encoding")
                }
                let intent = name(d, "Intent").map(renderingIntent) ?? state.intent
                rgba = try raster.expand(ink, width: w, height: h, intent: intent, colorKey: colorKey, tint: tint)
            } else if format == .jpegEncoded || profile != nil {
                let samples = try require(decodedSamples)
                let intent = name(d, "Intent").map(renderingIntent) ?? state.intent
                guard profile != nil || !has(d, "Decode") else { throw PDFUnsupported("image decode") }
                var jpegSource: CGImageSource?
                defer { if let jpegSource { CGImageSourceRemoveCacheAtIndex(jpegSource, 0) } }
                let input: CGImage
                let remap = profile?.limits != nil || has(d, "Decode") || bits != 8 || coverage?.sourceMatte != nil
                var keyed: (PDFDeviceRaster, Data, [ClosedRange<Int>])?
                guard format != .jpegEncoded || bits == 8 else { throw PDFUnsupported("JPEG component depth") }
                if format == .jpegEncoded && !remap && channels != 4 && colorKey == nil {
                    guard CFDataGetLength(samples) <= 32 << 20,
                        let source = CGImageSourceCreateWithData(samples, [kCGImageSourceShouldCache: false] as CFDictionary),
                        let image = CGImageSourceCreateImageAtIndex(
                            source, 0, [kCGImageSourceShouldCache: false] as CFDictionary),
                        image.width == w, image.height == h, image.colorSpace?.numberOfComponents == channels
                    else { throw PDFUnsupported("JPEG dimensions or color") }
                    jpegSource = source
                    input = try profile.map { try require(image.copy(colorSpace: $0.space), "JPEG profile") } ?? image
                } else {
                    let profile = try require(profile, "ICC image profile")
                    var bytes = samples as Data
                    if format == .jpegEncoded {
                        let params = dict(d, "DecodeParms")
                        let transform = try params.flatMap { try has($0, "ColorTransform") ? integer($0, "ColorTransform") : nil }
                        let decoded = bytes.withUnsafeBytes {
                            RasterDecoder.jpegSamples($0, width: w, height: h, components: channels, transform: transform)
                        }
                        bytes = try require(decoded, "ICC JPEG").samples
                    } else if format != .raw { throw PDFUnsupported("ICC image encoding") }
                    let space = profile.deviceName
                    let raster = try PDFDeviceRaster(width: w, bits: bits, space: .name(space), decode: ranges, resources: nil)
                    guard bytes.count == raster.rowBytes * h else { throw PDFUnsupported("ICC sample length") }
                    if let colorKey { keyed = (raster, bytes, colorKey) }
                    if remap {
                        bytes = try raster.profileSamples(bytes, width: w, height: h, profile: profile, coverage: coverage)
                    }
                    guard let provider = CGDataProvider(data: bytes as CFData),
                          let image = CGImage(width: w, height: h, bitsPerComponent: 8,
                              bitsPerPixel: 8 * channels, bytesPerRow: w * channels, space: profile.space,
                              bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue), provider: provider,
                              decode: nil, shouldInterpolate: interpolate != 0, intent: intent)
                    else { throw PDFUnsupported("ICC image samples") }
                    input = image
                }
                try PDFDeviceRaster.convertToSRGB(input, intent: intent, into: &rgba)
                if let (raster, raw, key) = keyed {
                    try raster.applyKey(key, data: raw, width: w, height: h, to: &rgba)
                }
            } else {
                let samples = try require(decodedSamples)
                guard format == .raw else { throw PDFUnsupported("image encoding") }
                guard CFDataGetLength(samples) == w * h * channels else { throw PDFUnsupported("image sample length") }
                // The default Decode maps each 8-bit component to itself.
                try withExtendedLifetime(samples) {
                    let bytes = try require(CFDataGetBytePtr(samples), "image samples")
                    if !has(d, "Decode"), channels == 3 {
                        try rgba.withUnsafeMutableBytes { ptr in
                            var input = vImage_Buffer(data: UnsafeMutableRawPointer(mutating: bytes),
                                height: vImagePixelCount(h), width: vImagePixelCount(w), rowBytes: w * 3)
                            var output = vImage_Buffer(data: ptr.baseAddress, height: input.height,
                                width: input.width, rowBytes: w * 4)
                            guard vImageConvert_RGB888toRGBA8888(&input, nil, 255, &output, false, 0) == kvImageNoError
                            else { throw PDFUnsupported("RGB expansion") }
                        }
                    } else if !has(d, "Decode") {
                        for i in 0..<(w * h) {
                            rgba[4 * i] = bytes[i]
                            rgba[4 * i + 1] = bytes[i]
                            rgba[4 * i + 2] = bytes[i]
                        }
                    } else {
                        for i in 0..<(w * h) {
                            for c in 0...2 {
                                let j = channels == 1 ? 0 : c
                                let x = Double(bytes[i * channels + j]) / 255
                                let y = ranges[2 * j] * (1 - x) + ranges[2 * j + 1] * x
                                rgba[4 * i + c] = UInt8((min(1, max(0, y)) * 255).rounded())
                            }
                        }
                    }
                }
            }
            if let coverage {
                try coverage.apply(to: &rgba, width: w, height: h, smooth: interpolate != 0)
            }
            if width != gridWidth || height != gridHeight {
                var reduced = [UInt8](repeating: 0, count: width * height * 4)
                try rgba.withUnsafeMutableBytes { src in
                    try reduced.withUnsafeMutableBytes { dst in
                        var input = vImage_Buffer(data: src.baseAddress, height: vImagePixelCount(gridHeight),
                                                  width: vImagePixelCount(gridWidth), rowBytes: gridWidth * 4)
                        var output = vImage_Buffer(data: dst.baseAddress, height: vImagePixelCount(height),
                                                   width: vImagePixelCount(width), rowBytes: width * 4)
                        guard vImageScale_ARGB8888(&input, &output, nil, vImage_Flags(kvImageHighQualityResampling)) == kvImageNoError
                        else { throw PDFUnsupported("image resampling") }
                    }
                }
                rgba = reduced
            }
            let id = try ImageID(scope: scope, key: String(images.count), revision: 0)
            images.append(
                try ImageResource(
                    id: id, width: width, height: height, rowBytes: width * 4, format: .premultipliedRGBA8, space: .sRGB, orientation: .up,
                    bytes: rgba))
            let t = CGAffineTransform(a: 1, b: 0, c: 0, d: -1, tx: 0, ty: 1).concatenating(state.ctm)
            if state.insideKnockout {
                if soft { softKnockoutImages.insert(id) }
                else if has(d, "Mask") { hardKnockoutImages.insert(id) }
            }
            try appendPaint(.image(id, try GraphicsCG.transform(t), interpolate == 0), opacity: color.components.w)
        default: throw PDFUnsupported("XObject subtype")
        }
        return nil
    }
}

extension Interpreter {
    /// Map a static normal appearance's transformed BBox into the annotation Rect.
    /// A page-level clip or color must not leak into the annotation layer.
    func appearances(_ annotations: List, _ geometry: PageGeometry, printing: Bool, defaults: Dict?,
                     displayZoom: CGFloat?, collectBounds: Bool, excluding: Int?) throws -> [Int: CGRect] {
        var bounds = [Int: CGRect]()
        previewingAppearance = !printing && displayZoom != nil
        defer { previewingAppearance = false }
        let viewport = displayZoom.map { (geometry, $0) }
        guard CGPDFArrayGetCount(annotations) <= 4096 else { throw PDFUnsupported("annotation count") }
        for i in 0..<CGPDFArrayGetCount(annotations) where i != excluding {
            var item: Dict?
            guard CGPDFArrayGetDictionary(annotations, i, &item), let item else { throw PDFUnsupported("annotation") }
            guard let appearance = try annotationAppearance(item, printing: printing, defaults: defaults,
                                                            layers: layers, viewport: viewport, footprint: { rect in
                if collectBounds { bounds[i] = rect.applying(geometry.userToPage) }
            }) else { continue }
            state = State()
            switch appearance {
            case .form(let stream, _, let transform):
                // Older library snapshots retained the weave metadata but
                // dropped both the uncolored Pattern space and its tile.
                if name(item, "SynomancerHatch") == "weave" {
                    var angle: CGFloat = 0
                    if !has(item, "SynomancerHatchRotation") ||
                        CGPDFDictionaryGetNumber(item, "SynomancerHatchRotation", &angle) && angle.isFinite {
                        state.weaveAngle = angle.truncatingRemainder(dividingBy: 360) * .pi / 180
                    }
                }
                state.ctm = transform.concatenating(geometry.userToPage)
                try object(stream, nil, 0)
            case .generated(let drawing, let transform):
                var t = transform.concatenating(geometry.userToPage)
                state.ctm = t
                state.fill = .solid(try SRGBA(0, 0, 0, drawing.fillAlpha))
                state.stroke = .solid(try SRGBA(0, 0, 0, drawing.alpha))
                commands.append(.save)
                commands.append(.clip(try GraphicsCG.path(CGPath(rect: drawing.rect, transform: &t)), .nonZero))
                try run(drawing.operations, nil, depth: 1)
                commands.append(.restore)
            }
        }
        return bounds
    }
}

enum AnnotationAppearance {
    case form(Stream, String?, CGAffineTransform)
    case generated(GeneratedAppearance, CGAffineTransform)
}

func annotationAppearance(_ item: Dict, printing: Bool, defaults: Dict?,
                          layers: PageLayers, viewport: (PageGeometry, CGFloat)? = nil,
                          footprint: (CGRect) -> Void = { _ in }) throws -> AnnotationAppearance? {
    let flags = has(item, "F") ? try integer(item, "F") : 0
    if printing {
        guard flags & 6 == 4 else { return nil }
    } else if flags & 0x22 != 0 { return nil }
    guard try layers.allows(item) else { return nil }
    if name(item, "Subtype") == "Popup", !has(item, "AP") { return nil }
    if name(item, "Subtype") == "Link", !has(item, "AP"), !has(item, "BS"), let border = list(item, "Border"),
        try number(border, 2) == 0
    {
        return nil
    }
    // A transparent link with an empty appearance dictionary is hit-only.
    // Do not suppress a supplied appearance or synthesize a border.
    if viewport != nil, name(item, "Subtype") == "Link",
       let ap = dict(item, "AP"), CGPDFDictionaryGetCount(ap) == 0,
       let color = list(item, "C"), CGPDFArrayGetCount(color) == 0 { return nil }
    guard flags & 0x100 == 0, flags & 0x18 == 0 || viewport != nil, !has(item, "BM") else {
        throw PDFUnsupported("annotation visibility or blending")
    }
    // Anchor the upper-left corner in PDF user space. NoZoom cancels
    // viewer magnification only. NoRotate also cancels page rotation.
    func adjustment(_ rect: CGRect) throws -> CGAffineTransform {
        guard flags & 0x18 != 0, let (geometry, zoom) = viewport else { return .identity }
        guard zoom.isFinite, zoom > 0, (1 / zoom).isFinite else { throw PDFUnsupported("annotation zoom") }
        let scale = flags & 8 == 0 ? 1 : 1 / zoom
        let origin = CGPoint(x: rect.minX, y: rect.maxY)
        if flags & 16 == 0 {
            return CGAffineTransform(translationX: origin.x, y: origin.y)
                .scaledBy(x: scale, y: scale).translatedBy(x: -origin.x, y: -origin.y)
        }
        let anchor = origin.applying(geometry.userToPage)
        return CGAffineTransform(translationX: anchor.x, y: anchor.y)
            .scaledBy(x: scale, y: -scale).translatedBy(x: -origin.x, y: -origin.y)
            .concatenating(geometry.userToPage.inverted())
    }
    if !has(item, "AP") {
        let drawing = try GeneratedAppearance(item, defaults: defaults)
        let adjusted = try adjustment(drawing.rect)
        footprint(drawing.rect.applying(adjusted))
        return .generated(drawing, adjusted)
    }
    // An explicit appearance carries its own opacity. CA is used only
    // when constructing the missing normal appearance.
    // Buttons often store one normal appearance per export state.
    // Never guess the selected state or execute a widget action.
    let ap = dict(item, "AP")
    var stateName: String?
    var selected = ap.flatMap { stream($0, "N") }
    if selected == nil, let ap, let states = dict(ap, "N"), let key = name(item, "AS") {
        selected = stream(states, key)
        stateName = key
    }
    guard let normal = selected, let d = CGPDFStreamGetDictionary(normal),
        name(d, "Subtype") == "Form"
    else { throw PDFUnsupported("annotation appearance") }
    guard try layers.allows(d) else { return nil }
    let values = try numbers(list(item, "Rect"), 4)
    let box = try numbers(list(d, "BBox"), 4)
    let rect = CGRect(x: values[0], y: values[1], width: values[2] - values[0], height: values[3] - values[1])
        .standardized
    let t = has(d, "Matrix") ? try matrix(numbers(list(d, "Matrix"), 6)) : .identity
    let mapped = CGRect(x: box[0], y: box[1], width: box[2] - box[0], height: box[3] - box[1]).applying(t)
    guard !rect.isEmpty, !mapped.isEmpty else { throw PDFUnsupported("appearance bounds") }
    let transform = CGAffineTransform(translationX: rect.minX, y: rect.minY)
        .scaledBy(x: rect.width / mapped.width, y: rect.height / mapped.height)
        .translatedBy(x: -mapped.minX, y: -mapped.minY)
    let adjusted = try adjustment(rect)
    footprint(rect.applying(adjusted))
    return .form(normal, stateName, transform.concatenating(adjusted))
}

extension Interpreter {
    func indexedImageSpace(_ space: List, intent: CGColorRenderingIntent) throws -> Operand {
        let (last, lookup) = try indexedLookup(space)
        var base: UnsafePointer<CChar>?
        if CGPDFArrayGetName(space, 1, &base), let base {
            return .array([.name("Indexed"), .name(String(cString: base)), .value(Double(last)), .bytes(lookup)])
        }
        var array: List?
        guard CGPDFArrayGetArray(space, 1, &array), let array else { throw PDFUnsupported("indexed base") }
        return try colorProfile(array).indexedPalette(last: last, bytes: lookup, intent: intent)
    }
}
