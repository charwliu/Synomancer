import Accelerate
import CoreGraphics
import Foundation
@_spi(PDFRendering) import GraphicsCore
import GraphicsCoreCG

extension Interpreter {
    /// Return the displayed clip bounds for a Form invocation.
    @discardableResult
    func object(_ s: Stream, _ resources: Dict?, _ depth: Int, key: String? = nil, window: CGRect? = nil,
                native: PDFObjectRef? = nil) throws -> CGRect? {
        let d = try require(CGPDFStreamGetDictionary(s))
        if has(d, "OC"), try !layerVisible(require(dict(d, "OC"))) { return nil }
        let subtype = name(d, "Subtype")
        if let native, native["Subtype"]?.name != subtype { throw PDFUnsupported("XObject subtype mismatch") }
        switch subtype {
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
            if has(d, "Matrix") {
                let values = try native?.coordinates("Matrix", count: 6) ?? numbers(list(d, "Matrix"), 6)
                state.ctm = try matrix(values).concatenating(state.ctm)
            }
            let b = try native?.coordinates("BBox", count: 4) ?? numbers(list(d, "BBox"), 4)
            let rect = CGRect(x: b[0], y: b[1], width: b[2] - b[0], height: b[3] - b[1])
            let ordinary = window != nil && !has(d, "Group")
            if ordinary, let window, !rect.isEmpty, !rect.applying(state.ctm).intersects(window) {
                // Form BBox is a mandatory clip. Reject before reading its stream.
                omittedFormCount += 1
                omittedImageTiles = nil
                return rect.applying(state.ctm)
            }
            var t = state.ctm
            commands.append(.save)
            let local = dict(d, "Resources") ?? resources
            let grouped = try beginTransparency(d, resources: local, pageGroup: false)
            commands.append(.clip(try GraphicsCG.path(CGPath(rect: rect, transform: &t)), .nonZero))
            // A local resource dictionary replaces the enclosing scope in full.
            let scope = has(d, "Resources") ? native?["Resources"] : (resources == nil ? nil : nativeResources)
            try run(native?.decodedResource() ?? decoded(s), local, depth: depth + 1, formStream: s,
                    windowed: ordinary, nativeResources: scope)
            try endTransparency(grouped)
            commands.append(.restore)
            return rect.applying(t)
        case "Image":
            if reading { return nil }
            var w = try integer(d, "Width")
            var h = try integer(d, "Height")
            var mask: CGPDFBoolean = 0
            if has(d, "ImageMask") {
                guard CGPDFDictionaryGetBoolean(d, "ImageMask", &mask) else { throw PDFUnsupported("ImageMask flag") }
            }
            if mask != 0 {
                // Some producers retain DeviceGray on a one-bit stencil. Its
                // samples still select coverage, never the paint color.
                guard !has(d, "ColorSpace") || name(d, "ColorSpace") == "DeviceGray",
                      !has(d, "Mask"), !has(d, "SMask"),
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
            let jpx = PDFJPX.applies(to: d)
            let bits = try jpx ? 8 : integer(d, "BitsPerComponent")
            guard w > 0, h > 0, w <= (64 << 20) / h, w < 65536, h < 65536, w <= ((256 << 20) - sourcePixels) / h,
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
            let embeddedColor = jpx && !has(d, "ColorSpace")
            switch name(d, "ColorSpace") {
            case nil where embeddedColor: channels = 3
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
            let decode = try !jpx && has(d, "Decode") ? numbers(list(d, "Decode"), channels * 2) : nil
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
            if imageQuality == .none { interpolate = 0 }
            // Keep native samples for semantic programs and zoomed views.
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
            // Large lossless illustrations can exceed the entire RGBA scene
            // budget. Select source samples before ICC or palette expansion.
            // Semantic exports must retain the original grid.
            let sourceCount = w * h
            // For aligned nearest images each output pixel has a unique source
            // lookup, including reflected placements. Do not change the grid of
            // soft masks, source-space keys, interpolated or rotated images.
            let filter = name(d, "Filter")
            var exact = false
            if let scale, imageSource != nil, depth == 0, key != nil, bits == 8,
               sourceCount >= 512 * 512, max(w, h) <= 16384, interpolate == 0,
               filter == "FlateDecode" || filter == "DCTDecode",
               !has(d, "Mask"), !has(d, "SMask"), profile == nil, indexed == nil, tint == nil,
               channels == 1 || channels == 3 {
                let t = state.ctm
                let dx = abs(t.a * scale.width), dy = abs(t.d * scale.height)
                if t.b == 0, t.c == 0, Int(exactly: t.tx * scale.width) != nil,
                   Int(exactly: t.ty * scale.height) != nil,
                   let cols = Int(exactly: dx), let rows = Int(exactly: dy),
                   cols > 0, rows > 0, cols <= 65535, rows <= 65535,
                   min(cols, w) * min(rows, h) <= min(sourceCount / 2, 16 << 20) {
                    width = min(cols, w)
                    height = min(rows, h)
                    exact = true
                }
            }
            let compact = sourceCount > 16 << 20 && !exact
            if compact {
                guard let scale, bits == 8, channels <= 3, interpolate == 0,
                      name(d, "Filter") == "FlateDecode", !has(d, "Mask"), !has(d, "SMask") else {
                    throw PDFUnsupported("oversized image")
                }
                let t = state.ctm
                let dx = hypot(t.a * scale.width, t.b * scale.height)
                let dy = hypot(t.c * scale.width, t.d * scale.height)
                guard dx.isFinite, dy.isFinite else { throw PDFUnsupported("image scale") }
                let factor = min(1, sqrt(Double((64 << 20) - imageBytes) / Double(sourceCount * 4)))
                width = Int(min(floor(Double(w) * factor), max(1, ceil(3 * dx))))
                height = Int(min(floor(Double(h) * factor), max(1, ceil(3 * dy))))
                guard width > 0, height > 0 else { throw PDFUnsupported("oversized image budget") }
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
            let gridWidth = compact || exact ? width : max(w, coverage?.width ?? 0)
            let gridHeight = compact || exact ? height : max(h, coverage?.height ?? 0)
            guard gridWidth <= (16 << 20) / gridHeight else { throw PDFUnsupported("combined mask dimensions") }
            if width == w && height == h { width = gridWidth; height = gridHeight }
            if let coverage { sourcePixels += coverage.width * coverage.height }
            guard width * height * 4 <= (64 << 20) - imageBytes else { throw PDFUnsupported("image budget") }
            sourcePixels += w * h
            var format = CGPDFDataFormat.raw
            var direct: Data?
            if depth == 0, let key, bits == 8, sourceCount >= 256 * 256 {
                direct = try imageSource?.samples(page, key: key, info: d, width: w, height: h, channels: channels,
                                                  output: compact || exact ? (width, height) : (w, h), lowerTies: exact)
            }
            var decodedSamples = direct.map { $0 as CFData } ?? CGPDFStreamCopyData(s, &format)
            if direct != nil, compact || exact {
                w = width
                h = height
            } else if compact || (exact && format == .raw) {
                guard format == .raw, let raw = decodedSamples, CFDataGetLength(raw) == sourceCount * channels,
                      let base = CFDataGetBytePtr(raw) else { throw PDFUnsupported("large image samples") }
                var selected = Data(count: width * height * channels)
                try withExtendedLifetime(raw) {
                    try selected.withUnsafeMutableBytes { (buffer: UnsafeMutableRawBufferPointer) in
                        let bias = exact ? 1 : 0
                        let offsets = (0..<width).map { (((2 * $0 + 1) * w - bias) / (2 * width)) * channels }
                        for row in 0..<height {
                            if row.isMultiple(of: 128) { try Task.checkCancellation() }
                            let y = ((2 * row + 1) * h - bias) / (2 * height)
                            let src = base.advanced(by: y * w * channels)
                            var dst = row * width * channels
                            for offset in offsets {
                                for c in 0..<channels { buffer[dst + c] = src[offset + c] }
                                dst += channels
                            }
                        }
                    }
                }
                decodedSamples = selected as CFData
                w = width
                h = height
            }
            if jpx {
                // JPX carries its own precision. OpenJPEG normalizes to eight bits.
                guard indexed == nil, tint == nil, colorKey == nil,
                      coverage?.sourceMatte == nil, profile?.limits == nil, let compressed = decodedSamples
                else { throw PDFUnsupported("JPEG 2000 color or mask") }
                decodedSamples = try PDFJPX.samples(compressed as Data, format: format, dictionary: d,
                                                   width: w, height: h, components: embeddedColor ? nil : channels) as CFData
                format = .raw
            }
            // Decode DCT once, then apply the same PDF color and mask rules as raw samples.
            if format == .jpegEncoded {
                guard bits == 8, indexed == nil else { throw PDFUnsupported("JPEG image components") }
                let data = try require(decodedSamples) as Data
                var params = dict(d, "DecodeParms")
                if let entries = list(d, "DecodeParms"), let filters = list(d, "Filter") {
                    let count = CGPDFArrayGetCount(filters)
                    guard count > 0, CGPDFArrayGetCount(entries) == count else {
                        throw PDFUnsupported("JPEG filter parameters")
                    }
                    CGPDFArrayGetDictionary(entries, count - 1, &params)
                }
                let transform = try params.flatMap { try has($0, "ColorTransform") ? integer($0, "ColorTransform") : nil }
                let decoded = data.withUnsafeBytes {
                    ImageDecoder.jpegSamples($0, width: w, height: h, components: channels, transform: transform,
                                             target: exact ? (width, height) : (w, h))
                }
                try Task.checkCancellation()
                decodedSamples = try require(decoded, "image JPEG").samples as CFData
                if exact { w = width; h = height }
                format = .raw
            }
            imageBytes += width * height * 4
            let expand = profile == nil && (bits != 8 || channels == 4 || indexed != nil || tint != nil || colorKey != nil)
            var rgba = expand ? [] : [UInt8](repeating: 255, count: w * h * 4)
            if expand {
                let samples = try require(decodedSamples)
                let space: Operand = try tint != nil ? .name("DeviceGray") : indexed ?? .name(require(name(d, "ColorSpace")))
                let raster = try PDFDeviceRaster(width: w, bits: bits, space: space, decode: decode, resources: nil)
                guard format == .raw else { throw PDFUnsupported("device image encoding") }
                let ink = samples as Data
                let intent = name(d, "Intent").map(renderingIntent) ?? state.intent
                rgba = try raster.expand(ink, width: w, height: h, intent: intent, colorKey: colorKey, tint: tint)
            } else if let profile {
                guard format == .raw else { throw PDFUnsupported("ICC image encoding") }
                var bytes = try require(decodedSamples) as Data
                let intent = name(d, "Intent").map(renderingIntent) ?? state.intent
                let remap = profile.limits != nil || decode != nil || bits != 8 || coverage?.sourceMatte != nil
                var keyed: (PDFDeviceRaster, Data, [ClosedRange<Int>])?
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
                try PDFDeviceRaster.convertToSRGB(image, intent: intent, into: &rgba)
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
                    if decode == nil, channels == 3 {
                        try rgba.withUnsafeMutableBytes { ptr in
                            var input = vImage_Buffer(data: UnsafeMutableRawPointer(mutating: bytes),
                                height: vImagePixelCount(h), width: vImagePixelCount(w), rowBytes: w * 3)
                            var output = vImage_Buffer(data: ptr.baseAddress, height: input.height,
                                width: input.width, rowBytes: w * 4)
                            guard vImageConvert_RGB888toRGBA8888(&input, nil, 255, &output, false, 0) == kvImageNoError
                            else { throw PDFUnsupported("RGB expansion") }
                        }
                    } else if decode == nil {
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
                        let flags = imageQuality == .low ? kvImageNoFlags : kvImageHighQualityResampling
                        guard vImageScale_ARGB8888(&input, &output, nil, vImage_Flags(flags)) == kvImageNoError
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
                     displayZoom: CGFloat?, collectBounds: Bool, pressed: Set<Int> = [], prefix: Int? = nil,
                     excluding: Int?, only: Int?, explicitDraw: Bool) throws -> [Int: CGRect] {
        var bounds = [Int: CGRect]()
        previewingAppearance = !printing && displayZoom != nil
        defer { previewingAppearance = false }
        let viewport = displayZoom.map { (geometry, $0) }
        guard CGPDFArrayGetCount(annotations) <= 4096 else { throw PDFUnsupported("annotation count") }
        let count = CGPDFArrayGetCount(annotations)
        if let prefix, !(0...count).contains(prefix) { throw PDFUnsupported("annotation prefix") }
        let records = nativePage?.dictionary["Annots"]
        if let records, records.value.array?.count != count { throw PDFUnsupported("annotation count mismatch") }
        for i in 0..<(prefix ?? count) where i != excluding && (only == nil || only == i) {
            var item: Dict?
            guard CGPDFArrayGetDictionary(annotations, i, &item), let item else { throw PDFUnsupported("annotation") }
            let record = records?[i]
            let mode = pressed.contains(i) && !printing ? (record?["H"]?.name ?? name(item, "H")) : nil
            let highlighted = pressed.contains(i) && !printing && mode != "N"
            let invert = mode == "I" || mode == "O"
            let down = highlighted && !invert ? annotationStream(item, key: "D", native: record) : nil
            let appearance = try annotationAppearance(item, printing: printing, defaults: defaults,
                                                     layers: layers, viewport: viewport, down: down, native: record,
                                                     explicitDraw: explicitDraw, footprint: { rect in
                if collectBounds { bounds[i] = rect.applying(geometry.userToPage) }
            })
            var feedback: PageCommand?
            if highlighted, down == nil, try layers.allows(item),
               try !has(item, "F") || integer(item, "F") & (explicitDraw ? 3 : 35) == 0 {
                let values = try numbers(list(item, "Rect"), 4)
                let rect = CGRect(x: values[0], y: values[1], width: values[2] - values[0], height: values[3] - values[1])
                let shape = CGMutablePath()
                shape.addRect(rect.standardized, transform: geometry.userToPage)
                if mode == "O" {
                    let inner = rect.standardized.insetBy(dx: 1, dy: 1)
                    if !inner.isEmpty { shape.addRect(inner, transform: geometry.userToPage) }
                }
                let color = try invert ? SRGBA(1, 1, 1, 1) : SRGBA(0.15, 0.35, 0.8, 0.25)
                feedback = try .path(GraphicsCG.path(shape), Paint(fill: .solid(color), rule: .evenOdd))
            }
            defer {
                if let feedback {
                    if invert { commands.append(.beginTransparency(1, .difference)) }
                    commands.append(feedback)
                    if invert { commands.append(.endTransparency) }
                }
            }
            guard let appearance else { continue }
            let firstCommand = commands.count
            state = State()
            switch appearance {
            case .form(let stream, let stateName, let transform):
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
                try object(stream, nil, 0, native: record?.appearance(down: down != nil, state: stateName))
            case .generated(let drawing, let transform):
                var t = transform.concatenating(geometry.userToPage)
                state.ctm = t
                state.fill = .solid(try SRGBA(0, 0, 0, drawing.fillAlpha))
                state.stroke = .solid(try SRGBA(0, 0, 0, drawing.alpha))
                commands.append(.save)
                commands.append(.clip(try GraphicsCG.path(CGPath(rect: drawing.rect, transform: &t)), .nonZero))
                try run(drawing.operations, nil, depth: 1, generated: true)
                commands.append(.restore)
            }
            if previewingAppearance, name(item, "Subtype") == "Highlight",
               let points = list(item, "QuadPoints") {
                joinHighlightRects(from: firstCommand, coordinateCount: CGPDFArrayGetCount(points))
            }
        }
        return bounds
    }
}

enum AnnotationAppearance {
    case form(Stream, String?, CGAffineTransform)
    case generated(GeneratedAppearance, CGAffineTransform)
}

func normalAnnotationStream(_ item: Dict) -> (stream: Stream, state: String?)? {
    annotationStream(item, key: "N")
}

private func annotationStream(_ item: Dict, key entry: String, native: PDFObjectRef? = nil) -> (stream: Stream, state: String?)? {
    guard let ap = dict(item, "AP") else { return nil }
    if let normal = stream(ap, entry) { return (normal, nil) }
    guard let states = dict(ap, entry), let key = native?["AS"]?.name ?? name(item, "AS"),
          let normal = stream(states, key) else { return nil }
    return (normal, key)
}

extension PDFObjectRef {
    func appearance(down: Bool, state: String?) throws -> PDFObjectRef {
        let entry = try require(self["AP"]?[down ? "D" : "N"], "appearance entry")
        let form: PDFObjectRef
        if let state {
            guard self["AS"]?.name == state else { throw PDFUnsupported("appearance state") }
            form = try require(entry[state], "appearance state stream")
        } else {
            form = entry
        }
        guard form.reference != nil, form["Subtype"]?.name == "Form" else { throw PDFUnsupported("appearance Form") }
        return form
    }
}

func annotationAppearance(_ item: Dict, printing: Bool, defaults: Dict?,
                          layers: PageLayers, viewport: (PageGeometry, CGFloat)? = nil,
                          down: (stream: Stream, state: String?)? = nil, native: PDFObjectRef? = nil,
                          explicitDraw: Bool = false,
                          footprint: (CGRect) -> Void = { _ in }) throws -> AnnotationAppearance? {
    let flags = try native?["F"]?.integer ?? (has(item, "F") ? integer(item, "F") : 0)
    if printing {
        guard flags & 6 == 4 else { return nil }
    } else if flags & (explicitDraw ? 3 : 0x22) != 0 { return nil }
    guard try layers.allows(item) else { return nil }
    if name(item, "Subtype") == "Popup", !has(item, "AP") { return nil }
    // A zero-width border is hit-only, including tab links with empty
    // rectangles. A border style dictionary overrides the legacy array.
    if name(item, "Subtype") == "Link", !has(item, "AP") {
        if let style = dict(item, "BS") {
            var width: CGFloat = 0
            if CGPDFDictionaryGetNumber(style, "W", &width), width == 0 { return nil }
        } else if !has(item, "BS"), let border = list(item, "Border"), try number(border, 2) == 0 {
            return nil
        }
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
    guard let (normal, stateName) = down ?? annotationStream(item, key: "N", native: native), let d = CGPDFStreamGetDictionary(normal),
        name(d, "Subtype") == "Form"
    else { throw PDFUnsupported("annotation appearance") }
    guard try layers.allows(d) else { return nil }
    let form = try native?.appearance(down: down != nil, state: stateName)
    let values = try native?.coordinates("Rect", count: 4) ?? numbers(list(item, "Rect"), 4)
    let box = try form?.coordinates("BBox", count: 4) ?? numbers(list(d, "BBox"), 4)
    let rect = CGRect(x: values[0], y: values[1], width: values[2] - values[0], height: values[3] - values[1])
        .standardized
    let t = has(d, "Matrix") ? try matrix(form?.coordinates("Matrix", count: 6) ?? numbers(list(d, "Matrix"), 6)) : .identity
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
