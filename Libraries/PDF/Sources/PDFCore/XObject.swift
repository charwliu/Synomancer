import Accelerate
import Foundation
@_spi(Rendering) @_spi(PDFRendering) import GraphicsCore

extension Interpreter {
    /// Return the displayed clip bounds for a Form invocation.
    @discardableResult
    func object(_ s: ResourceStream, _ resources: ResourceDict?, _ depth: Int, key: String? = nil, window: Rect2D? = nil) throws -> Rect2D? {
        let d = try require(resourceDictionary(s))
        if has(d, "OC"), try !layerVisible(require(dict(d, "OC"))) { return nil }
        let subtype = name(d, "Subtype")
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
                let values = try numbers(list(d, "Matrix"), 6)
                state.ctm = try matrix(values).concatenating(state.ctm)
            }
            let b = try numbers(list(d, "BBox"), 4)
            let rect = Rect2D(x: b[0], y: b[1], width: b[2] - b[0], height: b[3] - b[1])
            let ordinary = window != nil && !has(d, "Group")
            if ordinary, let window, !rect.isEmpty, !rect.applying(state.ctm).intersects(window) {
                // Form BBox is a mandatory clip. Reject before reading its stream.
                omittedFormCount += 1
                omittedImageTiles = nil
                return rect.applying(state.ctm)
            }
            let t = state.ctm
            commands.append(.save)
            let local = dict(d, "Resources") ?? resources
            let grouped = try beginTransparency(d, resources: local, pageGroup: false)
            commands.append(.clip(try PDFContour(rect: rect).transformed(t).elements, .nonZero))
            // A local resource dictionary replaces the enclosing scope in full.
            try run(decoded(s), local, depth: depth + 1, formStream: s,
                    windowed: ordinary)
            try endTransparency(grouped)
            commands.append(.restore)
            return rect.applying(t)
        case "Image":
            if reading { return nil }
            var w = try integer(d, "Width")
            var h = try integer(d, "Height")
            var mask = false
            if has(d, "ImageMask") {
                guard resourceBoolean(d, "ImageMask", &mask) else { throw PDFUnsupported("ImageMask flag") }
            }
            if mask {
                // Some producers retain DeviceGray on a one-bit stencil. Its
                // samples still select coverage, never the paint color.
                guard !has(d, "ColorSpace") || name(d, "ColorSpace") == "DeviceGray",
                      !has(d, "Mask"), !has(d, "SMask"),
                      try !has(d, "BitsPerComponent") || integer(d, "BitsPerComponent") == 1 else {
                    throw PDFUnsupported("invalid image stencil")
                }
                let decode = try has(d, "Decode") ? numbers(list(d, "Decode"), 2) : [0, 1]
                var interpolate = false
                resourceBoolean(d, "Interpolate", &interpolate)
                let length = try reserveStencil(w, h)
                let samples: Data
                if let cached = maskSamples[s] {
                    samples = cached
                } else {
                    var format = ImagePayloadFormat.raw
                    samples = try s.imagePayload(format: &format)
                    guard format == .raw else { throw PDFUnsupported("stencil encoding") }
                    guard samples.count == length else { throw PDFUnsupported("image stencil size") }
                    maskSamples[s] = samples
                }
                try stencil(width: w, height: h, samples: samples, decode: decode, smooth: interpolate)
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
            let intent = name(d, "Intent").map(renderingIntent) ?? state.intent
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
                var tag: String?
                guard let space = list(d, "ColorSpace"), resourceName(space, 0, &tag), let tag else {
                    throw PDFUnsupported("image color space")
                }
                switch tag {
                case "Separation", "DeviceN":
                    tint = try singleInkTint(space)
                    channels = 1
                case "Indexed":
                    indexed = try indexedImageSpace(space, intent: intent)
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
            var interpolate = false
            resourceBoolean(d, "Interpolate", &interpolate)
            if imageQuality == .none { interpolate = false }
            let soft = has(d, "SMask")
            let budgetMaskedPreview = (soft || maskDepth > 0) && state.withinCMYKGroup && isScreenRender
            // Fit large masked images to the screen before reserving scene
            // bytes. Resample color and coverage together after conversion.
            var width = w, height = h
            if let scale, interpolate || budgetMaskedPreview, w * h >= 512 * 512 {
                let t = state.ctm
                let dx = hypot(t.a * scale.width, t.b * scale.height)
                let dy = hypot(t.c * scale.width, t.d * scale.height)
                if dx > 0, dy > 0, dx * 1.5 < Double(w), dy * 1.5 < Double(h) {
                    width = Int(ceil(dx * 1.5))
                    height = Int(ceil(dy * 1.5))
                }
                // Several full-page masked rasters can be used in a single
                // CMYK group. Cap their screen textures independently of zoom.
                if budgetMaskedPreview, width * height > imageBudget.maskedPreviewPixels {
                    let factor = sqrt(Double(imageBudget.maskedPreviewPixels) / Double(width * height))
                    width = max(1, Int(Double(width) * factor))
                    height = max(1, Int(Double(height) * factor))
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
               sourceCount >= 512 * 512, max(w, h) <= 16384, !interpolate,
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
                guard let scale, bits == 8, channels <= 3, !interpolate,
                      name(d, "Filter") == "FlateDecode", !has(d, "Mask"), !has(d, "SMask") else {
                    throw PDFUnsupported("oversized image")
                }
                let t = state.ctm
                let dx = hypot(t.a * scale.width, t.b * scale.height)
                let dy = hypot(t.c * scale.width, t.d * scale.height)
                guard dx.isFinite, dy.isFinite else { throw PDFUnsupported("image scale") }
                let factor = min(1, sqrt(Double(remainingImageBytes) / Double(sourceCount * 4)))
                width = Int(min(floor(Double(w) * factor), max(1, ceil(3 * dx))))
                height = Int(min(floor(Double(h) * factor), max(1, ceil(3 * dy))))
                guard width > 0, height > 0 else { throw PDFUnsupported("oversized image budget") }
            }
            let cacheKey: PageImageSource.LayerKey?
            if isScreenRender, soft, channels == 4, !compact, sourceCount >= 512 * 512 {
                cacheKey = imageSource?.layerKey(s, intent: intent.rawValue, interpolate: interpolate)
            } else {
                cacheKey = nil
            }
            if let cacheKey, let layer = PageImageSource.cachedLayer(cacheKey) {
                // The cached grid includes the mask's original extent. Apply
                // the current viewport sizing and the usual page budgets.
                if width == w && height == h { width = layer.width; height = layer.height }
                guard layer.sourcePixels <= (256 << 20) - sourcePixels,
                      width * height * 4 <= remainingImageBytes else { throw PDFUnsupported("image budget") }
                sourcePixels += layer.sourcePixels
                imageBytes += width * height * 4
                try appendRaster(layer.rgba, grid: (layer.width, layer.height), size: (width, height),
                                 fields: d, interpolate: interpolate, opacity: color.components.w)
                return nil
            }
            // SMask takes precedence over both explicit and color-key masks.
            let maskStream = try soft ? require(stream(d, "SMask"), "image soft mask") : stream(d, "Mask")
            if soft, channels == 4, profile == nil, let maskStream,
               let info = resourceDictionary(maskStream), has(info, "Matte") {
                profile = .deviceCMYK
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
            guard width * height * 4 <= remainingImageBytes else { throw PDFUnsupported("image budget") }
            sourcePixels += w * h
            var format = ImagePayloadFormat.raw
            var direct: Data?
            if bits == 8, sourceCount >= 256 * 256 {
                direct = try s.flateSamples(width: w, height: h, channels: channels,
                                            output: compact || exact ? (width, height) : (w, h), lowerTies: exact)
            }
            var decodedSamples: CFData? = try (direct ?? s.imagePayload(format: &format)) as CFData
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
                    let count = resourceCount(filters)
                    guard count > 0, resourceCount(entries) == count else {
                        throw PDFUnsupported("JPEG filter parameters")
                    }
                    resourceDictionary(entries, count - 1, &params)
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
            var rgba = expand || profile != nil ? [] : [UInt8](repeating: 255, count: w * h * 4)
            var needsCoverage = coverage != nil
            if expand {
                let samples = try require(decodedSamples)
                let space: Operand = try tint != nil ? .name("DeviceGray") : indexed ?? .name(require(name(d, "ColorSpace")))
                let raster = try PDFDeviceRaster(width: w, bits: bits, space: space, decode: decode, resources: nil)
                guard format == .raw else { throw PDFUnsupported("device image encoding") }
                let ink = samples as Data
                if raster.isPackedCMYK, colorKey == nil, let coverage,
                   let composed = try coverage.composePackedCMYK(ink, width: w, height: h, intent: intent) {
                    rgba = composed
                    needsCoverage = false
                } else {
                    rgba = try raster.expand(ink, width: w, height: h, intent: intent, colorKey: colorKey, tint: tint)
                }
            } else if let profile {
                guard format == .raw else { throw PDFUnsupported("ICC image encoding") }
                var bytes = try require(decodedSamples) as Data
                let remap = profile.limits != nil || decode != nil || bits != 8 || coverage?.sourceMatte != nil
                var keyed: (PDFDeviceRaster, Data, [ClosedRange<Int>])?
                let space = profile.deviceName
                let raster = try PDFDeviceRaster(width: w, bits: bits, space: .name(space), decode: ranges, resources: nil)
                guard bytes.count == raster.rowBytes * h else { throw PDFUnsupported("ICC sample length") }
                if let colorKey { keyed = (raster, bytes, colorKey) }
                if remap {
                    bytes = try raster.profileSamples(bytes, width: w, height: h, profile: profile, coverage: coverage)
                }
                rgba = try profile.rgba(bytes, intent: intent)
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
            if needsCoverage, let coverage {
                try coverage.apply(to: &rgba, width: w, height: h, smooth: interpolate)
            }
            try appendRaster(rgba, grid: (gridWidth, gridHeight), size: (width, height),
                             fields: d, interpolate: interpolate, opacity: color.components.w)
            if let cacheKey, let coverage {
                try Task.checkCancellation()
                PageImageSource.cache(.init(width: gridWidth, height: gridHeight,
                    sourcePixels: sourceCount + coverage.width * coverage.height, rgba: rgba), for: cacheKey)
            }
        default: throw PDFUnsupported("XObject subtype")
        }
        return nil
    }

    private func appendRaster(_ rgba: [UInt8], grid: (width: Int, height: Int), size: (width: Int, height: Int),
                              fields: ResourceDict, interpolate: Bool, opacity: Double) throws {
        let pixels: [UInt8]
        if grid == size {
            pixels = rgba
        } else {
            var reduced = [UInt8](repeating: 0, count: size.width * size.height * 4)
            try rgba.withUnsafeBytes { src in
                try reduced.withUnsafeMutableBytes { dst in
                    var input = vImage_Buffer(data: UnsafeMutableRawPointer(mutating: src.baseAddress),
                                              height: vImagePixelCount(grid.height), width: vImagePixelCount(grid.width),
                                              rowBytes: grid.width * 4)
                    var output = vImage_Buffer(data: dst.baseAddress, height: vImagePixelCount(size.height),
                                               width: vImagePixelCount(size.width), rowBytes: size.width * 4)
                    let flags = imageQuality == .low ? kvImageNoFlags : kvImageHighQualityResampling
                    guard vImageScale_ARGB8888(&input, &output, nil, vImage_Flags(flags)) == kvImageNoError
                    else { throw PDFUnsupported("image resampling") }
                }
            }
            pixels = reduced
        }
        let id = try ImageID(scope: scope, key: String(images.count), revision: 0)
        images.append(try ImageResource(id: id, width: size.width, height: size.height, rowBytes: size.width * 4,
            format: .premultipliedRGBA8, space: .sRGB, orientation: .up, bytes: pixels))
        let t = Affine2D(a: 1, b: 0, c: 0, d: -1, tx: 0, ty: 1).concatenating(state.ctm)
        if state.insideKnockout {
            if has(fields, "SMask") { softKnockoutImages.insert(id) }
            else if has(fields, "Mask") { hardKnockoutImages.insert(id) }
        }
        try appendPaint(.image(id, try Geometry64.checked(t), !interpolate), opacity: opacity)
    }
}

extension Interpreter {
    /// Map a static normal appearance's transformed BBox into the annotation Rect.
    /// A page-level clip or color must not leak into the annotation layer.
    func appearances(_ annotations: ResourceList, _ geometry: PageGeometry, printing: Bool, defaults: ResourceDict?,
                     displayZoom: Double?, collectBounds: Bool, pressed: Set<Int> = [], prefix: Int? = nil,
                     excluding: Int?, only: Int?, explicitDraw: Bool) throws -> [Int: Rect2D] {
        var bounds = [Int: Rect2D]()
        previewingAppearance = !printing && displayZoom != nil
        defer { previewingAppearance = false }
        let viewport = displayZoom.map { (geometry, $0) }
        guard resourceCount(annotations) <= 4096 else { throw PDFUnsupported("annotation count") }
        let count = resourceCount(annotations)
        if let prefix, !(0...count).contains(prefix) { throw PDFUnsupported("annotation prefix") }
        for i in 0..<(prefix ?? count) where i != excluding && (only == nil || only == i) {
            var item: ResourceDict?
            guard resourceDictionary(annotations, i, &item), let item else { throw PDFUnsupported("annotation") }
            let mode = pressed.contains(i) && !printing ? name(item, "H") : nil
            let highlighted = pressed.contains(i) && !printing && mode != "N"
            let invert = mode == "I" || mode == "O"
            let down = highlighted && !invert ? annotationStream(item, key: "D") : nil
            let appearance: AnnotationAppearance?
            do {
                appearance = try annotationAppearance(item, printing: printing, defaults: defaults,
                                                      layers: layers, viewport: viewport, down: down,
                                                      explicitDraw: explicitDraw, footprint: { rect in
                    if collectBounds { bounds[i] = rect.applying(geometry.pageTransform) }
                })
            } catch is PDFUnsupported where previewingAppearance && only == nil && !explicitDraw {
                // A malformed annotation has not emitted any drawing commands.
                // Keep the page body and the other annotations in this frame.
                continue
            }
            var feedback: PageCommand?
            if highlighted, down == nil, try layers.allows(item),
               try !has(item, "F") || integer(item, "F") & (explicitDraw ? 3 : 35) == 0 {
                let values = try numbers(list(item, "Rect"), 4)
                let rect = Rect2D(x: values[0], y: values[1], width: values[2] - values[0], height: values[3] - values[1])
                let shape = PDFContour()
                shape.addRect(rect.standardized)
                if mode == "O" {
                    let inner = rect.standardized.insetBy(dx: 1, dy: 1)
                    if !inner.isEmpty { shape.addRect(inner) }
                }
                let color = try invert ? SRGBA(1, 1, 1, 1) : SRGBA(0.15, 0.35, 0.8, 0.25)
                feedback = try .path(shape.transformed(geometry.pageTransform).elements, Paint(fill: .solid(color), rule: .evenOdd))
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
            case .form(let stream, _, let transform):
                // Older library snapshots retained the weave metadata but
                // dropped both the uncolored Pattern space and its tile.
                if name(item, "SynomancerHatch") == "weave" {
                    var angle: Double = 0
                    if !has(item, "SynomancerHatchRotation") ||
                        resourceNumber(item, "SynomancerHatchRotation", &angle) && angle.isFinite {
                        state.weaveAngle = angle.truncatingRemainder(dividingBy: 360) * .pi / 180
                    }
                }
                state.ctm = transform.concatenating(geometry.pageTransform)
                try object(stream, nil, 0)
            case .generated(let drawing, let transform):
                let t = transform.concatenating(geometry.pageTransform)
                state.ctm = t
                state.fill = .solid(try SRGBA(0, 0, 0, drawing.fillAlpha))
                state.stroke = .solid(try SRGBA(0, 0, 0, drawing.alpha))
                commands.append(.save)
                commands.append(.clip(try PDFContour(rect: drawing.rect).transformed(t).elements, .nonZero))
                try run(drawing.operations, nil, depth: 1, generated: true)
                commands.append(.restore)
            }
            if previewingAppearance, name(item, "Subtype") == "Highlight",
               let points = list(item, "QuadPoints") {
                joinHighlightRects(from: firstCommand, coordinateCount: resourceCount(points))
            }
        }
        return bounds
    }
}

enum AnnotationAppearance {
    case form(ResourceStream, String?, Affine2D)
    case generated(GeneratedAppearance, Affine2D)
}

func annotationStream(_ item: ResourceDict, key entry: String) -> (stream: ResourceStream, state: String?)? {
    guard let ap = dict(item, "AP") else { return nil }
    if let normal = stream(ap, entry) { return (normal, nil) }
    guard let states = dict(ap, entry), let key = name(item, "AS"),
          let normal = stream(states, key) else { return nil }
    return (normal, key)
}

func annotationAppearance(_ item: ResourceDict, printing: Bool, defaults: ResourceDict?,
                          layers: PageLayers, viewport: (PageGeometry, Double)? = nil,
                          down: (stream: ResourceStream, state: String?)? = nil,
                          explicitDraw: Bool = false,
                          footprint: (Rect2D) -> Void = { _ in }) throws -> AnnotationAppearance? {
    let flags = has(item, "F") ? try integer(item, "F") : 0
    if printing {
        guard flags & 6 == 4 else { return nil }
    } else if flags & (explicitDraw ? 3 : 0x22) != 0 { return nil }
    guard try layers.allows(item) else { return nil }
    if name(item, "Subtype") == "Popup", !has(item, "AP") { return nil }
    // A zero-width border is hit-only, including tab links with empty
    // rectangles. A border style dictionary overrides the legacy array.
    if name(item, "Subtype") == "Link", !has(item, "AP") {
        if let style = dict(item, "BS") {
            var width: Double = 0
            if resourceNumber(style, "W", &width), width == 0 { return nil }
        } else if !has(item, "BS"), let border = list(item, "Border"), try number(border, 2) == 0 {
            return nil
        }
    }
    // A transparent link with an empty appearance dictionary is hit-only.
    // Do not suppress a supplied appearance or synthesize a border.
    if name(item, "Subtype") == "Link",
       let ap = dict(item, "AP"), resourceCount(ap) == 0,
       let color = list(item, "C"), resourceCount(color) == 0 { return nil }
    guard flags & 0x100 == 0, flags & 0x18 == 0 || viewport != nil, !has(item, "BM") else {
        throw PDFUnsupported("annotation visibility or blending")
    }
    // Anchor the upper-left corner in PDF user space. NoZoom cancels
    // viewer magnification only. NoRotate also cancels page rotation.
    func adjustment(_ rect: Rect2D) throws -> Affine2D {
        guard flags & 0x18 != 0, let (geometry, zoom) = viewport else { return .identity }
        guard zoom.isFinite, zoom > 0, (1 / zoom).isFinite else { throw PDFUnsupported("annotation zoom") }
        let scale = flags & 8 == 0 ? 1 : 1 / zoom
        let origin = Point2D(x: rect.minX, y: rect.maxY)
        if flags & 16 == 0 {
            return Affine2D(translationX: origin.x, y: origin.y)
                .scaledBy(x: scale, y: scale).translatedBy(x: -origin.x, y: -origin.y)
        }
        let anchor = origin.applying(geometry.pageTransform)
        return Affine2D(translationX: anchor.x, y: anchor.y)
            .scaledBy(x: scale, y: -scale).translatedBy(x: -origin.x, y: -origin.y)
            .concatenating(geometry.pageTransform.inverted())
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
    guard let (normal, stateName) = down ?? annotationStream(item, key: "N"), let d = resourceDictionary(normal),
        name(d, "Subtype") == "Form"
    else { throw PDFUnsupported("annotation appearance") }
    guard try layers.allows(d) else { return nil }
    let values = try numbers(list(item, "Rect"), 4)
    let box = try numbers(list(d, "BBox"), 4)
    let rect = Rect2D(x: values[0], y: values[1], width: values[2] - values[0], height: values[3] - values[1])
        .standardized
    let t = has(d, "Matrix") ? try matrix(numbers(list(d, "Matrix"), 6)) : .identity
    let mapped = Rect2D(x: box[0], y: box[1], width: box[2] - box[0], height: box[3] - box[1]).applying(t)
    guard !rect.isEmpty, !mapped.isEmpty else { throw PDFUnsupported("appearance bounds") }
    let transform = Affine2D(translationX: rect.minX, y: rect.minY)
        .scaledBy(x: rect.width / mapped.width, y: rect.height / mapped.height)
        .translatedBy(x: -mapped.minX, y: -mapped.minY)
    let adjusted = try adjustment(rect)
    footprint(rect.applying(adjusted))
    return .form(normal, stateName, transform.concatenating(adjusted))
}

extension Interpreter {
    func indexedImageSpace(_ space: ResourceList, intent: RasterProfile.Intent) throws -> Operand {
        let (last, lookup) = try indexedLookup(space)
        var base: String?
        if resourceName(space, 1, &base), let base {
            return .array([.name("Indexed"), .name(base), .value(Double(last)), .bytes(lookup)])
        }
        var array: ResourceList?
        guard resourceArray(space, 1, &array), let array else { throw PDFUnsupported("indexed base") }
        return try colorProfile(array).indexedPalette(last: last, bytes: lookup, intent: intent)
    }
}
