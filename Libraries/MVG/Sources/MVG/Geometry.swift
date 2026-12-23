import enum GraphicsCore.PathElement2D
import struct GraphicsCore.Point2D
import GraphicsCoreCG
import CoreGraphics
import Foundation

extension Matrix64 {
    // Column-vector order. Quartz's concatenating applies its receiver first.
    func compose(_ inner: Self) -> Self { inner.concatenating(self) }

    func checked() throws -> Self {
        let det = a * d - b * c
        guard det.isFinite, det != 0, [a, b, c, d, tx, ty].allSatisfy(\.isFinite)
        else { throw MVGError.invalidGeometry }
        let inverse = inverted()
        guard [inverse.a, inverse.b, inverse.c, inverse.d, inverse.tx, inverse.ty].allSatisfy(\.isFinite)
        else { throw MVGError.invalidGeometry }
        return self
    }

    func mapPoint(_ p: Point2D) -> Point2D {
        Point2D(a * p.x + c * p.y + tx, b * p.x + d * p.y + ty)
    }
}

extension Array where Element == PathElement2D {
    package func transformed(by matrix: Matrix64) -> Self {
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

extension CGRect {
    var validMVGRect: Bool {
        !isInfinite && size.width > 0 && size.height > 0 &&
        [minX, minY, maxX, maxY].allSatisfy(\.isFinite)
    }

    var mvgPath: [PathElement2D] {
        [.move(.init(minX, minY)), .line(.init(maxX, minY)),
         .line(.init(maxX, maxY)), .line(.init(minX, maxY)), .close]
    }
}

extension CGPath {
    var elements64: [PathElement2D] {
        get throws {
            do { return try GraphicsCG.path(self) }
            catch { throw MVGError.invalidGeometry }
        }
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

extension Stroke64 {
    func validate() throws {
        guard width.isFinite, width > 0, (1...65504).contains(miterLimit),
              phase.isFinite, dash.allSatisfy({ $0.isFinite && $0 >= 0 }),
              dash.isEmpty || dash.contains(where: { $0 > 0 }) else { throw MVGError.invalidGeometry }
    }
}

extension Brush {
    func validate() throws {
        func check(_ gradient: Gradient) throws {
            var last: Float = 0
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
    let bounds: CGRect

    init(_ path: [PathElement2D]) throws {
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
            bounds = CGRect(x: low.x, y: low.y, width: size.x, height: size.y)
        }
    }
}

extension RecordedPath {
    func applying(_ matrix: Matrix64) throws -> RecordedPath {
        guard !matrix.isIdentity else { return self }
        return try RecordedPath(path.transformed(by: matrix))
    }

    var cgPath: CGPath {
        let result = CGMutablePath()
        func point(_ p: Point2D) -> CGPoint { CGPoint(x: p.x, y: p.y) }
        for element in path {
            switch element {
            case .move(let p): result.move(to: point(p))
            case .line(let p): result.addLine(to: point(p))
            case .quad(let a, let b): result.addQuadCurve(to: point(b), control: point(a))
            case .cubic(let a, let b, let c): result.addCurve(to: point(c), control1: point(a), control2: point(b))
            case .close: result.closeSubpath()
            }
        }
        return result
    }
}

// Expand the complete double-precision path before tile localization. Starting
// a dash sequence at the tile edge changes its phase when scrolling.
extension RecordedPath {
    func dashed(_ style: Stroke64) throws -> RecordedPath {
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
        let values = style.dash.count.isMultiple(of: 2) ? style.dash : style.dash + style.dash
        let dashed = cgPath.copy(dashingWithPhase: style.phase, lengths: values.map { CGFloat($0) })
        return try Self.convert(dashed)
    }

    func stroked(_ style: Stroke64) throws -> RecordedPath {
        guard style.startCap == style.endCap else { throw MVGError.unsupportedFeature }
        let outline = try dashed(style).cgPath.copy(strokingWithWidth: style.width,
            lineCap: style.startCap == .butt ? .butt : style.startCap == .round ? .round : .square,
            lineJoin: style.join == .miter ? .miter : style.join == .round ? .round : .bevel,
            miterLimit: style.miterLimit)
        return try Self.convert(outline)
    }

    private static func convert(_ cg: CGPath) throws -> RecordedPath {
        let result = try cg.elements64
        guard result.count <= 1_000_000 else { throw MVGError.capacityExceeded }
        return try RecordedPath(result)
    }
}
