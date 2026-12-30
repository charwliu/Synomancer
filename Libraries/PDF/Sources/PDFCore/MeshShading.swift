import Accelerate
import CoreGraphics
import Foundation
import GraphicsCore
import GraphicsCoreCG

private struct MeshVertex {
    let point: CGPoint
    let components: SIMD4<Double>
}

extension Interpreter {
    /// Decode Gouraud and patch meshes. Each vertex or patch begins at
    /// a byte boundary even when its coordinates and colors are bit-packed.
    func meshShading(_ source: ResourceStream, fields: ResourceDict, type: Int, space: PaintSpace, opacity: Double) throws {
        let channels = space.count
        let limits: [Double]?
        if case .profile(let profile) = space { limits = profile.limits } else { limits = nil }
        guard [1, 3, 4].contains(channels) else { throw PDFUnsupported("mesh color space") }
        let hasFunction = has(fields, "Function")
        let inputs = hasFunction ? 1 : channels
        let coordinate = try integer(fields, "BitsPerCoordinate")
        let component = try integer(fields, "BitsPerComponent")
        let flag = type != 5 ? try integer(fields, "BitsPerFlag") : 0
        let columns = type == 5 ? try integer(fields, "VerticesPerRow") : 0
        guard [1, 2, 4, 8, 12, 16, 24, 32].contains(coordinate), [1, 2, 4, 8, 12, 16].contains(component),
              type != 5 ? [2, 4, 8].contains(flag) : columns >= 2 else {
            throw PDFUnsupported("mesh parameters")
        }
        let ranges = try numbers(list(fields, "Decode"), 4 + 2 * inputs)
        let ramp = hasFunction ? try meshRamp(fields, channels: channels) : nil
        let stride = (flag + 2 * coordinate + component * inputs + 7) / 8
        let data = try decoded(source)
        var cursor = 0
        func read(_ bits: Int) -> Int {
            let end = (cursor + bits + 7) / 8
            var word = 0
            for i in (cursor / 8)..<end { word = word * 256 + Int(data[data.startIndex + i]) }
            cursor += bits
            return (word >> (8 * end - cursor)) & ((1 << bits) - 1)
        }
        func number(_ bits: Int, _ index: Int) -> Double {
            let fraction = Double(read(bits)) / Double((1 << bits) - 1)
            return ranges[index] + fraction * (ranges[index + 1] - ranges[index])
        }
        var vertices = [MeshVertex]()
        var triangles = [SIMD3<Int>]()
        var bounds = CGRect.null
        func point() throws -> CGPoint {
            let point = CGPoint(x: number(coordinate, 0), y: number(coordinate, 2)).applying(state.ctm)
            guard abs(point.x) < 1e9, abs(point.y) < 1e9 else { throw PDFUnsupported("mesh coordinate") }
            return point
        }
        func color() -> SIMD4<Double> {
            var values = SIMD4<Double>.zero
            for i in 0..<inputs { values[i] = number(component, 4 + 2 * i) }
            return values
        }
        if type >= 6 {
            var group = [MeshPatch]()
            func flush() throws {
                guard !group.isEmpty else { return }
                let steps = group.map { $0.subdivisions(scale: scale) }.max() ?? 1
                let count = group.count * (steps + 1) * (steps + 1)
                guard count <= 262_144 - meshVertices else { throw PDFUnsupported("patch mesh vertex budget") }
                meshVertices += count
                for patch in group {
                    try Task.checkCancellation()
                    patch.append(steps, vertices: &vertices, triangles: &triangles, bounds: &bounds)
                }
                group.removeAll(keepingCapacity: true)
            }
            let total = data.count * 8
            let controls = type == 6 ? 12 : 16
            while cursor < total {
                guard cursor + flag <= total else { throw PDFUnsupported("mesh patch flag") }
                let reuse = read(flag) & 3
                var points = [SIMD2<Double>](), colors = [SIMD4<Double>]()
                if reuse == 0 {
                    try flush()
                } else {
                    guard let previous = group.last else { throw PDFUnsupported("missing mesh patch edge") }
                    for i in 0..<4 { points.append(previous.edge[(3 * reuse + i) % 12]) }
                    colors = [previous.colors[reuse], previous.colors[(reuse + 1) % 4]]
                }
                let needed = (controls - points.count) * 2 * coordinate + (4 - colors.count) * component * inputs
                guard cursor + needed <= total, group.count < 16384 else { throw PDFUnsupported("mesh patch data") }
                while points.count < controls {
                    let p = try point()
                    points.append(SIMD2(p.x, p.y))
                }
                while colors.count < 4 { colors.append(color()) }
                group.append(MeshPatch(edge: points, colors: colors))
                cursor = (cursor + 7) / 8 * 8
            }
            guard !group.isEmpty else { throw PDFUnsupported("empty mesh patch stream") }
            try flush()
        } else {
            let count = data.count / stride
            guard count >= 3, count <= 262_144 - meshVertices, data.count == count * stride,
                  type == 4 || (columns <= count / 2 && count.isMultiple(of: columns)) else {
                throw PDFUnsupported("mesh vertex count")
            }
            meshVertices += count
            var pending = 0
            for i in 0..<count {
                if i.isMultiple(of: 1024) { try Task.checkCancellation() }
                cursor = stride * i * 8
                let reuse = flag == 0 ? 0 : read(flag) & 3
                let point = try point()
                let color = color()
                vertices.append(MeshVertex(point: point, components: color))
                bounds = bounds.union(CGRect(origin: point, size: .zero))
                if type == 5 {
                    if i >= columns && !i.isMultiple(of: columns) {
                        triangles.append(SIMD3(i - columns - 1, i - columns, i - 1))
                        triangles.append(SIMD3(i - columns, i - 1, i))
                    }
                } else if pending > 0 {
                    pending -= 1
                    if pending == 0 { triangles.append(SIMD3(i - 2, i - 1, i)) }
                } else if reuse == 0 {
                    pending = 2
                } else {
                    guard let previous = triangles.last, reuse != 3 else { throw PDFUnsupported("mesh edge flag") }
                    triangles.append(SIMD3(reuse == 1 ? previous.y : previous.x, previous.z, i))
                }
            }
            guard pending == 0 else { throw PDFUnsupported("incomplete mesh triangle") }
        }
        bounds = bounds.intersection(pageRect)
        var box: CGRect?
        if has(fields, "BBox") {
            let b = try numbers(list(fields, "BBox"), 4)
            let rect = CGRect(x: b[0], y: b[1], width: b[2] - b[0], height: b[3] - b[1]).standardized
            bounds = bounds.intersection(rect.applying(state.ctm))
            box = rect
        }
        guard !bounds.isEmpty else { return }
        let (grid, sx, sy) = try shadingGrid(bounds)
        let width = Int(grid.width), height = Int(grid.height)
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        var coverage = channels == 4 ? [UInt8](repeating: 0, count: width * height) : []
        let inverse = state.ctm.inverted()
        func cross(_ a: SIMD2<Double>, _ b: SIMD2<Double>) -> Double { a.x * b.y - a.y * b.x }
        func position(_ v: MeshVertex) -> SIMD2<Double> {
            SIMD2(v.point.x * sx - grid.minX, v.point.y * sy - grid.minY)
        }
        // One common pixel grid makes shared edges watertight. The last
        // triangle wins in areas of overlap, before applying fill opacity.
        for triangle in triangles {
            try Task.checkCancellation()
            let a = vertices[triangle.x], b = vertices[triangle.y], c = vertices[triangle.z]
            let p = position(a), q = position(b), r = position(c)
            let u = q - p, v = r - p, area = cross(u, v)
            guard area.isFinite, abs(area) > 1e-12 else { continue }
            let x0 = max(0, floor(min(p.x, q.x, r.x))), x1 = min(grid.width, ceil(max(p.x, q.x, r.x)))
            let y0 = max(0, floor(min(p.y, q.y, r.y))), y1 = min(grid.height, ceil(max(p.y, q.y, r.y)))
            guard x1 > x0, y1 > y0 else { continue }
            meshPixelBudget -= Int(x1 - x0) * Int(y1 - y0)
            guard meshPixelBudget >= 0 else { throw PDFUnsupported("mesh coverage budget") }
            for y in Int(y0)..<Int(y1) {
                if y.isMultiple(of: 256) { try Task.checkCancellation() }
                for x in Int(x0)..<Int(x1) {
                    let center = SIMD2(Double(x) + 0.5, Double(y) + 0.5)
                    let d = center - p
                    let s = cross(d, v) / area, t = cross(u, d) / area
                    guard s >= -1e-10, t >= -1e-10, s + t <= 1 + 1e-10 else { continue }
                    if let box {
                        let point = CGPoint(x: (center.x + grid.minX) / sx, y: (center.y + grid.minY) / sy)
                        guard box.contains(point.applying(inverse)) else { continue }
                    }
                    let value = a.components + (b.components - a.components) * s + (c.components - a.components) * t
                    let color = ramp?.evaluate(value.x) ?? value
                    let offset = 4 * (y * width + x)
                    for i in 0..<channels {
                        let low = limits?[2 * i] ?? 0, high = limits?[2 * i + 1] ?? 1
                        pixels[offset + i] = UInt8((min(high, max(low, color[i])) * 255).rounded())
                    }
                    if channels == 4 { coverage[offset / 4] = 255 }
                    else {
                        if channels == 1 {
                            pixels[offset + 1] = pixels[offset]
                            pixels[offset + 2] = pixels[offset]
                        }
                        pixels[offset + 3] = 255
                    }
                }
            }
        }
        if case .profile(let profile) = space {
            try convertMesh(&pixels, coverage: coverage, profile: profile.space)
        }
        try appendShading(pixels, grid: grid, sx: sx, sy: sy, opacity: opacity)
    }

    /// Non-nested PDF radial gradients may cross a pixel twice. A pad
    /// gradient cannot represent the first crossing when the second lies
    /// beyond an unextended endpoint. Sample just the affected page region.
    func sweptCircles(_ coords: [Double], bounds: CGRect, before: Bool, after: Bool,
                      stops: [ColorStop], opacity: Double) throws {
        let x0 = coords[0], y0 = coords[1], r0 = coords[2]
        let dx = coords[3] - x0, dy = coords[4] - y0, dr = coords[5] - r0
        let a = dx * dx + dy * dy - dr * dr
        var region = bounds
        if !before && !after {
            let r1 = coords[5]
            let left = min(x0 - r0, coords[3] - r1), top = min(y0 - r0, coords[4] - r1)
            let right = max(x0 + r0, coords[3] + r1), bottom = max(y0 + r0, coords[4] + r1)
            region = region.intersection(CGRect(x: left, y: top, width: right - left, height: bottom - top))
        }
        guard !region.isEmpty else { return }
        let page = region.applying(state.ctm).intersection(pageRect)
        guard !page.isEmpty else { return }
        let (grid, sx, sy) = try shadingGrid(page)
        let width = Int(grid.width), height = Int(grid.height)
        meshPixelBudget -= width * height
        guard meshPixelBudget >= 0 else { throw PDFUnsupported("radial coverage budget") }
        let ramp = PDFColorRamp(low: 0, high: 1, stops: stops.map { ($0.offset, $0.color.channels) })
        let inverse = state.ctm.inverted()
        func valid(_ t: Double) -> Bool {
            t.isFinite && (before || t >= 0) && (after || t <= 1) && r0 + t * dr >= 0
        }
        func parameter(_ x: Double, _ y: Double) -> Double? {
            // |p - t*d|² = (r0 + t*dr)², or a*t² - 2*b*t + c = 0.
            let b = x * dx + y * dy + r0 * dr
            let c = x * x + y * y - r0 * r0
            if a == 0 {
                if b == 0 { return c == 0 ? 1 : nil }
                let t = c / (2 * b)
                return valid(t) ? t : nil
            }
            let discriminant = b * b - a * c
            guard discriminant >= 0 else { return nil }
            let q = b + copysign(sqrt(discriminant), b)
            let u = q / a, v = q == 0 ? u : c / q
            let last = max(u, v), first = min(u, v)
            if valid(last) { return last }
            return valid(first) ? first : nil
        }
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        for row in 0..<height {
            try Task.checkCancellation()
            let y = (grid.minY + Double(row) + 0.5) / sy
            for column in 0..<width {
                let x = (grid.minX + Double(column) + 0.5) / sx
                let p = CGPoint(x: x, y: y).applying(inverse)
                guard region.contains(p), let t = parameter(p.x - x0, p.y - y0) else { continue }
                let color = ramp.evaluate(t)
                let index = 4 * (row * width + column)
                for i in 0..<3 { pixels[index + i] = UInt8(clamping: Int((255 * color[i]).rounded())) }
                pixels[index + 3] = 255
            }
        }
        try appendShading(pixels, grid: grid, sx: sx, sy: sy, opacity: opacity)
    }

    func shadingGrid(_ bounds: CGRect) throws -> (CGRect, Double, Double) {
        let sx = scale?.width ?? 2, sy = scale?.height ?? 2
        let grid = bounds.applying(CGAffineTransform(scaleX: sx, y: sy)).integral
        guard sx > 0, sy > 0, grid.width > 0, grid.height > 0,
              grid.width * grid.height <= Double(((64 << 20) - imageBytes) / 4) else {
            throw PDFUnsupported("shading image budget")
        }
        return (grid, sx, sy)
    }

    func appendShading(_ pixels: [UInt8], grid: CGRect, sx: Double, sy: Double, opacity: Double) throws {
        let width = Int(grid.width), height = Int(grid.height)
        imageBytes += pixels.count
        let id = try ImageID(scope: scope, key: String(images.count), revision: 0)
        images.append(try ImageResource(id: id, width: width, height: height, rowBytes: width * 4,
                                        format: .premultipliedRGBA8, space: .sRGB, orientation: .up, bytes: pixels))
        let placement = CGAffineTransform(a: grid.width / sx, b: 0, c: 0, d: grid.height / sy,
                                          tx: grid.minX / sx, ty: grid.minY / sy)
        try appendPaint(.image(id, try GraphicsCG.transform(placement), true), opacity: opacity)
    }

    private func meshRamp(_ fields: ResourceDict, channels: Int) throws -> PDFColorRamp {
        var first: ResourceDict?
        var source: ResourceStream?
        if let array = list(fields, "Function") {
            guard resourceCount(array) == channels else { throw PDFUnsupported("mesh function count") }
            if !resourceStream(array, 0, &source) { resourceDictionary(array, 0, &first) }
        } else {
            source = stream(fields, "Function")
            first = dict(fields, "Function")
        }
        let function = try require(first ?? source.flatMap { resourceDictionary($0) }, "mesh function")
        let domain = try numbers(list(function, "Domain"), 2)
        guard domain[1] > domain[0] else { throw PDFUnsupported("mesh function domain") }
        return try colorRamp(domain: domain, channels: channels) { stop in
            try shadingComponents(fields, domain: domain, channels: channels, stop: stop)
        }
    }

    func colorRamp(domain: [Double], channels: Int,
                   emit: ((_ t: Double, _ values: [Double]) throws -> Void) throws -> Void) throws -> PDFColorRamp {
        var ramp = PDFColorRamp(low: domain[0], high: domain[1])
        try emit { t, values in
            shadingStops += 1
            if shadingStops.isMultiple(of: 256) { try Task.checkCancellation() }
            guard shadingStops <= 262_144, ramp.stops.count < 16_384, values.count == channels,
                  values.allSatisfy({ $0.isFinite }) else { throw PDFUnsupported("color function stops") }
            var sample = SIMD4<Double>.zero
            for i in values.indices { sample[i] = values[i] }
            ramp.stops.append((t, sample))
        }
        guard ramp.stops.first?.offset == 0, ramp.stops.last?.offset == 1 else {
            throw PDFUnsupported("color function endpoints")
        }
        return ramp
    }

    /// Convert interpolated source components in bounded batches. The fourth
    /// slot holds K for CMYK, so those pixels have separate coverage.
    func convertMesh(_ pixels: inout [UInt8], coverage: [UInt8], profile: CGColorSpace) throws {
        let channels = profile.numberOfComponents
        guard let rgb = CGColorSpace(name: CGColorSpace.sRGB),
              var target = vImage_CGImageFormat(bitsPerComponent: 8, bitsPerPixel: 32, colorSpace: rgb,
                  bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue))
        else { throw PDFUnsupported("mesh conversion target") }
        target.renderingIntent = state.intent
        for start in stride(from: 0, to: pixels.count / 4, by: 8192) {
            try Task.checkCancellation()
            let count = min(8192, pixels.count / 4 - start)
            var samples = Data(count: count * channels)
            for i in 0..<count {
                for c in 0..<channels { samples[i * channels + c] = pixels[4 * (start + i) + c] }
            }
            guard let provider = CGDataProvider(data: samples as CFData),
                  let input = CGImage(width: count, height: 1, bitsPerComponent: 8, bitsPerPixel: channels * 8,
                    bytesPerRow: count * channels, space: profile, bitmapInfo: [], provider: provider,
                    decode: nil, shouldInterpolate: false, intent: state.intent)
            else { throw PDFUnsupported("mesh color samples") }
            var rgba = [UInt8](repeating: 0, count: count * 4)
            try rgba.withUnsafeMutableBytes { ptr in
                var buffer = vImage_Buffer(data: ptr.baseAddress, height: 1, width: vImagePixelCount(count), rowBytes: count * 4)
                guard vImageBuffer_InitWithCGImage(&buffer, &target, nil, input, vImage_Flags(kvImageNoAllocate)) == kvImageNoError
                else { throw PDFUnsupported("mesh color conversion") }
            }
            for i in 0..<count {
                let offset = (start + i) * 4
                guard (channels == 4 ? coverage[start + i] : pixels[offset + 3]) != 0 else { continue }
                for c in 0..<4 { pixels[offset + c] = rgba[4 * i + c] }
            }
        }
    }
}

struct PDFColorRamp {
    let low, high: Double
    var stops = [(offset: Double, value: SIMD4<Double>)]()

    func evaluate(_ x: Double) -> SIMD4<Double> {
        let t = min(1, max(0, (x - low) / (high - low)))
        var i = 0, end = stops.count
        while i + 1 < end {
            let mid = (i + end) / 2
            if stops[mid].offset <= t { i = mid } else { end = mid }
        }
        let a = stops[i]
        guard end < stops.count else { return a.value }
        let b = stops[end]
        return a.value + (b.value - a.value) * ((t - a.offset) / (b.offset - a.offset))
    }
}

/// The first twelve control points follow the perimeter in PDF order.
/// A tensor patch supplies the four interior points in the same winding.
private struct MeshPatch {
    let edge: [SIMD2<Double>]
    let colors: [SIMD4<Double>]

    private func boundary(_ row: Int, _ column: Int) -> SIMD2<Double> {
        if row == 0 { return edge[column] }
        if row == 3 { return edge[9 - column] }
        return edge[column == 0 ? 12 - row : 3 + row]
    }

    private func control(_ row: Int, _ column: Int) -> SIMD2<Double> {
        guard (1...2).contains(row), (1...2).contains(column) else { return boundary(row, column) }
        if edge.count == 16 { return edge[row == 1 ? 11 + column : 16 - column] }
        // Coons blend of opposing boundary curves, subtracting the
        // bilinear corner surface counted by both pairs of boundaries.
        let u = Double(column) / 3, v = Double(row) / 3
        let top = edge[0] * (1 - u) + edge[3] * u
        let bottom = edge[9] * (1 - u) + edge[6] * u
        let leftRight = boundary(row, 0) * (1 - u) + boundary(row, 3) * u
        let topCorrection = (boundary(0, column) - top) * (1 - v)
        let bottomCorrection = (boundary(3, column) - bottom) * v
        return leftRight + topCorrection + bottomCorrection
    }

    /// Use one subdivision count for connected patches so their shared
    /// cubic edges have identical sample positions, including reversed edges.
    func subdivisions(scale: CGSize?) -> Int {
        let pixels = SIMD2(Double(scale?.width ?? 2), Double(scale?.height ?? 2))
        var deviation = 0.0
        for i in 0...3 {
            for j in 0...3 {
                let u = Double(j) / 3, v = Double(i) / 3
                let top = edge[0] * (1 - u) + edge[3] * u
                let bottom = edge[9] * (1 - u) + edge[6] * u
                let delta = (control(i, j) - (top * (1 - v) + bottom * v)) * pixels
                deviation = max(deviation, abs(delta.x), abs(delta.y))
            }
        }
        let twist = (edge[0] - edge[3] + edge[6] - edge[9]) * pixels
        let mix = colors[0] - colors[1] + colors[2] - colors[3]
        var n = 2
        let error = max(8 * deviation, abs(twist.x), abs(twist.y), 128 * max(abs(mix.x), abs(mix.y), abs(mix.z), abs(mix.w)))
        while n < 128 && Double(n * n) < error { n *= 2 }
        return n
    }

    func append(_ steps: Int, vertices: inout [MeshVertex], triangles: inout [SIMD3<Int>], bounds: inout CGRect) {
        let net = (0..<16).map { control($0 / 4, $0 % 4) }
        let weights = (0...steps).map { i -> SIMD4<Double> in
            let t = Double(i) / Double(steps), s = 1 - t
            return SIMD4(s*s*s, 3*t*s*s, 3*s*t*t, t*t*t)
        }
        for i in 0...steps {
            let v = Double(i) / Double(steps)
            let left = colors[0] * (1 - v) + colors[3] * v
            let right = colors[1] * (1 - v) + colors[2] * v
            var row = [SIMD2<Double>](repeating: .zero, count: 4)
            for k in 0..<16 { row[k % 4] += net[k] * weights[i][k / 4] }
            for j in 0...steps {
                let u = Double(j) / Double(steps)
                var xy = SIMD2<Double>.zero
                for k in 0..<4 { xy += row[k] * weights[j][k] }
                let point = CGPoint(x: xy.x, y: xy.y)
                bounds = bounds.union(CGRect(origin: point, size: .zero))
                let index = vertices.count
                vertices.append(MeshVertex(point: point, components: left * (1 - u) + right * u))
                if i > 0 && j > 0 {
                    let above = index - steps - 1
                    triangles.append(SIMD3(above - 1, above, index - 1))
                    triangles.append(SIMD3(above, index - 1, index))
                }
            }
        }
    }
}
