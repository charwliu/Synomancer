import CoreGraphics
import Foundation
import GraphicsCore
import GraphicsCoreCG

extension Interpreter {
    // Match ReaderPDFAnnotations.drawPattern's 24-point weave with
    // half-point bands. The appearance's own clips trim the outer cells.
    func fillWeave(bounds: CGRect, base: CGAffineTransform) throws {
        let visible = bounds.intersection(pageRect)
        guard !visible.isEmpty else { return }
        guard abs(base.a * base.d - base.b * base.c) > 1e-12 else { throw PDFUnsupported("weave matrix") }
        let area = visible.applying(base.inverted())
        guard [area.minX, area.maxX, area.minY, area.maxY].allSatisfy({ abs($0) < 1e8 }) else {
            throw PDFUnsupported("weave bounds")
        }
        let xs = Int(floor(area.minX / 24))..<Int(ceil(area.maxX / 24))
        let ys = Int(floor(area.minY / 24))..<Int(ceil(area.maxY / 24))
        guard xs.count * ys.count <= 4096 - tileCount else { throw PDFUnsupported("tile budget") }
        tileCount += xs.count * ys.count
        let bands = CGMutablePath()
        for y in ys {
            try Task.checkCancellation()
            for x in xs {
                let t = base.translatedBy(x: CGFloat(x * 24), y: CGFloat(y * 24))
                for i in 0..<4 {
                    let offset = 1.85 + CGFloat(i) * 2.6
                    bands.addRect(CGRect(x: offset, y: 0, width: 0.5, height: 12), transform: t)
                    bands.addRect(CGRect(x: 12 + offset, y: 12, width: 0.5, height: 12), transform: t)
                    bands.addRect(CGRect(x: 12, y: offset, width: 12, height: 0.5), transform: t)
                    bands.addRect(CGRect(x: 0, y: 12 + offset, width: 12, height: 0.5), transform: t)
                }
            }
        }
        if !bands.isEmpty { try appendPaint(.path(GraphicsCG.path(bands), Paint(fill: state.fill))) }
    }

    // Pattern space is anchored to the enclosing page or Form, independent
    // of subsequent cm operations used to construct the painted path.
    func fillPattern(_ pattern: StreamPattern, bounds: CGRect, depth: Int) throws {
        let saved = state
        defer { state = saved }
        let fields = pattern.fields
        var transform = pattern.base
        if has(fields, "Matrix") {
            let values = try pattern.native?.coordinates("Matrix", count: 6) ?? numbers(list(fields, "Matrix"), 6)
            transform = try matrix(values).concatenating(transform)
        }
        state.fillPattern = nil
        state.ctm = transform
        switch try integer(fields, "PatternType") {
        case 2:
            guard !has(fields, "ExtGState") else { throw PDFUnsupported("shading pattern graphics state") }
            let source = stream(fields, "Shading")
            let shading = try require(dict(fields, "Shading") ?? source.flatMap { CGPDFStreamGetDictionary($0) }, "pattern shading")
            try shade(shading, source: source, resources: pattern.resources)
        case 1:
            guard try integer(fields, "PaintType") == 1, let source = pattern.source,
                  (1...3).contains(try integer(fields, "TilingType")),
                  abs(transform.a * transform.d - transform.b * transform.c) > 1e-12 else {
                throw PDFUnsupported("colored tiling pattern")
            }
            let local = try require(dict(fields, "Resources"), "tile resources")
            let b = try pattern.native?.coordinates("BBox", count: 4) ?? numbers(list(fields, "BBox"), 4)
            let box = CGRect(x: b[0], y: b[1], width: b[2] - b[0], height: b[3] - b[1]).standardized
            let visible = bounds.intersection(pageRect)
            guard !visible.isEmpty, !box.isEmpty else { return }
            let area = visible.applying(transform.inverted())
            func indices(_ key: String, _ low: CGFloat, _ high: CGFloat) throws -> (Range<Int>, CGFloat) {
                var step: CGFloat = 0
                guard CGPDFDictionaryGetNumber(fields, key, &step), step.isFinite, step != 0,
                      let first = Int(exactly: floor(low / abs(step)) + 1),
                      let end = Int(exactly: ceil(high / abs(step))),
                      first <= end, !end.subtractingReportingOverflow(first).overflow, end - first <= 4096 else {
                    throw PDFUnsupported("tile step or bounds")
                }
                return (first..<end, abs(step))
            }
            let (xs, dx) = try indices("XStep", area.minX - box.maxX, area.maxX - box.minX)
            let (ys, dy) = try indices("YStep", area.minY - box.maxY, area.maxY - box.minY)
            guard xs.count * ys.count <= 4096 - tileCount else { throw PDFUnsupported("tile budget") }
            tileCount += xs.count * ys.count
            let data = try pattern.native?.decodedResource() ?? decoded(source)
            let scope = pattern.native?["Resources"]
            let initial = state
            for y in ys {
                for x in xs {
                    try Task.checkCancellation()
                    state = initial
                    var t = transform.translatedBy(x: CGFloat(x) * dx, y: CGFloat(y) * dy)
                    state.ctm = t
                    commands.append(.save)
                    commands.append(.clip(try GraphicsCG.path(CGPath(rect: box, transform: &t)), .nonZero))
                    try run(data, local, depth: depth + 1, formStream: source, nativeResources: scope)
                    commands.append(.restore)
                }
            }
        default: throw PDFUnsupported("pattern type")
        }
    }

    /// Keep coordinates in shading space so a nonuniform cm turns circles
    /// into ellipses and transforms the normal of an axial ramp correctly.
    func shade(_ fields: Dict, source: Stream?, resources: Dict?) throws {
        let type = try integer(fields, "ShadingType")
        guard (1...7).contains(type), case .solid(let fill) = state.fill else {
            throw PDFUnsupported("shading type")
        }
        let space: PaintSpace
        if let key = name(fields, "ColorSpace") {
            space = try paintSpace(key, resources: resources)
        } else {
            space = .profile(try colorProfile(require(list(fields, "ColorSpace"), "shading color space")))
        }
        if type == 1 {
            try functionShading(fields, space: space, opacity: fill.components.w)
            return
        }
        if type >= 4 {
            try meshShading(require(source, "mesh stream"), fields: fields, type: type, space: space,
                            opacity: fill.components.w)
            return
        }
        let coords = try numbers(list(fields, "Coords"), type == 2 ? 4 : 6)
        let domain = try has(fields, "Domain") ? numbers(list(fields, "Domain"), 2) : [0, 1]
        guard domain[0] < domain[1] else { throw PDFUnsupported("shading domain") }
        var before: CGPDFBoolean = 0, after: CGPDFBoolean = 0
        if has(fields, "Extend") {
            let flags = try require(list(fields, "Extend"))
            guard CGPDFArrayGetCount(flags) == 2, CGPDFArrayGetBoolean(flags, 0, &before),
                  CGPDFArrayGetBoolean(flags, 1, &after) else { throw PDFUnsupported("shading extend") }
        }
        let t = state.ctm
        let determinant = t.a * t.d - t.b * t.c
        guard determinant.isFinite, abs(determinant) > 1e-12 else { throw PDFUnsupported("shading transform") }
        var bounds = pageRect.applying(t.inverted())
        if has(fields, "BBox") {
            let box = try numbers(list(fields, "BBox"), 4)
            bounds = bounds.intersection(CGRect(x: box[0], y: box[1], width: box[2] - box[0], height: box[3] - box[1]).standardized)
        }
        guard !bounds.isEmpty else { return }
        guard [bounds.minX, bounds.maxX, bounds.minY, bounds.maxY].allSatisfy({ abs($0) < 1e9 }) else {
            throw PDFUnsupported("shading bounds")
        }
        var stops = try shadingColors(fields, domain: domain, space: space, alpha: fill.components.w)
        let geometry: Gradient.Geometry
        var path = CGPath(rect: bounds, transform: nil)
        if type == 2 {
            let a = Point2D(x: coords[0], y: coords[1]), b = Point2D(x: coords[2], y: coords[3])
            let length = hypot(b.x - a.x, b.y - a.y)
            guard length > 0 else { throw PDFUnsupported("zero-length shading") }
            geometry = .linear(start: a, end: b)
            if before == 0 || after == 0 {
                let axis = CGAffineTransform(a: (b.x - a.x) / length, b: (b.y - a.y) / length,
                                             c: (a.y - b.y) / length, d: (b.x - a.x) / length, tx: a.x, ty: a.y)
                let box = bounds.applying(axis.inverted())
                let lo = before == 0 ? max(0, box.minX) : box.minX
                let hi = after == 0 ? min(length, box.maxX) : box.maxX
                guard lo < hi else { return }
                var matrix = axis
                let strip = CGRect(x: lo, y: box.minY, width: hi - lo, height: box.height)
                path = path.intersection(CGPath(rect: strip, transform: &matrix))
            }
        } else {
            var start = Point2D(x: coords[0], y: coords[1]), end = Point2D(x: coords[3], y: coords[4])
            var r0 = coords[2], r1 = coords[5]
            guard r0 >= 0, r1 >= 0 else { throw PDFUnsupported("negative shading radius") }
            if abs(r1 - r0) <= hypot(end.x - start.x, end.y - start.y) {
                // The later of two admissible roots wins. Swapping endpoints
                // here would change the visible color where circles overlap.
                guard start != end, r0 > 0 || r1 > 0 else { return }
                try sweptCircles(coords, bounds: bounds, before: before != 0, after: after != 0,
                                 stops: stops, opacity: fill.components.w)
                return
            }
            if r0 > r1 {
                swap(&start, &end)
                swap(&r0, &r1)
                swap(&before, &after)
                stops = try stops.reversed().map { try ColorStop(offset: 1 - $0.offset, color: $0.color) }
            }
            geometry = .radial(center: end, radius: r1, focus: start, focalRadius: r0)
            func disk(_ center: Point2D, _ radius: Double) -> CGPath {
                CGPath(ellipseIn: CGRect(x: center.x - radius, y: center.y - radius,
                                         width: 2 * radius, height: 2 * radius), transform: nil)
            }
            if after == 0 { path = path.intersection(disk(end, r1)) }
            if before == 0 && r0 > 0 { path = path.subtracting(disk(start, r0)) }
        }
        guard !path.isEmpty else { return }
        let gradient = Gradient(geometry: geometry, stops: stops, interpolation: .sRGB,
                                spread: .pad, toUser: try GraphicsCG.transform(t))
        var matrix = t
        let elements = try GraphicsCG.path(require(path.copy(using: &matrix)))
        try appendPaint(.path(elements, Paint(fill: .gradient(gradient))))
    }

    private func shadingColors(_ fields: Dict, domain: [Double], space: PaintSpace, alpha: Double) throws -> [ColorStop] {
        var stops = [ColorStop]()
        func stop(_ offset: Double, _ values: [Double]) throws {
            shadingStops += 1
            if shadingStops.isMultiple(of: 256) { try Task.checkCancellation() }
            guard shadingStops <= 262_144, stops.count < 16_384 else { throw PDFUnsupported("shading budget") }
            guard case .solid(let color) = try space.brush(values, alpha: alpha, intent: state.intent) else {
                throw PDFUnsupported("shading color")
            }
            let value = try ColorValue(color.components, in: .sRGB)
            if let last = stops.last, last.offset == offset, last.color == value { return }
            stops.append(try ColorStop(offset: offset, color: value))
        }
        if case .profile(let profile) = space, profile.calibrated || profile.limits != nil {
            var previous: (Double, [Double])?
            try shadingComponents(fields, domain: domain, channels: space.count) { t, color in
                if let (lo, a) = previous, t > lo {
                    if profile.calibrated {
                        // A linear ramp in the PDF components need not be
                        // linear after the calibrated conversion to sRGB.
                        let span = zip(a, color).reduce(0.0) { max($0, abs($1.0 - $1.1)) }
                        guard span <= 1 else { throw PDFUnsupported("calibrated gradient range") }
                        let steps = max(1, Int(ceil(span * 128)))
                        for i in 1..<steps {
                            let u = Double(i) / Double(steps)
                            try stop(lo + u * (t - lo), a.indices.map { a[$0] + u * (color[$0] - a[$0]) })
                        }
                    } else if let limits = profile.limits {
                        for u in Self.crossings(a, color, limits) {
                            try stop(lo + u * (t - lo), a.indices.map { a[$0] + u * (color[$0] - a[$0]) })
                        }
                    }
                }
                try stop(t, color)
                previous = (t, color)
            }
        } else {
            try shadingComponents(fields, domain: domain, channels: space.count, stop: stop)
        }
        return stops
    }

    func shadingComponents(_ fields: Dict, domain: [Double], channels: Int,
                           stop: (Double, [Double]) throws -> Void) throws {
        if let functions = list(fields, "Function") {
            try channelShading(functions, domain: domain, channels: channels, stop: stop)
        } else {
            let source = stream(fields, "Function")
            let fields = try require(dict(fields, "Function") ?? source.flatMap { CGPDFStreamGetDictionary($0) },
                                     "shading function")
            try shadingFunction(fields, source: source, domain: domain, channels: channels, stop: stop)
        }
    }

    /// Merge in the source color space, before ICC conversion. At a stitching
    /// boundary emit the left and right limits together across all channels.
    private func channelShading(_ functions: List, domain: [Double], channels: Int,
                                stop: (Double, [Double]) throws -> Void) throws {
        guard CGPDFArrayGetCount(functions) == channels else { throw PDFUnsupported("shading channel count") }
        typealias Sample = (offset: Double, value: Double)
        var ramps = [[Sample]]()
        var offsets = Set<Double>()
        for index in 0..<channels {
            var source: Stream?
            var fields: Dict?
            if CGPDFArrayGetStream(functions, index, &source), let source {
                fields = CGPDFStreamGetDictionary(source)
            } else {
                CGPDFArrayGetDictionary(functions, index, &fields)
            }
            var ramp = [Sample]()
            try shadingFunction(require(fields, "shading channel"), source: source, domain: domain, channels: 1) { t, v in
                guard ramp.count < 16_384, v.count == 1, (0...1).contains(v[0]) else {
                    throw PDFUnsupported("shading channel stop")
                }
                if ramp.count.isMultiple(of: 256) { try Task.checkCancellation() }
                offsets.insert(t)
                guard offsets.count <= 16_384 else { throw PDFUnsupported("shading channel budget") }
                ramp.append((t, v[0]))
            }
            guard ramp.first?.offset == 0, ramp.last?.offset == 1 else { throw PDFUnsupported("shading endpoints") }
            ramps.append(ramp)
        }
        var cursors = [Int](repeating: 0, count: channels)
        for t in offsets.sorted() {
            var left = [Double](), right = [Double]()
            for c in ramps.indices {
                let ramp = ramps[c]
                var i = cursors[c]
                while i < ramp.count && ramp[i].offset < t { i += 1 }
                guard i < ramp.count else { throw PDFUnsupported("shading channel order") }
                if ramp[i].offset == t {
                    left.append(ramp[i].value)
                    while i + 1 < ramp.count && ramp[i + 1].offset == t { i += 1 }
                    right.append(ramp[i].value)
                } else {
                    guard i > 0 else { throw PDFUnsupported("shading channel start") }
                    let a = ramp[i - 1], b = ramp[i]
                    let u = (t - a.offset) / (b.offset - a.offset)
                    let value = a.value + (b.value - a.value) * u
                    left.append(value)
                    right.append(value)
                }
                cursors[c] = i
            }
            try stop(t, left)
            if left != right { try stop(t, right) }
        }
    }

    func shadingFunction(_ fn: Dict, source: Stream?, domain: [Double], channels: Int,
                         stop: (Double, [Double]) throws -> Void) throws {
        if source == nil {
            var budget = 1024
            let limits = (0..<channels).flatMap { _ in [0.0, 1.0] }
            let ramp = try RampFunction(fn, limits: limits, budget: &budget)
            try ramp.emit(0, 1, domain[0], domain[1], stop: stop)
        } else {
            let data = try require(source)
            if try integer(fn, "FunctionType") == 4 {
                try calculatorShading(fn, data, domain: domain, channels: channels, stop: stop)
            } else {
                try Self.sampledShading(data, domain: domain, channels: channels, stop: stop)
            }
        }
    }

    /// Keep output offsets separate from function inputs. A nested Encode
    /// may visit only part of a child domain, in either direction.
    private struct RampFunction {
        enum Body {
            case power([Double], [Double], Double)
            case stitch([RampFunction], [Double])
            case sampled(Stream)
        }
        let bounds: [Double]
        let limits: [Double]
        let body: Body

        init(_ fn: Dict, source: Stream? = nil, limits outer: [Double], depth: Int = 0, budget: inout Int) throws {
            try Task.checkCancellation()
            budget -= 1
            guard depth < 12, budget >= 0 else { throw PDFUnsupported("shading function depth or count") }
            let input = try numbers(list(fn, "Domain"), 2)
            guard input[0] < input[1] else { throw PDFUnsupported("function domain") }
            let channels = outer.count / 2
            var range = outer
            if has(fn, "Range") {
                let local = try numbers(list(fn, "Range"), outer.count)
                for i in stride(from: 0, to: local.count, by: 2) {
                    guard local[i] <= local[i + 1] else { throw PDFUnsupported("function range") }
                    // Clipping to the child first and the parent second can
                    // collapse a disjoint pair of ranges to a constant.
                    for j in i...(i + 1) { range[j] = max(outer[i], min(outer[i + 1], local[j])) }
                }
            }
            limits = range
            let type = try integer(fn, "FunctionType")
            if let source {
                guard type == 0 else { throw PDFUnsupported("stitching stream function") }
                bounds = input
                body = .sampled(source)
                return
            }
            switch type {
            case 2:
                var n: CGFloat = 0
                guard CGPDFDictionaryGetNumber(fn, "N", &n), n > 0, n.isFinite,
                      input[0] >= 0 || n.rounded() == n else { throw PDFUnsupported("exponential shading function") }
                let a = try has(fn, "C0") ? numbers(list(fn, "C0"), channels) : [0.0]
                let b = try has(fn, "C1") ? numbers(list(fn, "C1"), channels) : [1.0]
                guard a.count == channels, b.count == channels else { throw PDFUnsupported("function components") }
                bounds = input
                body = .power(a, b, n)
            case 3:
                let parts = try require(list(fn, "Functions"))
                let count = CGPDFArrayGetCount(parts)
                guard (1...256).contains(count) else { throw PDFUnsupported("shading function count") }
                let cuts = try [input[0]] + numbers(list(fn, "Bounds"), count - 1) + [input[1]]
                let encode = try numbers(list(fn, "Encode"), count * 2)
                var children = [RampFunction]()
                for i in 0..<count {
                    var part: Dict?
                    var stream: Stream?
                    if CGPDFArrayGetStream(parts, i, &stream), let stream {
                        part = CGPDFStreamGetDictionary(stream)
                    } else {
                        CGPDFArrayGetDictionary(parts, i, &part)
                    }
                    guard cuts[i] < cuts[i + 1], let part else { throw PDFUnsupported("stitching function") }
                    children.append(try RampFunction(part, source: stream, limits: range, depth: depth + 1, budget: &budget))
                }
                bounds = cuts
                body = .stitch(children, encode)
            default: throw PDFUnsupported("shading function")
            }
        }

        func emit(_ lo: Double, _ hi: Double, _ start: Double, _ end: Double,
                  stop: (Double, [Double]) throws -> Void) throws {
            let lower = bounds[0], upper = bounds[bounds.count - 1]
            func clipped(_ x: Double) -> Double { min(upper, max(lower, x)) }
            // Include both domain edges to retain constant runs outside the
            // function. Pass exact cut values down to preserve hard edges.
            var cuts = bounds.filter { min(start, end) < $0 && $0 < max(start, end) }
            if start > end { cuts.reverse() }
            var left = lo, x = clipped(start)
            for edge in cuts + [end] {
                let right = edge == end ? hi : lo + (hi - lo) * ((edge - start) / (end - start))
                let y = clipped(edge)
                switch body {
                case .sampled(let stream):
                    try Interpreter.sampledShading(stream, domain: [x, y], channels: limits.count / 2,
                                                   clippedTo: limits) { t, values in
                        try stop(t == 1 ? right : left + t * (right - left), values)
                    }
                case .stitch(let children, let encode):
                    guard let i = bounds.dropLast().lastIndex(where: { $0 <= min(x, y) }) else {
                        throw PDFUnsupported("stitching input")
                    }
                    func mapped(_ value: Double) -> Double {
                        let t = (value - bounds[i]) / (bounds[i + 1] - bounds[i])
                        return (1 - t) * encode[2 * i] + t * encode[2 * i + 1]
                    }
                    try children[i].emit(left, right, mapped(x), mapped(y), stop: stop)
                case .power(let a, let b, let n):
                    try power(a, b, n, x, y, left, right, stop: stop)
                }
                left = right
                x = y
            }
        }

        private func power(_ a: [Double], _ b: [Double], _ n: Double, _ x: Double, _ y: Double,
                           _ lo: Double, _ hi: Double, stop: (Double, [Double]) throws -> Void) throws {
            let steps = n == 1 || x == y ? 1 : 256
            var cuts = Set((0...steps).map { Double($0) / Double(steps) })
            // Preserve saturation plateaus even if the transition is much
            // narrower than a single uniform sampling interval.
            if x != y {
                func cut(_ value: Double) {
                    let t = (value - x) / (y - x)
                    if t > 0 && t < 1 { cuts.insert(t) }
                }
                if n != 1 { cut(0) }
                for c in a.indices where a[c] != b[c] {
                    for limit in limits[(2 * c)...(2 * c + 1)] {
                        let u = (limit - a[c]) / (b[c] - a[c])
                        let root = pow(abs(u), 1 / n)
                        if u >= 0 { cut(root) }
                        if min(x, y) < 0 && (n.truncatingRemainder(dividingBy: 2) == 0 ? u >= 0 : u < 0) {
                            cut(-root)
                        }
                    }
                }
            }
            for t in cuts.sorted() {
                let u = pow((1 - t) * x + t * y, n)
                guard u.isFinite else { throw PDFUnsupported("shading exponent overflow") }
                let values = a.indices.map { c in
                    min(limits[2 * c + 1], max(limits[2 * c], a[c] + (b[c] - a[c]) * u))
                }
                try stop(t == 1 ? hi : lo + t * (hi - lo), values)
            }
        }
    }

    private func calculatorShading(_ fn: Dict, _ data: Stream, domain: [Double], channels: Int,
                                   stop: (Double, [Double]) throws -> Void) throws {
        let input = try numbers(list(fn, "Domain"), 2)
        let limits = try numbers(list(fn, "Range"), 2 * channels)
        guard input[0] < input[1] else { throw PDFUnsupported("calculator domain") }
        for c in 0..<channels {
            let lo = limits[2 * c], hi = limits[2 * c + 1]
            guard lo >= 0, lo <= hi, hi <= 1 else { throw PDFUnsupported("calculator range") }
        }
        let calculator = try PDFCalculator(decoded(data))
        func color(_ t: Double) throws -> [Double] {
            let x = domain[0] + t * (domain[1] - domain[0])
            let result = try calculator.evaluate(min(input[1], max(input[0], x)), outputs: channels,
                                                 budget: &calculatorBudget)
            return result.indices.map { min(limits[2 * $0 + 1], max(limits[2 * $0], result[$0])) }
        }

        // Refine curved segments and conditional transitions. Both the
        // evaluation budget and the gradient stop budget span the whole page.
        func segment(_ lo: Double, _ a: [Double], _ hi: Double, _ b: [Double], depth: Int) throws {
            if depth > 0 {
                let mid = (lo + hi) / 2
                let m = try color(mid)
                if m.indices.contains(where: { abs(m[$0] - (a[$0] + b[$0]) / 2) > 1.0 / 1024 }) {
                    try segment(lo, a, mid, m, depth: depth - 1)
                    try segment(mid, m, hi, b, depth: depth - 1)
                    return
                }
            }
            try stop(hi, b)
        }
        var previous = try color(0)
        try stop(0, previous)
        for i in 1...256 {
            let t = Double(i) / 256
            let next = try color(t)
            try segment(Double(i - 1) / 256, previous, t, next, depth: 12)
            previous = next
        }
    }

    /// Insert stops where an interpolated component enters or leaves its
    /// permitted range. Clamping only the endpoints changes the slope.
    private static func crossings(_ a: [Double], _ b: [Double], _ limits: [Double]) -> [Double] {
        var result = Set<Double>()
        for c in a.indices where a[c] != b[c] {
            for bound in limits[(2 * c)...(2 * c + 1)] {
                let u = (bound - a[c]) / (b[c] - a[c])
                if u > 0 && u < 1 { result.insert(u) }
            }
        }
        return result.sorted()
    }

    private static func sampledShading(_ data: Stream, domain: [Double], channels: Int,
                                       clippedTo parent: [Double]? = nil, stop: (Double, [Double]) throws -> Void) throws {
        let fn = try require(CGPDFStreamGetDictionary(data))
        let bits = try integer(fn, "BitsPerSample")
        let input = try numbers(list(fn, "Domain"), 2)
        let declared = try numbers(list(fn, "Range"), channels * 2)
        let limits = parent ?? declared
        guard try integer(fn, "FunctionType") == 0, [1, 2, 4, 8, 12, 16, 24, 32].contains(bits),
              input[0] < input[1],
              let count = Int(exactly: try numbers(list(fn, "Size"), 1)[0]), (1...16384).contains(count)
        else { throw PDFUnsupported("sampled shading function") }
        let cubic = try PDFSampleAxis.cubic(fn) && count >= 4
        let last = Double(count - 1)
        let encode = try has(fn, "Encode") ? numbers(list(fn, "Encode"), 2) : [0, last]
        let decode = try has(fn, "Decode") ? numbers(list(fn, "Decode"), channels * 2) : declared
        let bytes = try decoded(data)
        guard bytes.count == (count * channels * bits + 7) / 8 else { throw PDFUnsupported("shading samples") }
        let components = 0..<channels
        for c in components {
            guard limits[2*c] >= 0, limits[2*c] <= limits[2*c+1], limits[2*c+1] <= 1 else {
                throw PDFUnsupported("shading range")
            }
        }

        // Split at every change of slope: function domain, sample positions
        // (including clamped Encode endpoints), then per-channel Range limits.
        let span = domain[1] - domain[0], width = input[1] - input[0], delta = encode[1] - encode[0]
        var cuts: Set<Double> = [0, 1]
        func cut(_ x: Double) {
            guard span != 0 else { return }
            let t = (x - domain[0]) / span
            if t > 0 && t < 1 { cuts.insert(t) }
        }
        cut(input[0])
        cut(input[1])
        if delta != 0 {
            for i in 0..<count {
                let u = (Double(i) - encode[0]) / delta
                if u > 0 && u < 1 { cut(input[0] + u * width) }
            }
        }
        func values(_ t: Double) -> [Double] {
            let x = min(input[1], max(input[0], domain[0] + span * t))
            let p = min(last, max(0, encode[0] + delta * ((x - input[0]) / width)))
            let axis = PDFSampleAxis(p, count: count, cubic: cubic)
            return components.map { c in
                let v = axis.interpolate { bytes.pdfSample($0 * channels + c, bits: bits) }
                return decode[2*c] + v * (decode[2*c+1] - decode[2*c])
            }
        }
        func clipped(_ v: [Double]) -> [Double] {
            components.map { min(limits[2*$0+1], max(limits[2*$0], v[$0])) }
        }
        func segment(_ lo: Double, _ a: [Double], _ hi: Double, _ b: [Double], depth: Int) throws {
            if cubic {
                // A symmetric S curve can meet its chord exactly at the midpoint.
                // Bound the deviation with both interior Bezier controls of the
                // residual cubic. Each interval is within one sample cell.
                let third = (hi - lo) / 3
                let p = values(lo + third), q = values(hi - third)
                for c in components {
                    let d1 = p[c] - (2 * a[c] + b[c]) / 3
                    let d2 = q[c] - (a[c] + 2 * b[c]) / 3
                    let error = max(abs(3 * d1 - 1.5 * d2), abs(3 * d2 - 1.5 * d1))
                    if error > 1.0 / 1024 {
                        let mid = (lo + hi) / 2
                        guard depth > 0, lo < mid, mid < hi else { throw PDFUnsupported("sampled shading precision") }
                        let m = values(mid)
                        try segment(lo, a, mid, m, depth: depth - 1)
                        try segment(mid, m, hi, b, depth: depth - 1)
                        return
                    }
                }
            }
            for u in Self.crossings(a, b, limits) {
                try stop(lo + u * (hi - lo), clipped(components.map { a[$0] + u * (b[$0] - a[$0]) }))
            }
            try stop(hi, clipped(b))
        }
        var lo = 0.0, a = values(0)
        try stop(0, clipped(a))
        for hi in cuts.sorted().dropFirst() {
            let b = values(hi)
            try segment(lo, a, hi, b, depth: 16)
            lo = hi
            a = b
        }
    }
}

extension Gradient {
    /// The caller has already intersected the painted geometry with the
    /// retained region. Rebuild the ramp from colors, without source objects.
    func writeShading(to context: CGContext) throws {
        let alpha = try require(stops.first).color.channels.w
        let colors = try stops.map { stop -> CGColor in
            let v = stop.color.channels
            guard v.w == alpha else { throw PDFUnsupported("variable shading opacity") }
            return try GraphicsCG.color(SRGBA(v.x, v.y, v.z))
        }
        let space = try require(CGColorSpace(name: CGColorSpace.sRGB))
        let ramp = try require(CGGradient(colorsSpace: space, colors: colors as CFArray,
                                          locations: stops.map { CGFloat($0.offset) }))
        context.setAlpha(alpha)
        try drawRamp(ramp, in: context)
    }

    /// The restricted print path may only produce pixels. Build a DeviceGray
    /// clip on the destination pixel grid, without a vector PDF intermediate.
    func clipPrintRamp(to output: CGContext, paper: CGRect, bounds: CGRect,
                       opacity: Double, pixels: inout Int) throws {
        let sx = CGFloat(output.width) / paper.width, sy = CGFloat(output.height) / paper.height
        let scale = CGAffineTransform(scaleX: sx, y: sy)
        let box = bounds.intersection(paper).applying(scale).integral
            .intersection(CGRect(x: 0, y: 0, width: output.width, height: output.height))
        guard !box.isEmpty, output.width <= 4096, output.height <= 4096 else {
            throw PDFUnsupported("print mask dimensions")
        }
        let width = Int(box.width), height = Int(box.height)
        pixels -= width * height
        guard pixels >= 0 else { throw PDFUnsupported("print mask pixel budget") }
        let gray = CGColorSpaceCreateDeviceGray()
        let mask = try require(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
            bytesPerRow: 0, space: gray, bitmapInfo: CGImageAlphaInfo.none.rawValue), "print mask bitmap")
        // These are coverage values. CGColor(gray:alpha:) would convert
        // generic gray to device gray and change the mask's opacity.
        var samples = [CGFloat]()
        samples.reserveCapacity(2 * stops.count)
        for stop in stops {
            let v = stop.color.channels
            samples.append((0.30 * v.x + 0.59 * v.y + 0.11 * v.z) * v.w * opacity)
            samples.append(1)
        }
        let ramp = try require(CGGradient(colorSpace: gray, colorComponents: samples,
                                          locations: stops.map { CGFloat($0.offset) }, count: stops.count))
        // The destination already flips page coordinates. The clip image
        // receives that same flip when drawn into the page-space rectangle.
        mask.translateBy(x: -box.minX, y: -box.minY)
        mask.concatenate(scale)
        try drawRamp(ramp, in: mask)
        output.clip(to: box.applying(scale.inverted()), mask: try require(mask.makeImage(), "print mask"))
    }

    private func drawRamp(_ ramp: CGGradient, in context: CGContext) throws {
        context.concatenate(try GraphicsCG.transform(toUser))
        let options: CGGradientDrawingOptions = [.drawsBeforeStartLocation, .drawsAfterEndLocation]
        switch geometry {
        case .linear(let a, let b):
            context.drawLinearGradient(ramp, start: CGPoint(x: a.x, y: a.y),
                                        end: CGPoint(x: b.x, y: b.y), options: options)
        case .radial(let b, let r1, let a, let r0):
            context.drawRadialGradient(ramp, startCenter: CGPoint(x: a.x, y: a.y), startRadius: r0,
                                        endCenter: CGPoint(x: b.x, y: b.y), endRadius: r1, options: options)
        case .sweep: throw PDFUnsupported("sweep shading")
        }
    }
}
