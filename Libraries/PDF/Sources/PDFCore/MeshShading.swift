import CoreGraphics
import Foundation
import GraphicsCore
import GraphicsCoreCG

private struct MeshVertex {
    let point: CGPoint
    let rgb: SIMD3<Double>
}

extension Interpreter {
    /// Decode Gouraud and patch meshes. Each vertex or patch begins at
    /// a byte boundary even when its coordinates and colors are bit-packed.
    func meshShading(_ source: Stream, fields: Dict, type: Int, space: PaintSpace, opacity: Double) throws {
        switch space {
        case .gray, .rgb: break
        case .profile: throw PDFUnsupported("mesh color space")
        }
        let coordinate = try integer(fields, "BitsPerCoordinate")
        let component = try integer(fields, "BitsPerComponent")
        let flag = type != 5 ? try integer(fields, "BitsPerFlag") : 0
        let columns = type == 5 ? try integer(fields, "VerticesPerRow") : 0
        guard [1, 2, 4, 8, 12, 16, 24, 32].contains(coordinate), [1, 2, 4, 8, 12, 16].contains(component),
              type != 5 ? [2, 4, 8].contains(flag) : columns >= 2, !has(fields, "Function") else {
            throw PDFUnsupported("mesh parameters")
        }
        let ranges = try numbers(list(fields, "Decode"), 4 + 2 * space.count)
        let stride = (flag + 2 * coordinate + component * space.count + 7) / 8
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
        func channel(_ index: Int) -> Double { min(1, max(0, number(component, index))) }
        var vertices = [MeshVertex]()
        var triangles = [SIMD3<Int>]()
        var bounds = CGRect.null
        func point() throws -> CGPoint {
            let point = CGPoint(x: number(coordinate, 0), y: number(coordinate, 2)).applying(state.ctm)
            guard abs(point.x) < 1e9, abs(point.y) < 1e9 else { throw PDFUnsupported("mesh coordinate") }
            return point
        }
        func color() -> SIMD3<Double> {
            let red = channel(4)
            return space.count == 1 ? SIMD3(repeating: red) : SIMD3(red, channel(6), channel(8))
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
                var points = [SIMD2<Double>](), colors = [SIMD3<Double>]()
                if reuse == 0 {
                    try flush()
                } else {
                    guard let previous = group.last else { throw PDFUnsupported("missing mesh patch edge") }
                    for i in 0..<4 { points.append(previous.edge[(3 * reuse + i) % 12]) }
                    colors = [previous.colors[reuse], previous.colors[(reuse + 1) % 4]]
                }
                let needed = (controls - points.count) * 2 * coordinate + (4 - colors.count) * component * space.count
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
                vertices.append(MeshVertex(point: point, rgb: color))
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
        let sx = scale?.width ?? 2, sy = scale?.height ?? 2
        let grid = bounds.applying(CGAffineTransform(scaleX: sx, y: sy)).integral
        guard sx > 0, sy > 0, grid.width > 0, grid.height > 0,
              grid.width * grid.height <= Double(((64 << 20) - imageBytes) / 4) else {
            throw PDFUnsupported("mesh image budget")
        }
        let width = Int(grid.width), height = Int(grid.height)
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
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
                    let color = a.rgb + (b.rgb - a.rgb) * s + (c.rgb - a.rgb) * t
                    let offset = 4 * (y * width + x)
                    for i in 0..<3 { pixels[offset + i] = UInt8(clamping: Int((color[i] * 255).rounded())) }
                    pixels[offset + 3] = 255
                }
            }
        }
        imageBytes += pixels.count
        let id = try ImageID(scope: scope, key: String(images.count), revision: 0)
        images.append(try ImageResource(id: id, width: width, height: height, rowBytes: width * 4,
                                        format: .premultipliedRGBA8, space: .sRGB, orientation: .up, bytes: pixels))
        let placement = CGAffineTransform(a: grid.width / sx, b: 0, c: 0, d: grid.height / sy,
                                          tx: grid.minX / sx, ty: grid.minY / sy)
        try appendPaint(.image(id, try GraphicsCG.transform(placement), true), opacity: opacity)
    }
}

/// The first twelve control points follow the perimeter in PDF order.
/// A tensor patch supplies the four interior points in the same winding.
private struct MeshPatch {
    let edge: [SIMD2<Double>]
    let colors: [SIMD3<Double>]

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
        let error = max(8 * deviation, abs(twist.x), abs(twist.y), 128 * max(abs(mix.x), abs(mix.y), abs(mix.z)))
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
                vertices.append(MeshVertex(point: point, rgb: left * (1 - u) + right * u))
                if i > 0 && j > 0 {
                    let above = index - steps - 1
                    triangles.append(SIMD3(above - 1, above, index - 1))
                    triangles.append(SIMD3(above, index - 1, index))
                }
            }
        }
    }
}
