import CoreGraphics
import GraphicsCore
import GraphicsCoreCG

/// A soft mask resolved into disjoint regions of constant or gradient coverage.
/// No mask stream, source font or unpainted mask outline goes into the copy.
struct RedactionMask {
    struct Region {
        let path: CGPath
        let opacity: Double
        var ramp: Gradient? = nil
    }

    struct Resolved {
        let regions: [Region]
        let excluded: CGPath
    }

    // A black mark in a luminosity group contributes zero light but can
    // still cover the entire backdrop. Retain alpha until the group closes.
    private struct Patch {
        let path: CGPath
        let rgb: SIMD3<Double> // premultiplied
        let alpha: Double
    }

    private struct Layer {
        let parent: [Patch]
        let parentRamps: [Region]
        let clip: CGPath
        let opacity: Double
        let mask: Resolved?
        let blend: PDFPaintBlend
    }

    private var regions = [Patch]()
    private var clip: CGPath
    private var budget: Int
    private let luminosity: Bool
    private var needsRGB = false
    private var ramps = [Region]()

    init(paper: CGRect, luminosity: Bool, budget: Int) {
        clip = CGPath(rect: paper, transform: nil)
        self.luminosity = luminosity
        self.budget = budget
    }

    private mutating func charge(_ path: CGPath) throws {
        var count = 0
        path.applyWithBlock { _ in count += 1 }
        budget -= count + 1
        guard budget >= 0, count <= 250_000 else { throw PDFUnsupported("soft mask geometry budget") }
    }

    private mutating func paint(_ path: CGPath, _ brush: Brush, rule: FillRule) throws {
        try charge(path)
        try charge(clip)
        let ink = path.normalized(using: rule == .evenOdd ? .evenOdd : .winding).intersection(clip)
        guard !ink.isEmpty else { return }
        switch brush {
        case .solid(let color):
            let v = color.components
            try composite(ink, rgb: SIMD3(v.x, v.y, v.z) * v.w, alpha: v.w)
        case .gradient(let gradient):
            try paintShading(gradient, in: ink)
        default: throw PDFUnsupported("nonuniform soft mask ink")
        }
    }

    /// The interpreter already applied BBox and Extend to the shading path.
    /// Preserve coverage analytically, without copying any source color stops.
    private mutating func paintShading(_ gradient: Gradient, in ink: CGPath) throws {
        let stops = gradient.stops
        budget -= stops.count
        guard budget >= 0, let first = stops.first, first.offset == 0, stops.last?.offset == 1,
              stops.allSatisfy({ $0.color.channels.w == first.color.channels.w }) else {
            throw PDFUnsupported("soft mask shading opacity or budget")
        }
        let alpha = first.color.channels.w
        guard alpha > 0 else { return }
        if !luminosity {
            try composite(ink, rgb: .zero, alpha: alpha)
            return
        }
        func rgb(_ stop: ColorStop) -> SIMD3<Double> {
            let v = stop.color.channels
            return SIMD3(v.x, v.y, v.z)
        }
        if !needsRGB, zip(stops, stops.dropFirst()).contains(where: {
            $0.offset < $1.offset && abs(rgb($0).pdfLight - rgb($1).pdfLight) >= 1e-12
        }) {
            guard regions.isEmpty, ramps.isEmpty else { throw PDFUnsupported("multiple mask ramps") }
            ramps = [Region(path: ink, opacity: 1, ramp: gradient)]
            return
        }
        var remaining = ink
        for (left, right) in zip(stops, stops.dropFirst()) {
            try Task.checkCancellation()
            let a = rgb(left), b = rgb(right)
            // With further blend operations even equal-luminance colors
            // are distinguishable. Keep all three components in that case.
            if a == b || (!needsRGB && abs(a.pdfLight - b.pdfLight) < 1e-12) { continue }
            guard left.offset == right.offset else { throw PDFUnsupported("continuous luminosity shading") }
            let prefix = try gradient.maskPrefix(left.offset, in: remaining.boundingBoxOfPath)
            try charge(remaining)
            try charge(prefix)
            let band = remaining.intersection(prefix)
            remaining = remaining.subtracting(prefix)
            try composite(band, rgb: a * alpha, alpha: alpha)
            if remaining.isEmpty { return }
        }
        try composite(remaining, rgb: rgb(try require(stops.last)) * alpha, alpha: alpha)
    }

    /// Nearest-neighbor samples cover exact pixel cells. Coalesce equal
    /// horizontal runs vertically before converting them into page geometry.
    /// An interpolated image is equivalent only when its mask is constant.
    private mutating func paintImage(_ image: ImageResource, _ placement: Affine2D, nearest: Bool) throws {
        struct Run: Hashable {
            let start, end, sample: Int
        }
        let width = image.width, height = image.height
        budget -= width * height
        guard budget >= 0, image.format == .premultipliedRGBA8, image.orientation == .up else {
            throw PDFUnsupported("soft mask image budget or format")
        }
        let bytes = image.bytes
        let useLuma = luminosity, color = needsRGB
        func sample(_ i: Int) -> Int {
            let alpha = Int(bytes[i + 3])
            // RGB is already premultiplied. Preserve alpha separately so a
            // dark sample can still obscure the mask's previous content.
            if color {
                return alpha << 24 | Int(bytes[i]) << 16 | Int(bytes[i + 1]) << 8 | Int(bytes[i + 2])
            }
            let light = useLuma ? 30 * Int(bytes[i]) + 59 * Int(bytes[i + 1]) + 11 * Int(bytes[i + 2]) : 100 * alpha
            return alpha << 24 | light
        }
        var paths = [Int: CGMutablePath]()
        var open = [Run: Int]()
        var count = 0
        func close(_ run: Run, from start: Int, to end: Int) throws {
            count += 1
            guard count <= 50_000 else { throw PDFUnsupported("soft mask image complexity") }
            let path = paths[run.sample] ?? CGMutablePath()
            path.addRect(CGRect(x: run.start, y: start, width: run.end - run.start, height: end - start))
            paths[run.sample] = path
            guard paths.count <= 256 else { throw PDFUnsupported("soft mask image levels") }
        }
        let first = sample(0)
        for y in 0..<height {
            try Task.checkCancellation()
            let row = y * image.rowBytes
            var current = [Run: Int]()
            var x = 0
            while x < width {
                let start = x, key = sample(row + 4 * x)
                guard nearest || key == first else { throw PDFUnsupported("interpolated soft mask image") }
                repeat { x += 1 } while x < width && sample(row + 4 * x) == key
                if key >> 24 == 0 { continue }
                let run = Run(start: start, end: x, sample: key)
                current[run] = open.removeValue(forKey: run) ?? y
                guard current.count <= 50_000 else { throw PDFUnsupported("soft mask image row") }
            }
            for (run, start) in open { try close(run, from: start, to: y) }
            open = current
        }
        for (run, start) in open { try close(run, from: start, to: height) }
        var matrix = try GraphicsCG.transform(placement).scaledBy(x: 1 / CGFloat(width), y: 1 / CGFloat(height))
        for key in paths.keys.sorted() {
            let path = try require(paths[key]?.copy(using: &matrix))
            try charge(clip)
            try charge(path)
            let ink = path.normalized(using: .winding).intersection(clip)
            let rgb = color
                ? SIMD3(Double((key >> 16) & 255), Double((key >> 8) & 255), Double(key & 255)) / 255
                : SIMD3(repeating: Double(key & 65535) / 25500)
            try composite(ink, rgb: rgb, alpha: Double(key >> 24) / 255)
        }
    }

    private mutating func composite(_ ink: CGPath, rgb: SIMD3<Double>, alpha: Double,
                                    blend: PDFPaintBlend = .normal) throws {
        guard alpha > 0, !ink.isEmpty else { return }
        guard ramps.isEmpty else { throw PDFUnsupported("paint over mask ramp") }
        var next = [Patch]()
        var fresh = ink
        func add(_ shape: CGPath, _ value: SIMD3<Double>, _ opacity: Double) throws {
            guard opacity > 0, !shape.isEmpty else { return }
            try charge(shape)
            guard next.count < 256 else { throw PDFUnsupported("soft mask regions") }
            next.append(Patch(path: shape, rgb: value, alpha: min(1, opacity)))
        }
        for region in regions {
            guard region.path.boundingBox.intersects(ink.boundingBox) else {
                next.append(region)
                continue
            }
            try charge(ink)
            try charge(region.path)
            try add(region.path.subtracting(ink), region.rgb, region.alpha)
            if alpha < 1 || blend != .normal {
                try charge(fresh)
                var result = rgb + region.rgb * (1 - alpha)
                if blend != .normal {
                    // Only the overlap of both alphas uses the blend function.
                    let source = rgb / alpha
                    let mixed = blend.mix(backdrop: region.rgb / region.alpha, source: source)
                    result += (mixed - source) * (alpha * region.alpha)
                }
                try add(region.path.intersection(ink), result, alpha + (1 - alpha) * region.alpha)
                fresh = fresh.subtracting(region.path)
            }
        }
        try add(fresh, rgb, alpha)
        guard next.count <= 256 else { throw PDFUnsupported("soft mask regions") }
        regions = next
    }

    private mutating func scale(_ region: Region, by factor: Double, inside bounds: CGPath?) throws {
        guard factor > 0 else { return }
        try Task.checkCancellation()
        var path = region.path
        if let bounds {
            try charge(bounds)
            try charge(path)
            path = path.intersection(bounds)
        }
        guard !path.isEmpty else { return }
        try charge(path)
        guard ramps.count < 256 else { throw PDFUnsupported("soft mask ramp regions") }
        ramps.append(Region(path: path, opacity: factor * region.opacity, ramp: region.ramp))
    }

    private mutating func finish(_ layer: Layer) throws {
        clip = layer.clip
        let group = regions
        let gradients = ramps
        regions = layer.parent
        ramps = layer.parentRamps
        guard !group.isEmpty || !gradients.isEmpty else { return }
        guard ramps.isEmpty else { throw PDFUnsupported("group over mask ramp") }
        // A constant patch scales a ramp without changing its parameterization.
        // Two varying factors would require a new, nonlinear shading function.
        let varyingMask = layer.mask?.regions.contains { $0.ramp != nil } == true
        if varyingMask || !gradients.isEmpty {
            guard regions.isEmpty, !needsRGB, layer.blend == .normal,
                  !varyingMask || gradients.isEmpty else {
                throw PDFUnsupported("combined luminosity gradient")
            }
            if varyingMask, let mask = layer.mask {
                for patch in group {
                    let factor = luminosity ? min(1, max(0, patch.rgb.pdfLight)) : patch.alpha
                    for area in mask.regions {
                        try scale(area, by: factor, inside: patch.path)
                    }
                }
            } else {
                for gradient in gradients {
                    if let mask = layer.mask {
                        for area in mask.regions {
                            try scale(gradient, by: area.opacity, inside: area.path)
                        }
                    } else {
                        try scale(gradient, by: layer.opacity, inside: nil)
                    }
                }
            }
            return
        }
        // Apply a mask or constant alpha once to the isolated result,
        // including where several objects inside the group overlap.
        if regions.isEmpty, layer.mask == nil, layer.opacity == 1 {
            regions = group
            return
        }
        for patch in group {
            if let mask = layer.mask {
                for area in mask.regions {
                    try charge(patch.path)
                    try charge(area.path)
                    let shape = patch.path.intersection(area.path)
                    try composite(shape, rgb: patch.rgb * area.opacity, alpha: patch.alpha * area.opacity)
                }
            } else {
                try composite(patch.path, rgb: patch.rgb * layer.opacity, alpha: patch.alpha * layer.opacity,
                              blend: layer.blend)
            }
        }
    }

    mutating func resolve(_ mask: PDFSoftMask, cuts: [CGRect], nested: [Int: Resolved], resources: ResourceTable,
                          stroke: (CGPath, StrokeStyle, PDFStrokeSpace?) throws -> CGPath,
                          glyph: (PositionedGlyph, GlyphRun, Paint, PDFStrokeSpace?) throws -> (CGPath, CGPath?, CGRect),
                          procedureBounds: (ArraySlice<PageCommand>) throws -> CGRect)
        throws -> (mask: Resolved, remaining: Int) {
        // Alpha masks are independent of blend color. Preserve coalescing
        // of equal-luminance image cells for ordinary source-over masks.
        needsRGB = luminosity && mask.commands.contains {
            if case .beginTransparency(_, let mode) = $0 { return mode != .normal }
            return false
        }
        var stack = [CGPath]()
        var layers = [Layer]()
        let excluded = CGMutablePath()
        var index = 0
        while index < mask.commands.count {
            try Task.checkCancellation()
            budget -= 1
            guard budget >= 0 else { throw PDFUnsupported("soft mask replay budget") }
            if let end = mask.procedureRanges[index] {
                guard end > index, end <= mask.commands.count else { throw PDFUnsupported("mask glyph range") }
                budget -= end - index + cuts.count
                guard budget >= 0 else { throw PDFUnsupported("mask glyph budget") }
                let bounds = try procedureBounds(mask.commands[index..<end])
                if !bounds.isNull, cuts.contains(where: { $0.intersects(bounds) }) {
                    // Skip the whole balanced sequence, including nested opacity
                    // groups. A surviving dark mask must not reveal the character.
                    excluded.addRect(bounds)
                    index = end
                    continue
                }
            }
            let current = index
            let (command, space) = mask.commands[current].drawing
            index += 1
            guard space?.hairline != true else { throw PDFUnsupported("soft mask hairline") }
            switch command {
            case .save: stack.append(clip)
            case .restore: clip = try require(stack.popLast())
            case .beginTransparency(let opacity, let blend):
                layers.append(Layer(parent: regions, parentRamps: ramps, clip: clip, opacity: opacity, mask: nil,
                                    blend: luminosity ? blend : .normal))
                regions = []
                ramps = []
            case .beginSoftMask(let id):
                let child = try require(nested[id], "nested soft mask")
                if !child.excluded.isEmpty {
                    try charge(child.excluded)
                    excluded.addPath(child.excluded)
                }
                layers.append(Layer(parent: regions, parentRamps: ramps, clip: clip, opacity: 1, mask: child, blend: .normal))
                regions = []
                ramps = []
            case .endTransparency, .endSoftMask:
                try finish(require(layers.popLast()))
            case .clip(let path, let rule):
                let shape: CGPath
                if let glyphs = mask.textClips[current] {
                    shape = try TextClipGlyph.retainedPath(glyphs, cuts: cuts, budget: &budget,
                                                           excluded: excluded, stroke: stroke)
                } else {
                    shape = try GraphicsCG.path(path)
                }
                try charge(shape)
                try charge(clip)
                clip = clip.intersection(shape.normalized(using: rule == .evenOdd ? .evenOdd : .winding))
            case .path(let elements, let paint):
                let path = try GraphicsCG.path(elements)
                if let fill = paint.fill { try self.paint(path, fill, rule: paint.rule) }
                if let brush = paint.stroke, let pen = paint.style {
                    try self.paint(stroke(path, pen, space), brush, rule: .nonZero)
                }
            case .text(let run, let paint):
                for id in run.glyphs {
                    let (path, outline, bounds) = try glyph(id, run, paint, space)
                    budget -= cuts.count + 1
                    guard budget >= 0 else { throw PDFUnsupported("soft mask text budget") }
                    if cuts.contains(where: { $0.intersects(bounds) }) {
                        // Even an alpha mask can modulate dark paint in an
                        // enclosing luminosity mask. Propagate the whole box.
                        excluded.addRect(bounds)
                        continue
                    }
                    if let fill = paint.fill { try self.paint(path, fill, rule: paint.rule) }
                    if let brush = paint.stroke, let outline { try self.paint(outline, brush, rule: .nonZero) }
                }
            case .image(let id, let transform, let nearest):
                try paintImage(resources.image(id), transform, nearest: nearest)
            case .transformedStroke:
                throw PDFUnsupported("nested soft mask stroke")
            }
        }
        guard stack.isEmpty, layers.isEmpty else { throw PDFUnsupported("soft mask stack") }
        guard ramps.isEmpty || regions.isEmpty else {
            throw PDFUnsupported("combined luminosity gradient")
        }
        // Merge equal coverage before replay to avoid seams where two
        // adjacent opaque shapes meet and to keep the copy compact.
        var combined = [Double: CGPath]()
        // A transfer can make untouched pixels visible, including outside
        // the Form BBox. Resolve the complement before removing redactions.
        if let outside = try mask.transfer?.evaluate(0, budget: &budget), outside > 0 {
            var remaining = clip
            for path in regions.map(\.path) + ramps.map(\.path) {
                try charge(remaining)
                try charge(path)
                remaining = remaining.subtracting(path)
            }
            if !remaining.isEmpty { combined[outside] = remaining }
        }
        for region in regions {
            let coverage = luminosity ? min(1, max(0, region.rgb.pdfLight)) : region.alpha
            let opacity = try mask.transfer?.evaluate(coverage, budget: &budget) ?? coverage
            guard opacity > 0 else { continue }
            if let old = combined[opacity] {
                try charge(old)
                combined[opacity] = old.union(region.path)
            } else {
                combined[opacity] = region.path
            }
        }
        var result = [Region]()
        let flat = try combined.keys.sorted().map { Region(path: try require(combined[$0]), opacity: $0) }
        for (index, area) in (ramps + flat).enumerated() {
            var path = area.path
            if (luminosity || mask.transfer != nil) && !excluded.isEmpty {
                try charge(path)
                try charge(excluded)
                path = path.subtracting(excluded)
            }
            // Drop completely redacted mask levels before creating PDF
            // transparency groups, including their numeric opacity values.
            budget -= cuts.count
            guard budget >= 0 else { throw PDFUnsupported("soft mask cut budget") }
            for cut in cuts where path.boundingBoxOfPath.intersects(cut) {
                try charge(path)
                path = path.subtracting(CGPath(rect: cut, transform: nil))
            }
            guard !path.isEmpty else { continue }
            // Flat patches already include the transfer. Nested masks may
            // also contribute constant regions alongside a varying ramp.
            if index < ramps.count, let transfer = mask.transfer {
                if let ramp = area.ramp {
                    let visible = try ramp.retainingColors(in: path, rule: .winding, budget: &budget)
                    let gray = try transformed(visible, opacity: area.opacity, transfer: transfer)
                    result.append(Region(path: path, opacity: 1, ramp: gray))
                } else {
                    let value = try transfer.evaluate(area.opacity, budget: &budget)
                    if value > 0 { result.append(Region(path: path, opacity: value)) }
                }
            } else {
                result.append(Region(path: path, opacity: area.opacity, ramp: area.ramp))
            }
        }
        return (Resolved(regions: result, excluded: excluded), budget)
    }

    // Sample each linear light interval at up to 8-bit input spacing.
    // Keep the source discontinuities and merge spans only when every
    // interior sample agrees with the chord to within 1/2048 coverage.
    private mutating func transformed(_ ramp: Gradient, opacity: Double, transfer: PDFMaskTransfer) throws -> Gradient {
        func light(_ stop: ColorStop) -> Double {
            let v = stop.color.channels
            return min(1, max(0, SIMD3(v.x, v.y, v.z).pdfLight * v.w * opacity))
        }
        var stops = [ColorStop]()
        func append(_ offset: Double, _ value: Double) throws {
            let gray = try ColorValue(SIMD4(value, value, value, 1), in: .sRGB)
            stops.append(try ColorStop(offset: offset, color: gray))
        }
        let first = try require(ramp.stops.first)
        try append(first.offset, transfer.evaluate(light(first), budget: &budget))
        for (a, b) in zip(ramp.stops, ramp.stops.dropFirst()) {
            try Task.checkCancellation()
            let start = light(a), delta = light(b) - start
            let count = a.offset == b.offset ? 1 : max(1, Int(ceil(abs(delta) * 256)))
            budget -= count * 10
            guard budget >= 0 else { throw PDFUnsupported("gradient transfer budget") }
            var samples = [try require(stops.last).color.channels.x]
            for i in 1...count {
                let x = i == count ? light(b) : start + delta * Double(i) / Double(count)
                samples.append(try transfer.evaluate(x, budget: &budget))
            }
            func emit(_ lo: Int, _ hi: Int) throws {
                let slope = (samples[hi] - samples[lo]) / Double(hi - lo)
                for i in (lo + 1)..<hi where abs(samples[lo] + slope * Double(i - lo) - samples[i]) > 1.0 / 2048 {
                    let mid = (lo + hi) / 2
                    try emit(lo, mid)
                    try emit(mid, hi)
                    return
                }
                let t = hi == count ? b.offset : a.offset + (b.offset - a.offset) * Double(hi) / Double(count)
                try append(t, samples[hi])
            }
            try emit(0, count)
        }
        return Gradient(geometry: ramp.geometry, stops: stops, interpolation: ramp.interpolation,
                        spread: ramp.spread, toUser: ramp.toUser)
    }
}

private extension SIMD3 where Scalar == Double {
    var pdfLight: Double {
        if x == y && y == z { return x }
        return 0.30 * x + 0.59 * y + 0.11 * z
    }

    var chroma: Double { max() - min() }

    func withChroma(_ value: Double) -> Self {
        let span = chroma
        return span > 0 ? (self - min()) * (value / span) : .zero
    }

    func withLight(_ value: Double) -> Self {
        let delta = self - pdfLight
        // Scale all three deviations together to preserve hue at the gamut boundary.
        let low = delta.min(), high = delta.max()
        var factor = 1.0
        if low < -value { factor = value / -low }
        if high > 1 - value { factor = Swift.min(factor, (1 - value) / high) }
        return delta * factor + value
    }
}

private extension PDFPaintBlend {
    func mix(backdrop b: SIMD3<Double>, source s: SIMD3<Double>) -> SIMD3<Double> {
        func channels(_ f: (Double, Double) -> Double) -> SIMD3<Double> {
            SIMD3(f(b.x, s.x), f(b.y, s.y), f(b.z, s.z))
        }
        func hardLight(_ x: Double, _ y: Double) -> Double {
            y <= 0.5 ? 2 * x * y : 1 - 2 * (1 - x) * (1 - y)
        }
        switch self {
        case .normal: return s
        case .multiply: return b * s
        case .screen: return b + s - b * s
        case .overlay: return channels { hardLight($1, $0) }
        case .darken: return channels(min)
        case .lighten: return channels(max)
        case .colorDodge:
            return channels { x, y in x <= 0 ? 0 : y >= 1 ? 1 : min(1, x / (1 - y)) }
        case .colorBurn:
            return channels { x, y in x >= 1 ? 1 : y <= 0 ? 0 : max(0, 1 - (1 - x) / y) }
        case .hardLight: return channels(hardLight)
        case .softLight:
            return channels { x, y in
                if y <= 0.5 { return x - (1 - 2 * y) * x * (1 - x) }
                let d = x <= 0.25 ? ((16 * x - 12) * x + 4) * x : sqrt(x)
                return x + (2 * y - 1) * (d - x)
            }
        case .difference: return channels { abs($0 - $1) }
        case .exclusion: return b + s - b * s * 2
        case .hue: return s.withChroma(b.chroma).withLight(b.pdfLight)
        case .saturation: return b.withChroma(s.chroma).withLight(b.pdfLight)
        case .color: return s.withLight(b.pdfLight)
        case .luminosity: return b.withLight(s.pdfLight)
        }
    }
}
