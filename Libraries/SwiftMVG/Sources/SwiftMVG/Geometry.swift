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

    func mapPoint(_ p: Point64) -> Point64 {
        Point64(a * p.x + c * p.y + tx, b * p.x + d * p.y + ty)
    }
}

extension CGRect {
    var validMVGRect: Bool {
        !isInfinite && size.width > 0 && size.height > 0 &&
        [minX, minY, maxX, maxY].allSatisfy(\.isFinite)
    }

    var mvgPath: Path64 {
        [.move(.init(minX, minY)), .line(.init(maxX, minY)),
         .line(.init(maxX, maxY)), .line(.init(minX, maxY)), .close]
    }
}

extension Point64 {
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
        guard dash.isEmpty else { throw MVGError.unsupportedFeature }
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
struct Geometry64: Sendable {
    let path: Path64
    let bounds: CGRect

    init(_ path: Path64) throws {
        var low = Point64(repeating: .infinity)
        var high = -low
        func include(_ p: Point64) throws {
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

extension Geometry64 {
    var cgPath: CGPath {
        let result = CGMutablePath()
        func point(_ p: Point64) -> CGPoint { CGPoint(x: p.x, y: p.y) }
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
