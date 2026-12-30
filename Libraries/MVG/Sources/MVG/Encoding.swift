import enum GraphicsCore.ColorSpace
import Foundation

extension RGBA {
    func packed() throws -> UInt32 {
        func channel(_ x: Float) throws -> UInt32 {
            guard x.isFinite else { throw VectorError.invalidPaint }
            return UInt32((max(0, min(1, x)) * 255).rounded())
        }
        let a = value.w
        guard (0...1).contains(a) else { throw VectorError.invalidPaint }
        return try channel(value.x * a) | channel(value.y * a) << 8 | channel(value.z * a) << 16 | channel(a)
            << 24
    }
}

extension Point {
    fileprivate var valid: Bool { x.isFinite && y.isFinite }
    fileprivate var words: [UInt32] { [x.bitPattern, y.bitPattern] }
}

struct Encoding {
    // All stream offsets are in UInt32 words. Only path tags are byte packed.
    var tags: [UInt8] = []
    var points: [UInt32] = []
    var draws: [UInt32] = []
    var data: [UInt32] = []
    var transforms: [UInt32] = []
    var styles: [UInt32] = []
    // Both wide and straight RGB inputs index premultiplied float4 colors.
    // Only wide requests change the working space and ramp stride.
    private(set) var wide: Bool
    enum PaintPrecision { case standard, gradients, straightRGB }
    private var precision: PaintPrecision
    private var preciseGradients: Bool { precision != .standard }
    var colors: [SIMD4<Float>] = []
    var ramps: [UInt32] = []
    // Gradient knots and fixed affine image tables.
    var knots: [UInt32] = []
    var rampStride: Int { wide ? 16 : 4 }
    var rampRows: Int { ramps.count / (512 * (rampStride / 4)) }

    private mutating func colorWord(_ color: RGBA) throws -> UInt32 {
        let c: SIMD4<Float>
        if wide {
            c = try InputConversion.linear(color.value)
        } else {
            let v = color.value
            guard color.validMVGColor else { throw VectorError.invalidPaint }
            c = SIMD4(max(0, min(1, v.x)), max(0, min(1, v.y)), max(0, min(1, v.z)), v.w)
            if precision != .straightRGB { return try RGBA(c.x, c.y, c.z, c.w).packed() }
        }
        let id = UInt32(colors.count)
        colors.append(c * SIMD4(c.w, c.w, c.w, 1))
        return id
    }

    private static func appendSample(_ sample: SIMD4<Float>, conversion: InputConversion,
                                     wide: Bool, to words: inout [UInt32]) throws {
        if wide {
            let c = try conversion.apply(sample)
            words.append((c.x * c.w).bitPattern)
            words.append((c.y * c.w).bitPattern)
            words.append((c.z * c.w).bitPattern)
            words.append(c.w.bitPattern)
        } else {
            words.append(try conversion.workingColor(sample).packed())
        }
    }

    private static func interpolate(_ a: SIMD4<Float>, _ b: SIMD4<Float>, _ t: Float,
                                    premultiplied: Bool) -> SIMD4<Float> {
        if t == 0 { return a }
        if t == 1 { return b }
        if !premultiplied { return a + (b - a) * t }
        let l = a.w * (1 - t), r = b.w * t
        let alpha = l + r
        guard alpha > 0 else { return .zero }
        var sample = a * (l / alpha) + b * (r / alpha)
        sample.w = min(1, alpha)
        return sample
    }

    private(set) var clipDepth = 0
    var clips = 0
    var info = 0
    private var rampIDs: [Gradient: UInt32] = [:]
    private var previous: Transform?

    private var byteLimit: Int
    var storageBytes: Int {
        colors.storageBytes + knots.storageBytes + tags.storageBytes + points.storageBytes +
            draws.storageBytes + data.storageBytes + transforms.storageBytes + styles.storageBytes + ramps.storageBytes
    }

    private func checkCapacity() throws {
        guard storageBytes <= byteLimit else { throw VectorError.capacityExceeded }
    }

    // Grow by a quarter instead of doubling large streams. Swift may round
    // capacity up, so recheck actual storage at checkpoints and batch end.
    private func reservation(for count: Int, capacity: Int) throws -> Int {
        let available = (byteLimit - storageBytes) / MemoryLayout<UInt32>.stride
        guard count - capacity <= available else { throw VectorError.capacityExceeded }
        return capacity + min(available, max(count - capacity, capacity / 4))
    }

    private mutating func reserveKnots(_ count: Int) throws {
        if count > knots.capacity {
            let size = try reservation(for: count, capacity: knots.capacity)
            knots.reserveCapacity(size)
        }
    }

    init(_ scene: Scene, images: [SIMD2<UInt32>], wide: Bool = false,
         precision: PaintPrecision = .standard, byteLimit: Int = .max) throws {
        self.byteLimit = byteLimit
        self.wide = wide
        self.precision = precision
        if wide || precision == .straightRGB { _ = try colorWord(scene.background) }
        var depth = 0
        for (index, draw) in scene.draws.enumerated() {
            if index.isMultiple(of: 256) {
                try Task.checkCancellation()
                try checkCapacity()
            }
            if case .end = draw.operation {
                guard depth > 0 else { throw VectorError.invalidClip }
                tags.append(0x10)
                draws.append(33)
                clips += 1
                depth -= 1
                continue
            }
            let t = draw.transform
            let determinant = t.x.x * t.y.y - t.y.x * t.x.y
            guard t.x.valid, t.y.valid, t.origin.valid, determinant.isFinite, determinant != 0 else {
                throw VectorError.invalidGeometry
            }
            if previous != t {
                tags.append(0x20)
                transforms += t.x.words + t.y.words + t.origin.words
                previous = t
            }
            var flags: UInt32 = draw.rule == .evenOdd ? 0x4000_0000 : 0
            if let stroke = draw.stroke {
                guard stroke.width > 0, stroke.width.isFinite, (1...65504).contains(stroke.miterLimit) else {
                    throw VectorError.invalidGeometry
                }
                flags =
                    0x8000_0000 | stroke.join.rawValue << 28 | stroke.startCap.rawValue << 26 | stroke.endCap
                    .rawValue << 24 | UInt32(Float16(stroke.miterLimit).bitPattern)
                // Keep both curved and straight segments of a thin compound
                // stroke on the same device grid, including joins and caps.
                if t.x.y == 0, t.y.x == 0,
                   max(abs(t.x.x), abs(t.y.y)) * max(1, stroke.width) < 1 ||
                    (t.x.x == 1 && t.y.y == 1 && stroke.width == 1 &&
                     draw.path.commands.contains {
                         if case .line = $0 { return true }
                         return false
                     }),
                   draw.path.commands.contains(where: {
                       switch $0 {
                       case .quad, .cubic: true
                       default: false
                       }
                   }) {
                    flags |= 0x0001_0000 // STYLE_FLAGS_FINE_CURVE
                }
                // Share the device-space small-circle hint with fills.
                flags |= draw.path.ovalStyle(transform: t) & 0x0040_0000
                // Separate open one-segment subpaths (e.g. crosshairs) have
                // no stroke join, even when their projections intersect.
                var previousSegment = false
                for command in draw.path.commands {
                    switch command {
                    case .move, .close: previousSegment = false
                    case .line, .quad, .cubic:
                        if previousSegment { flags |= 0x0004_0000 } // STYLE_FLAGS_JOINED
                        previousSegment = true
                    }
                    if flags & 0x0004_0000 != 0 { break }
                }
            } else if draw.path.circularDash {
                flags |= 0x0008_0000 // STYLE_FLAGS_CIRCULAR_DASH
            } else if !draw.path.expandedOutline {
                flags |= draw.path.curveStyle(transform: t)
            }
            let width = (draw.stroke?.width ?? 0).bitPattern
            if draw.path.expandedOutline { flags |= 0x0020_0000 } // STYLE_FLAGS_EXPANDED_OUTLINE
            if styles.isEmpty || styles[styles.count - 2] != flags || styles.last != width {
                tags.append(0x40)
                styles += [flags, width]
            }
            let start = tags.count
            try path(draw.path, stroke: draw.stroke != nil)
            if tags.count == start, case .paint = draw.operation { continue }
            tags.append(0x10)
            switch draw.operation {
            case .clip(let blend, let opacity):
                guard (0...1).contains(opacity), depth < 255 else { throw VectorError.invalidClip }
                depth += 1
                clipDepth = max(clipDepth, depth)
                clips += 1
                // Two payload words and one info word for the clip's winding rule.
                draws.append(73)
                let mix = blend == .clip && opacity < 1 ? Blend.normal : blend
                data += [(mix.rawValue << 8) | 3, opacity.bitPattern]
            case .blur(let size, let radius, let sigma, let color):
                guard size.valid, size.x > 0, size.y > 0, radius.isFinite, radius >= 0,
                    sigma.isFinite, sigma > 0
                else { throw VectorError.invalidGeometry }
                draws.append(724)
                data += [
                    try colorWord(color), size.x.bitPattern, size.y.bitPattern,
                    min(radius, min(size.x, size.y) / 2).bitPattern, sigma.bitPattern,
                ]
            case .paint(let paint):
                try brush(paint, images: images, draw: draw)
            case .end: break
            }
        }
        guard depth == 0 else { throw VectorError.invalidClip }
        if draws.isEmpty {
            self = try Encoding.backgroundOnly(scene.background, wide: wide, precision: precision, byteLimit: byteLimit)
            return
        }
        rampIDs.removeAll() // Only needed while building the palette.
        info = draws.reduce(0) { $0 + Int(($1 >> 6) & 15) }
        guard tags.count <= 1 << 24, draws.count <= 65536 else { throw VectorError.capacityExceeded }
        tags += repeatElement(0, count: (1024 - tags.count % 1024) % 1024)
        try checkCapacity()
    }

    private static func backgroundOnly(_ background: RGBA, wide: Bool, precision: PaintPrecision, byteLimit: Int) throws -> Encoding {
        var scene = Scene(background: background)
        scene.fill(.rect(0, 0, 1, 1), with: .solid(.clear))
        return try Encoding(scene, images: [], wide: wide, precision: precision, byteLimit: byteLimit)
    }

    private mutating func path(_ path: VectorPath, stroke: Bool) throws {
        var first: Point?
        var last = Point.zero
        var tangent: Point?
        var hasSegment = false
        func finish(closed: Bool) throws {
            defer { hasSegment = false }
            guard let origin = first else { return }
            guard let direction = tangent else {
                // A move alone has no caps. A point contour uses one open
                // marker whose coincident tangent encodes both half-caps.
                if stroke && hasSegment {
                    tags.append(10 | 4)
                    try append(origin)
                    try append(origin)
                    try append(origin)
                }
                return
            }
            if (closed || !stroke) && last != origin {
                tags.append(9)
                try append(origin)
            }
            // flatten.metal expects a sentinel tangent after stroked contours.
            if stroke {
                tags.append(closed ? 9 : 10)
                if !closed { try append(origin) }
                try append(direction)
            }
            tags[tags.count - 1] |= 4
            tangent = nil
            last = origin
        }
        func append(_ p: Point) throws {
            if points.count + 2 > points.capacity, points.capacity >= 65536 {
                let size = try reservation(for: points.count + 2, capacity: points.capacity)
                points.reserveCapacity(size)
            }
            points.append(p.x.bitPattern)
            points.append(p.y.bitPattern)
        }
        func begin(_ direction: Point, _ tag: UInt8) throws {
            guard let first else { throw VectorError.invalidGeometry }
            if tangent == nil {
                try append(first)
                tangent = direction
            }
            tags.append(tag)
        }
        for (index, command) in path.commands.enumerated() {
            if index > 0, index.isMultiple(of: 4096) {
                try Task.checkCancellation()
                try checkCapacity()
            }
            switch command {
            case .move(let p):
                try finish(closed: false)
                guard p.valid else { throw VectorError.invalidGeometry }
                first = p
                last = p
            case .close: try finish(closed: true)
            case .line(let p):
                guard first != nil, p.valid else { throw VectorError.invalidGeometry }
                hasSegment = true
                if p == last { continue }
                try begin(p, 9)
                try append(p)
                last = p
            case .quad(let c, let p):
                guard first != nil, c.valid, p.valid else { throw VectorError.invalidGeometry }
                hasSegment = true
                if c == last && p == last { continue }
                try begin(c != last ? c : p, 10)
                try append(c)
                try append(p)
                last = p
            case .cubic(let c, let d, let p):
                guard first != nil, c.valid, d.valid, p.valid else { throw VectorError.invalidGeometry }
                hasSegment = true
                if c == last && d == last && p == last { continue }
                try begin(c != last ? c : (d != last ? d : p), 11)
                try append(c)
                try append(d)
                try append(p)
                last = p
            }
        }
        try finish(closed: false)
    }

    private mutating func ramp(_ gradient: Gradient) throws -> UInt32 {
        if let id = rampIDs[gradient] { return id }
        let stops = gradient.stops
        // Share exact byte endpoints across geometries without snapping t to 1/511.
        let endpoints = !wide && !preciseGradients && gradient.interpolation == .sRGB &&
            stops.count == 2 && stops[0].offset == 0 && stops[1].offset == 1 && stops.allSatisfy {
                let value = $0.color.value
                return value.w == 1 && (0..<3).allSatisfy { channel in
                    let byte = value[channel] * 255
                    return (0...255).contains(byte) && byte.rounded() == byte
                }
            }
        guard !stops.isEmpty, rampIDs.count < 16384, stops.allSatisfy({ (0...1).contains($0.offset) }),
            zip(stops, stops.dropFirst()).allSatisfy({ $0.offset <= $1.offset })
        else {
            throw VectorError.invalidPaint
        }
        let space = gradient.interpolation
        let working: ColorSpace = wide ? .linearSRGB : .sRGB
        // Interpolate linear stops before applying the sRGB transfer curve.
        // A packed intermediate ramp rounds each endpoint before interpolation.
        let encodeAfterMix = !wide && space == .linearSRGB
        let conversion = try InputConversion(from: space, to: encodeAfterMix ? space : working)
        let premultiplied = gradient.alphaInterpolation == .premultiplied
        // Straight RGB and alpha are affine, but their product is not.
        // Keep original float stops until the sample position is known.
        let straightSRGB = !wide && space == .sRGB && !premultiplied &&
            stops.contains { $0.color.value.w != stops[0].color.value.w } &&
            stops.allSatisfy { $0.color.value.min() >= 0 && $0.color.value.max() <= 1 }
        let id: UInt32
        // A nearest lookup in the packed 512-sample ramp can cross a
        // transfer threshold even when the destination surface is floating.
        if !endpoints, !straightSRGB, !encodeAfterMix, !preciseGradients, stops.count == 2, stops[0].offset == 0, stops[1].offset == 1 {
            let required = ramps.count + 512 * (rampStride / 4)
            if required > ramps.capacity {
                let size = try reservation(for: required, capacity: ramps.capacity)
                ramps.reserveCapacity(size)
            }
            id = UInt32(rampRows) << 2 | gradient.extend.rawValue
            for i in 0..<512 {
                let sample = Self.interpolate(stops[0].color.value, stops[1].color.value, Float(i) / 511,
                                              premultiplied: premultiplied)
                try Self.appendSample(sample, conversion: conversion, wide: wide, to: &ramps)
            }
        } else {
            // Bit 31 distinguishes a scene word offset from a palette row.
            let base = knots.count
            id = 0x8000_0000 | UInt32(base) << 2 | gradient.extend.rawValue
            // Preserve the side of a Float sample on which a Double stop falls.
            let split = stops.contains { Double(Float($0.offset)) != $0.offset }
            let colorWords = (encodeAfterMix || straightSRGB) ? 4 : rampStride / 4
            let stride = (split ? 2 : 1) + colorWords
            let limit = 1 << 24
            guard stops.count <= (limit - base - 1) / stride else { throw VectorError.capacityExceeded }
            try reserveKnots(base + 1 + stops.count * stride)
            knots.append(0)
            // In working space the GPU already interpolates premultiplied endpoints.
            // Clipping extended colors before interpolation would change packed output.
            let direct = space == working && (wide || stops.allSatisfy {
                $0.color.value.min() >= 0 && $0.color.value.max() <= 1
            })
            var converted = [SIMD4<Float>: Int]()
            let reuseICC: Bool
            if case .icc = space { reuseICC = true } else { reuseICC = false }
            for i in stops.indices {
                if i.isMultiple(of: 128) { try Task.checkCancellation() }
                let a = stops[i], b = stops[min(i + 1, stops.count - 1)]
                let span = b.offset - a.offset
                // With constant straight RGB, premultiplied color and alpha
                // are both affine. Extra packed stops would round alpha early.
                let left = a.color.value, right = b.color.value
                let alphaOnly = preciseGradients && left.x == right.x && left.y == right.y && left.z == right.z
                let affine = straightSRGB || encodeAfterMix || (direct && (premultiplied || left.w == right.w || alphaOnly))
                let steps = !affine && span > 0 && a.color != b.color ? max(32, Int(ceil(span * 511))) : 1
                guard knots.count + steps * stride <= limit else { throw VectorError.capacityExceeded }
                try reserveKnots(knots.count + steps * stride)
                for k in 0..<steps {
                    let t = Double(k) / Double(steps)
                    let x = a.offset + span * t
                    let high = Float(x)
                    let low = split ? Float(x - Double(high)) : 0
                    if k > 0 {
                        let last = knots.count - stride
                        let previous = Double(Float(bitPattern: knots[last])) +
                            (split ? Double(Float(bitPattern: knots[last + 1])) : 0)
                        let position = Double(high) + Double(low)
                        if position <= previous || position >= b.offset { continue }
                    }
                    knots.append(high.bitPattern)
                    if split { knots.append(low.bitPattern) }
                    let sample = Self.interpolate(a.color.value, b.color.value, Float(t), premultiplied: premultiplied)
                    if reuseICC, let start = converted[sample] {
                        for j in 0..<colorWords { knots.append(knots[start + j]) }
                    } else {
                        if reuseICC && converted.count < 512 { converted[sample] = knots.count }
                        if straightSRGB || (encodeAfterMix && !premultiplied) {
                            _ = try conversion.apply(sample)
                            for channel in 0..<4 { knots.append(sample[channel].bitPattern) }
                        } else {
                            try Self.appendSample(sample, conversion: conversion, wide: wide || encodeAfterMix, to: &knots)
                        }
                    }
                }
            }
            knots[base] = UInt32((knots.count - base - 1) / stride) | (split ? 0x8000_0000 : 0)
            // Bit 30 requests linear-to-sRGB encoding. Bit 29 marks straight float stops.
            if straightSRGB { knots[base] |= 0x2000_0000 }
            if encodeAfterMix { knots[base] |= premultiplied ? 0x4000_0000 : 0x6000_0000 }
        }
        rampIDs[gradient] = id
        return id
    }

    private mutating func brush(_ paint: Paint, images: [SIMD2<UInt32>], draw: Scene.Draw) throws {
        switch paint {
        case .solid(let color):
            // Bit 10 sits above the packed draw monoid counts.
            draws.append(draw.path.stableCoverage && !wide ? 68 | (1 << 10) : 68)
            data.append(try colorWord(color))
        case .linear(let g, let a, let b):
            guard a.valid, b.valid, a != b else { throw VectorError.invalidPaint }
            draws.append(276)
            data += [try ramp(g)] + a.words + b.words
        case .radial(let g, let c, let r):
            guard c.valid, r.isFinite, r > 1 / 4096.0 else { throw VectorError.invalidPaint }
            draws.append(668)
            let offset = Point(g.focalOffset)
            let focus = c + offset * r
            let inner = Float(g.innerRatio) * r
            guard offset.valid, focus.valid, inner.isFinite, inner >= 0, offset != .zero || inner != r else {
                throw VectorError.invalidPaint
            }
            // Classify point tangency before Float center subtraction. Rounding
            // the focus outside creates a spurious, very large positive root.
            // A negative encoded radius is reserved for this linear equation.
            let tangent = g.innerRatio == 0 &&
                abs(hypot(g.focalOffset.x, g.focalOffset.y) - 1) <= 8 * Double.ulpOfOne
            // The tangent root |p|² / (2 p·delta) is invariant under a
            // common scale. Divide by a power of two so rounding 1/r cannot
            // swamp a tiny distance to the tangent. Rescale the focal vector
            // before narrowing to Float, including for oblique projections.
            let unit = tangent ? r.binade : r
            let encodedOffset = tangent ? Point(g.focalOffset * Double(r / unit)) : offset
            let encodedInner = tangent ? -unit : inner
            data += [try ramp(g)] + encodedOffset.words + c.words + [encodedInner.bitPattern, unit.bitPattern]
        case .sweep(let g, let c, let a, let b):
            guard c.valid, a.isFinite, b.isFinite, a != b else { throw VectorError.invalidPaint }
            draws.append(596)
            data += [try ramp(g)] + c.words + [(a / (2 * .pi)).bitPattern, (b / (2 * .pi)).bitPattern]
        case .image(let index, let alpha, let mode):
            guard images.indices.contains(index), (0...1).contains(alpha) else {
                throw VectorError.invalidPaint
            }
            let size = images[index]
            let transform = draw.transform
            // Use direct texel reads on aligned grids or for explicit nearest-neighbor sampling.
            let aligned = transform.x == Point(1, 0) && transform.y == Point(0, 1)
                && transform.origin.rounded(.toNearestOrEven) == transform.origin
            // Medium quality is a linear, wrapping read for a rasterized vector tile.
            let quality: UInt32
            if draw.periodicImage { quality = 1 }
            else if aligned || draw.nearestImage { quality = 0 }
            else if draw.stableImage { quality = 3 }
            else { quality = 2 }
            var sampling = 0x8000_4000 | quality << 12 | UInt32(index) << 16 | mode.rawValue << 10 | mode.rawValue << 8
            var imageData = wide ? alpha.bitPattern : 0
            if quality == 3, let fixed = draw.fixedImageSampling {
                guard knots.count < Int(UInt32.max) - 13 else { throw VectorError.capacityExceeded }
                imageData = UInt32(knots.count)
                sampling |= 0x4000_0000
                try reserveKnots(knots.count + 13)
                for pair in [fixed.x, fixed.y, fixed.origin] {
                    for word in [pair.x, pair.y] {
                        knots.append(UInt32(truncatingIfNeeded: word))
                        knots.append(UInt32(word >> 32))
                    }
                }
                knots.append(alpha.bitPattern)
            }
            draws.append(652)
            data += [imageData, size.x << 16 | size.y, sampling | UInt32((alpha * 255).rounded())]
        }
    }
}

private extension VectorPath {
    // Geometry alone selects the plan, before shading or layer composition.
    func curveStyle(transform t: Transform) -> UInt32 {
        let oval = ovalStyle(transform: t)
        if oval != 0 { return oval }
        if hasRoundedCorners(transform: t) { return 0x0010_0000 }
        if hasShallowArcs(transform: t) { return 0x0002_0000 }
        return 0
    }

    // Recognize quarter arcs only on a complete closed ellipse.
    func ovalStyle(transform: Transform) -> UInt32 {
        guard commands.count == 6, case .move(let start) = commands[0],
              case .close = commands[5] else { return 0 }
        func squaredSpan(_ v: Point) -> Float {
            let span = transform.x * v.x + transform.y * v.y
            return (span * span).sum()
        }
        let minimumChord: Float = 224
        var longChords = true
        var smallCircle = true
        var circularCoverage = true
        var from = start
        for command in commands[1...4] {
            guard case .cubic(let a, let b, let end) = command else { return 0 }
            // For a cubic quarter ellipse the endpoint handles sum to
            // 4/3 tan(pi/8) times the chord, even after affine mapping.
            let chord = end - from
            let error = (a - from) + (end - b) - chord * 0.55228475
            guard (error * error).sum() <= (chord * chord).sum() * 1e-8 else { return 0 }
            let span2 = squaredSpan(chord)
            if span2 < minimumChord * minimumChord { longChords = false }
            // A quarter chord has squared length 2r². Limit the extra
            // subdivision to circles no larger than 16 device pixels across.
            if span2 > 128 { smallCircle = false }
            if circularCoverage {
                circularCoverage = span2 <= 160 * 160
                    && circularHandles(a - from, end - b, transform)
            }
            from = end
        }
        guard from == start else { return 0 }
        if longChords { return 0x0002_0000 } // STYLE_FLAGS_OVAL_FILL
        if circularCoverage && smallCircle { return 0x0040_0000 } // STYLE_FLAGS_SMALL_CIRCLE
        if circularCoverage {
            // The handle test above is local to each cubic. Only project
            // quarters sharing one center and winding onto a true circle.
            if case .cubic(_, _, let opposite) = commands[2] {
                let center = start + (opposite - start) * 0.5
                let radius2 = squaredSpan(start - center)
                var previous = start
                var winding: Float = 0
                for command in commands[1...4] {
                    guard case .cubic(let a, let b, let end) = command else { return 0 }
                    let u = previous - center, v = end - center
                    let turn = u.x * v.y - u.y * v.x
                    guard radius2 > 0, turn != 0, winding == 0 || turn.sign == winding.sign,
                          squaredSpan((a - previous) - v * 0.55228475) <= radius2 * 1e-8,
                          squaredSpan((end - b) + u * 0.55228475) <= radius2 * 1e-8 else {
                        return 0x0010_0000 // STYLE_FLAGS_ROUNDED_CORNERS
                    }
                    winding = turn
                    previous = end
                }
                return 0x0080_0000 // STYLE_FLAGS_CIRCLE_FILL
            }
            return 0x0010_0000
        }
        return 0
    }

    // Object-bounding-box mapping can turn equal radii into unequal
    // device radii. Test the two quarter-arc handles in device space.
    func circularHandles(_ u: Point, _ v: Point, _ t: Transform) -> Bool {
        let x = t.x * u.x + t.y * u.y
        let y = t.x * v.x + t.y * v.y
        let xx = (x * x).sum(), yy = (y * y).sum()
        let epsilon = max(xx, yy) * 1e-4
        return abs(xx - yy) <= epsilon && abs((x * y).sum()) <= epsilon
    }

    // A rounded rectangle alternates straight sides and quarter ellipses.
    // Check the incoming tangent and the quarter-arc handle sum.
    // Small corners need no extra subdivision.
    func hasRoundedCorners(transform t: Transform) -> Bool {
        guard commands.count == 10, case .move(let start) = commands[0],
              case .close = commands[9] else { return false }
        var from = start
        for i in stride(from: 1, through: 7, by: 2) {
            guard case .line(let p) = commands[i],
                  case .cubic(let a, let b, let end) = commands[i + 1] else { return false }
            let side = p - from
            let chord = end - p
            let span = t.x * chord.x + t.y * chord.y
            guard (span * span).sum() >= 32 * 32 else { return false }
            let u = a - p, v = end - b
            let error = u + v - chord * 0.55228475
            let cross = side.x * u.y - side.y * u.x
            guard (error * error).sum() <= (chord * chord).sum() * 1e-8,
                  (side * u).sum() > 0,
                  cross * cross <= (side * side).sum() * (u * u).sum() * 1e-8 else { return false }
            from = end
        }
        return from == start
    }

    // A disk intersected with straight edges can also arrive as an
    // explicit outline. Refine its short sweeps along with the disk.
    func hasShallowArcs(transform t: Transform) -> Bool {
        // Bound the extra scan to simple outlines, even for line-only maps.
        guard commands.count <= 16, case .move(let start) = commands.first,
              case .close = commands.last else { return false }
        func vector(_ v: Point) -> Point { t.x * v.x + t.y * v.y }
        var from = start
        var found = false
        for command in commands.dropFirst().dropLast() {
            switch command {
            case .line(let end): from = end
            case .cubic(let a, let b, let end):
                let chord = vector(end - from)
                let c2 = (chord * chord).sum()
                guard c2 >= 32 * 32 else { return false }
                let u = vector(a - from), v = vector(end - b)
                // For sweep θ, h/c = 2/(3(1+cos(θ/2))). Both handles
                // project equally and their transverse components cancel.
                let sum = u + v
                let projection = (sum * chord).sum() / c2
                // Limit this hint to sweeps up to 60 degrees.
                guard projection >= 4 * cos(Float.pi / 6) / (3 * (1 + cos(Float.pi / 6))),
                      projection < 2.0 / 3,
                      abs(sum.x * chord.y - sum.y * chord.x) <= 1e-4 * c2 else { return false }
                let h = (4.0 / 3 - projection) * 0.5
                let h2 = h * h * c2
                guard abs((u * u).sum() - h2) <= 1e-4 * c2,
                      abs((v * v).sum() - h2) <= 1e-4 * c2 else { return false }
                found = true
                from = end
            default: return false
            }
        }
        return found
    }
}
