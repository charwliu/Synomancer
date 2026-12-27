@_spi(Rendering) import struct GraphicsCore.StrokeStyle
import enum GraphicsCore.LineCap
import struct GraphicsCore.Affine2D
import struct GraphicsCore.Rect2D
import enum GraphicsCore.PathElement2D
import enum GraphicsCore.ResourceError
import struct GraphicsCore.Point2D
@_spi(Rendering) import GraphicsCoreCG
import CoreGraphics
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
            bounds = Rect2D(x: low.x, y: low.y, width: size.x, height: size.y)
        }
    }
}

extension RecordedPath {
    func applying(_ matrix: Affine2D) throws -> RecordedPath {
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
        let dashed = cgPath.copy(dashingWithPhase: style.phase, lengths: style.dash.map { CGFloat($0) })
        return try Self.convert(dashed)
    }

    // Quartz chooses a diagonal orientation for a directionless square.
    // Detect point contours before asking it to generate symmetric caps.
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
        do {
            guard let outline = try GraphicsCG.strokeWithSquarePointCaps(
                cgPath, style: style, join: style.outlineJoin) else { return nil }
            return try Self.convert(outline)
        } catch ResourceError.limitExceeded {
            throw MVGError.capacityExceeded
        }
    }

    func stroked(_ style: StrokeStyle) throws -> RecordedPath {
        let centerline = try dashed(style)
        if centerline.path.isEmpty { return centerline }
        let symmetric = style.startCap == style.endCap && !(style.startCap == .square && centerline.hasPointContour)
        let cap: CGLineCap = symmetric && style.startCap == .round ? .round :
            symmetric && style.startCap == .square ? .square : .butt
        let outline: CGPath
        if let join = style.outlineJoin {
            do {
                outline = try GraphicsCG.outlinedStroke(centerline.cgPath, style: style, join: join, cap: cap, alreadyDashed: true)
            } catch ResourceError.limitExceeded {
                throw MVGError.capacityExceeded
            }
        } else {
            outline = centerline.cgPath.copy(strokingWithWidth: style.width, lineCap: cap,
                lineJoin: style.join == .miter ? .miter : style.join == .round ? .round : .bevel,
                miterLimit: style.miterLimit)
        }
        if symmetric { return try Self.convert(outline) }
        // CGPath has only one cap setting. Add outward half-caps to the butt
        // outline of each open dash, with the same winding as the stroked path.
        let result = CGMutablePath()
        result.addPath(outline)
        try centerline.appendCaps(style, to: result)
        return try Self.convert(result)
    }

    private func appendCaps(_ style: StrokeStyle, to result: CGMutablePath) throws {
        let radius = style.width / 2
        var start = Point2D.zero, previous = start
        var first: Point2D?, last: Point2D?
        var hasSegment = false
        var count = 0
        func cap(_ kind: LineCap, at p: Point2D, direction: Point2D) throws {
            guard kind != .butt else { return }
            count += 1
            guard count <= 200_000 else { throw MVGError.capacityExceeded }
            let dx = direction.x, dy = direction.y
            let length = hypot(dx, dy)
            guard length.isFinite, length > 0 else { throw MVGError.invalidGeometry }
            let m = CGAffineTransform(a: dx / length, b: dy / length, c: -dy / length, d: dx / length,
                                      tx: p.x, ty: p.y)
            if kind == .round {
                result.move(to: CGPoint(x: 0, y: radius), transform: m)
                result.addArc(center: .zero, radius: radius, startAngle: .pi / 2, endAngle: -.pi / 2,
                              clockwise: true, transform: m)
            } else {
                result.move(to: CGPoint(x: 0, y: radius), transform: m)
                result.addLine(to: CGPoint(x: radius, y: radius), transform: m)
                result.addLine(to: CGPoint(x: radius, y: -radius), transform: m)
                result.addLine(to: CGPoint(x: 0, y: -radius), transform: m)
            }
            result.closeSubpath()
        }
        func finish(closed: Bool = false) throws {
            defer { hasSegment = false }
            guard hasSegment else { return }
            if let first, let last {
                guard !closed else { return }
                try cap(style.startCap, at: start, direction: start - first)
                try cap(style.endCap, at: previous, direction: previous - last)
            } else {
                try cap(style.startCap, at: start, direction: .init(-1, 0))
                try cap(style.endCap, at: start, direction: .init(1, 0))
            }
        }
        // Walking the control polygon also finds tangents with repeated controls.
        func advance(_ p: Point2D) {
            hasSegment = true
            guard p != previous else { return }
            if first == nil { first = p }
            last = previous
            previous = p
        }
        for (i, item) in path.enumerated() {
            if i.isMultiple(of: 1024) { try Task.checkCancellation() }
            switch item {
            case .move(let p):
                try finish()
                start = p
                previous = p
                first = nil
                last = nil
            case .line(let p): advance(p)
            case .quad(let p, let q): advance(p); advance(q)
            case .cubic(let p, let q, let r): advance(p); advance(q); advance(r)
            case .close:
                try finish(closed: true)
                first = nil
                last = nil
                previous = start
            }
        }
        try finish()
    }

    private static func convert(_ cg: CGPath) throws -> RecordedPath {
        let result = try cg.elements64
        guard result.count <= 1_000_000 else { throw MVGError.capacityExceeded }
        return try RecordedPath(result)
    }
}
