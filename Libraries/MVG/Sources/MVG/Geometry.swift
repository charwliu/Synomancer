@_spi(Rendering) import struct GraphicsCore.StrokeStyle
import enum GraphicsCore.LineCap
import struct GraphicsCore.Affine2D
import struct GraphicsCore.Rect2D
import enum GraphicsCore.PathElement2D
import enum GraphicsCore.ResourceError
import struct GraphicsCore.Point2D
import Foundation

extension Array where Element == PathElement2D {
    package func transformed(by matrix: Affine2D) -> Self {
        guard !matrix.isIdentity else { return self }
        return map { element in
            switch element {
            case .move(let p): return .move(matrix.mapPoint(p))
            case .line(let p): return .line(matrix.mapPoint(p))
            case .quad(let a, let b): return .quad(matrix.mapPoint(a), matrix.mapPoint(b))
            case .cubic(let a, let b, let c): return .cubic(matrix.mapPoint(a), matrix.mapPoint(b), matrix.mapPoint(c))
            case .close: return .close
            }
        }
    }
}

extension Rect2D {
    var validMVGRect: Bool {
        !isNull && size.width > 0 && size.height > 0 &&
        [minX, minY, maxX, maxY].allSatisfy(\.isFinite)
    }

    var mvgPath: [PathElement2D] {
        [.move(.init(minX, minY)), .line(.init(maxX, minY)),
         .line(.init(maxX, maxY)), .line(.init(minX, maxY)), .close]
    }
}

extension Point2D {
    init(_ x: Double, _ y: Double) { self.init(x: x, y: y) }
    static var zero: Self { .init(0, 0) }
    static func + (l: Self, r: Self) -> Self { .init(l.x + r.x, l.y + r.y) }
    static func - (l: Self, r: Self) -> Self { .init(l.x - r.x, l.y - r.y) }
    static func * (l: Self, r: Double) -> Self { .init(l.x * r, l.y * r) }
    static func * (l: Self, r: Self) -> Self { .init(l.x * r.x, l.y * r.y) }
    static func / (l: Self, r: Double) -> Self { .init(l.x / r, l.y / r) }
    var finitePoint: Bool { x.isFinite && y.isFinite }
}

extension RGBA {
    var validMVGColor: Bool {
        value.x.isFinite && value.y.isFinite && value.z.isFinite && (0...1).contains(value.w)
    }
}

extension StrokeStyle {
    func validate() throws {
        guard width.isFinite, width > 0, (1...65504).contains(miterLimit),
              phase.isFinite, dash.allSatisfy({ $0.isFinite && $0 >= 0 }),
              dash.isEmpty || dash.contains(where: { $0 > 0 }) else { throw MVGError.invalidGeometry }
    }
}

extension RasterBrush {
    var isImage: Bool {
        if case .image = self { return true }
        return false
    }

    func validate() throws {
        func check(_ gradient: Gradient) throws {
            var last: Double = 0
            guard !gradient.stops.isEmpty else { throw MVGError.invalidResource }
            for stop in gradient.stops {
                guard (last...1).contains(stop.offset), stop.color.validMVGColor
                else { throw MVGError.invalidResource }
                last = stop.offset
            }
        }
        switch self {
        case .solid(let color):
            guard color.validMVGColor else { throw MVGError.invalidResource }
        case .linear(let g, let p, let q):
            guard p.finitePoint, q.finitePoint, p != q else { throw MVGError.invalidGeometry }
            try check(g)
        case .radial(let g, let p, let radius):
            guard p.finitePoint, radius.isFinite, radius > 0 else { throw MVGError.invalidGeometry }
            try check(g)
        case .sweep(let g, let p, let start, let end):
            guard p.finitePoint, start.isFinite, end.isFinite, start != end else { throw MVGError.invalidGeometry }
            try check(g)
        case .image(_, let transform, _):
            _ = try transform.checked()
        }
    }
}

/// The control hull bounds every Bézier segment, including extrema between endpoints.
struct RecordedPath: Sendable {
    let path: [PathElement2D]
    let bounds: Rect2D

    // Flattening a curve for stroke expansion does not turn it into
    // integer-aligned line art for the coverage tie resolver.
    let flattenedCurve: Bool

    let circularDash: Bool

    init(_ path: [PathElement2D], flattenedCurve: Bool = false, circularDash: Bool = false) throws {
        self.circularDash = circularDash
        self.flattenedCurve = flattenedCurve
        var low = Point2D(.infinity, .infinity)
        var high = Point2D(-.infinity, -.infinity)
        func include(_ p: Point2D) throws {
            guard p.finitePoint else { throw MVGError.invalidGeometry }
            low = .init(min(low.x, p.x), min(low.y, p.y))
            high = .init(max(high.x, p.x), max(high.y, p.y))
        }
        if let first = path.first {
            guard case .move = first else { throw MVGError.invalidGeometry }
        }
        for element in path {
            switch element {
            case .move(let p), .line(let p): try include(p)
            case .quad(let p, let q): try include(p); try include(q)
            case .cubic(let p, let q, let r): try include(p); try include(q); try include(r)
            case .close: break
            }
        }
        self.path = path
        if path.isEmpty { bounds = .null } else {
            let size = high - low
            guard size.finitePoint else { throw MVGError.invalidGeometry }
            bounds = Rect2D(x: low.x, y: low.y, width: size.x, height: size.y)
        }
    }
}

extension RecordedPath {
    func applying(_ matrix: Affine2D) throws -> RecordedPath {
        guard !matrix.isIdentity else { return self }
        return try RecordedPath(path.transformed(by: matrix), flattenedCurve: flattenedCurve, circularDash: circularDash)
    }
}

// Expand the complete double-precision path before tile localization. Starting
// a dash sequence at the tile edge changes its phase when scrolling.
extension RecordedPath {
    func dashed(_ style: StrokeStyle) throws -> RecordedPath {
        guard !style.dash.isEmpty else { return self }
        let period = style.dash.reduce(0, +)
        guard period.isFinite, period > 0, style.dash.count <= 4096 else { throw MVGError.capacityExceeded }
        var length = 0.0, start = Point2D.zero, last = Point2D.zero
        var subpaths = 0
        func advance(_ p: Point2D) {
            length += hypot(p.x - last.x, p.y - last.y)
            last = p
        }
        for item in path {
            switch item {
            case .move(let p): start = p; last = p; subpaths += 1
            case .line(let p): advance(p)
            case .quad(let p, let q): advance(p); advance(q)
            case .cubic(let p, let q, let r): advance(p); advance(q); advance(r)
            case .close: advance(start)
            }
        }
        // Every subpath restarts the pattern, even for very short segments.
        guard (length / period + Double(subpaths)) * Double(style.dash.count) <= 500_000
        else { throw MVGError.capacityExceeded }
        do { return try Self(style.dashedPath(path)) }
        catch ResourceError.limitExceeded { throw MVGError.capacityExceeded }
    }

    private var hasPointContour: Bool {
        var start = Point2D.zero
        var segment = false, moved = false
        for item in path {
            switch item {
            case .move, .close:
                if segment && !moved { return true }
                if case .move(let p) = item { start = p }
                segment = false
                moved = false
                continue
            case .line(let p): moved = moved || p != start
            case .quad(let a, let b): moved = moved || a != start || b != start
            case .cubic(let a, let b, let c): moved = moved || a != start || b != start || c != start
            }
            segment = true
        }
        return segment && !moved
    }

    // A directionless square needs pen-space axes. Resolve it before a tile's
    // Float translation can give coincident cubic controls a spurious tangent.
    func squarePointOutline(_ style: StrokeStyle) throws -> RecordedPath? {
        guard style.startCap == .square, style.endCap == .square, style.dash.isEmpty,
              hasPointContour else { return nil }
        return try stroked(style)
    }

    // A chord at a dash break tilts a butt cap by half the chord angle.
    // Measure canonical circles on an unrolled circumference instead and
    // connect concentric arcs along radii at the exact dash boundaries.
    private func circularDashes(_ style: StrokeStyle) throws -> RecordedPath? {
        guard !style.dash.isEmpty, style.startCap == .butt, style.endCap == .butt,
              path.count == 6, case .move(let start) = path[0], case .close = path[5],
              case .cubic(_, _, let opposite) = path[2] else { return nil }
        let center = (start + opposite) * 0.5
        let axis = start - center
        let r = hypot(axis.x, axis.y)
        let inner = r - style.width / 2, outer = r + style.width / 2
        guard inner > 0, outer > inner, outer.isFinite else { return nil }
        func close(_ a: Point2D, _ b: Point2D) -> Bool {
            hypot(a.x - b.x, a.y - b.y) <= r * 1e-10
        }
        let k = 4 * tan(Double.pi / 8) / 3
        var v = axis
        for element in path[1...4] {
            let w = Point2D(-v.y, v.x)
            guard case .cubic(let a, let b, let end) = element,
                  close(end, center + w), close(a, center + v + w * k),
                  close(b, center + w + v * k) else { return nil }
            v = w
        }
        let length = 2 * Double.pi * r
        guard length.isFinite else { throw MVGError.invalidGeometry }
        let line = try RecordedPath([.move(.zero), .line(.init(length, 0))])
        let intervals = try line.dashed(style)
        let initial = atan2(axis.y, axis.x)
        // Sagitta <= outer * angle² / 8. Bound expansion before allocating.
        let density = max(1, sqrt(outer * 32))
        var result = [PathElement2D]()
        var from = 0.0
        for element in intervals.path {
            if case .move(let p) = element { from = p.x }
            guard case .line(let p) = element, p.x > from else { continue }
            let span = (p.x - from) / r
            let count = ceil(span * density)
            guard count <= 500_000 else { throw MVGError.capacityExceeded }
            let n = max(1, Int(count))
            guard result.count + 2 * n + 3 <= 500_000 else { throw MVGError.capacityExceeded }
            for radius in [outer, inner] {
                for i in 0...n {
                    let j = radius == outer ? i : n - i
                    let angle = initial + from / r + span * Double(j) / Double(n)
                    let point = center + Point2D(cos(angle), sin(angle)) * radius
                    result.append(radius == outer && i == 0 ? .move(point) : .line(point))
                }
            }
            result.append(.close)
        }
        return try RecordedPath(result, flattenedCurve: true, circularDash: true)
    }

    func stroked(_ style: StrokeStyle) throws -> RecordedPath {
        if let circle = try circularDashes(style) { return circle }
        let centerline = try dashed(style)
        let curved = path.contains { element in
            switch element {
            case .quad, .cubic: true
            default: false
            }
        }
        do { return try Self(style.strokeOutline(centerline.path), flattenedCurve: curved) }
        catch ResourceError.limitExceeded { throw MVGError.capacityExceeded }
    }
}
