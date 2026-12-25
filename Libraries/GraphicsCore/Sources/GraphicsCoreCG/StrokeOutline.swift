import CoreGraphics
@_spi(Rendering) import GraphicsCore

private typealias Vector = SIMD2<Double>

private func dot(_ a: Vector, _ b: Vector) -> Double { a.x * b.x + a.y * b.y }
private func cross(_ a: Vector, _ b: Vector) -> Double { a.x * b.y - a.y * b.x }
private func perpendicular(_ a: Vector) -> Vector { Vector(-a.y, a.x) }
private func length(_ a: Vector) -> Double { hypot(a.x, a.y) }

private func unit(_ a: Vector) -> Vector? {
    let size = length(a)
    return size.isFinite && size > 0 ? a / size : nil
}

private func cgPoint(_ a: Vector) -> CGPoint { CGPoint(x: a.x, y: a.y) }
private func vector(_ a: Point2D) -> Vector { Vector(a.x, a.y) }

private struct StrokeEndpoint {
    let tangent: Vector
    // Signed curvature in units of the half stroke width.
    let curvature: Double

    init(tangent: Vector) {
        self.tangent = tangent
        curvature = 0
    }

    init?(from tip: Vector, through control: Vector, then next: Vector, last: Vector, factor: Double,
          scale: Double, outgoing: Bool) {
        let derivative = control - tip
        guard let direction = unit(derivative) ?? unit(next - tip) ?? unit(last - tip) else {
            return nil
        }
        tangent = outgoing ? direction : -direction
        if derivative == .zero || scale == 0 {
            curvature = 0
        } else {
            let magnitude = length(derivative)
            curvature = (outgoing ? 1 : -1) * factor * cross(direction, (next - control) / magnitude)
                * (scale / magnitude)
        }
    }
}

// All join calculations run around the vertex at the origin with pen radius 1.
private struct StrokeExtension {
    let start, direction: Vector
    var signedRadius: Double? = nil

    var center: Vector? { signedRadius.map { start + perpendicular(direction) * $0 } }
    var radius: Double { abs(signedRadius ?? 0) }

    func changingRadius(by delta: Double) -> Self {
        guard let signedRadius else { return self }
        return Self(start: start, direction: direction,
                    signedRadius: (signedRadius < 0 ? -1 : 1) * (radius + delta))
    }

    func travel(to point: Vector) -> Double? {
        guard let center, let signedRadius else {
            let distance = dot(point - start, direction)
            return distance >= -1e-8 ? max(0, distance) : nil
        }
        let first = (start - center) / radius, last = (point - center) / radius
        let angle = atan2(cross(first, last) * (signedRadius < 0 ? -1 : 1), dot(first, last))
        return angle >= -1e-8 ? max(0, angle) * radius : nil
    }

    func edge(to end: Vector) -> JoinEdge {
        guard let center, let signedRadius else { return JoinEdge(start, end) }
        let sweep = (travel(to: end) ?? 0) / signedRadius
        return JoinEdge(start, end, center: center, sweep: sweep)
    }

    func intersections(_ other: Self) -> [Vector] {
        if let center, let target = other.center {
            let delta = target - center, distance = length(delta)
            let tolerance = max(radius, other.radius, 1) * 1e-10
            guard distance > tolerance, distance <= radius + other.radius + tolerance,
                  distance >= abs(radius - other.radius) - tolerance else { return [] }
            let direction = delta / distance
            let along = 0.5 * (distance + (radius - other.radius) * (radius + other.radius) / distance)
            let height = sqrt(max(0, (radius - along) * (radius + along)))
            let midpoint = center + direction * along
            return height == 0 ? [midpoint] :
                [midpoint + perpendicular(direction) * height, midpoint - perpendicular(direction) * height]
        }
        if let center { return Self.lineCircle(other.start, other.direction, center, radius) }
        if let center = other.center { return Self.lineCircle(start, direction, center, other.radius) }
        let divisor = cross(direction, other.direction)
        guard abs(divisor) > 1e-12 else { return [] }
        return [start + direction * (cross(other.start - start, other.direction) / divisor)]
    }

    static func lineCircle(_ start: Vector, _ direction: Vector, _ center: Vector, _ radius: Double) -> [Vector] {
        let offset = center - start
        let separation = abs(cross(direction, offset))
        guard separation <= radius + max(1, radius) * 1e-10 else { return [] }
        let middle = start + direction * dot(direction, offset)
        let span = sqrt(max(0, (radius - separation) * (radius + separation)))
        return span == 0 ? [middle] : [middle + direction * span, middle - direction * span]
    }

    func enlarged(toReach line: Self) -> Self? {
        guard let center, let signedRadius, line.center == nil else { return nil }
        let distance = cross(line.direction, center - line.start)
        let normal = perpendicular(direction) * (signedRadius < 0 ? -1 : 1)
        let slope = cross(line.direction, normal) * (distance < 0 ? -1 : 1)
        guard 1 - slope > 1e-12 else { return nil }
        return changingRadius(by: max(0, (abs(distance) - radius) / (1 - slope)))
    }
}

private func meeting(_ a: StrokeExtension, _ b: StrokeExtension) -> Vector? {
    a.intersections(b).filter { a.travel(to: $0) != nil && b.travel(to: $0) != nil }
        .min { dot($0, $0) < dot($1, $1) }
}

private func adjusted(_ a: StrokeExtension, _ b: StrokeExtension) -> (StrokeExtension, StrokeExtension)? {
    guard let c1 = a.center else { return b.enlarged(toReach: a).map { (a, $0) } }
    guard let c2 = b.center else { return a.enlarged(toReach: b).map { ($0, b) } }
    let distance = length(c2 - c1)
    let separated = distance > a.radius + b.radius
    let containment = abs(a.radius - b.radius) - distance
    guard separated || containment > 0 else { return nil }
    let sideA = separated || a.radius < b.radius ? 1.0 : -1
    let sideB = separated ? 1 : -sideA
    func circles(_ amount: Double) -> (StrokeExtension, StrokeExtension) {
        (a.changingRadius(by: sideA * amount), b.changingRadius(by: sideB * amount))
    }
    func gap(_ amount: Double) -> Double {
        let (u, v) = circles(amount)
        let d = length((v.center ?? v.start) - (u.center ?? u.start))
        return separated ? d - u.radius - v.radius : abs(u.radius - v.radius) - d
    }
    // At most two radii change. The triangle inequality makes the gap
    // monotone until contact or, for containment, until the radii are equal.
    var lo = 0.0
    var hi = separated ? max(1, distance) : abs(a.radius - b.radius) / 2
    if separated {
        for _ in 0..<32 {
            if gap(hi) <= 0 { break }
            hi *= 2
        }
    }
    guard gap(hi) <= 0 else { return nil }
    for _ in 0..<52 {
        let middle = (lo + hi) / 2
        if gap(middle) > 0 { lo = middle } else { hi = middle }
    }
    return circles(hi)
}

private struct JoinEdge {
    let start, end: Vector
    let center: Vector?
    let sweep: Double

    init(_ start: Vector, _ end: Vector, center: Vector? = nil, sweep: Double = 0) {
        self.start = start
        self.end = end
        self.center = sweep == 0 ? nil : center
        self.sweep = sweep
    }

    var reversed: Self { Self(end, start, center: center, sweep: -sweep) }

    func at(_ t: Double) -> Vector {
        if t == 0 { return start }
        if t == 1 { return end }
        guard let center else { return start + (end - start) * t }
        let radial = start - center, angle = sweep * t
        return center + radial * cos(angle) + perpendicular(radial) * sin(angle)
    }

    func cuts(_ plane: JoinPlane) -> [Double] {
        if let center {
            let radial = start - center
            return StrokeExtension.lineCircle(plane.origin, perpendicular(plane.normal), center, length(radial))
                .map { atan2(cross(radial, $0 - center), dot(radial, $0 - center)) / sweep }
                .filter { $0 > 0 && $0 < 1 }.sorted()
        }
        let delta = dot(end - start, plane.normal)
        guard delta != 0 else { return [] }
        let t = dot(plane.origin - start, plane.normal) / delta
        return t > 0 && t < 1 ? [t] : []
    }

    func append(from lo: Double, to hi: Double, into path: CGMutablePath) {
        guard let center else { path.addLine(to: cgPoint(at(hi))); return }
        let angle = (hi - lo) * sweep
        let pieces = max(1, Int(ceil(abs(angle) / (.pi / 4))))
        let arc = angle / Double(pieces)
        let factor = 4.0 / 3 * tan(arc / 4)
        var a = at(lo)
        for i in 1...pieces {
            let b = at(lo + (hi - lo) * Double(i) / Double(pieces))
            path.addCurve(to: cgPoint(b), control1: cgPoint(a + perpendicular(a - center) * factor),
                          control2: cgPoint(b - perpendicular(b - center) * factor))
            a = b
        }
    }
}

private struct JoinPlane {
    let origin, normal: Vector

    init(normal: Vector, distance: Double) {
        self.normal = normal
        origin = normal * distance
    }

    init?(tip: Vector, bisector: Vector, limit: Double) {
        let x = dot(tip, bisector), y = cross(bisector, tip)
        let curvature = 2 * y / dot(tip, tip)
        if abs(curvature) < 1e-8 {
            guard x > limit else { return nil }
            origin = bisector * limit
            normal = bisector
        } else {
            guard 2 * atan2(y, x) / curvature > limit else { return nil }
            let angle = limit * curvature
            origin = bisector * (sin(angle) / curvature) + perpendicular(bisector) * ((1 - cos(angle)) / curvature)
            normal = bisector * cos(angle) + perpendicular(bisector) * sin(angle)
        }
    }

    func contains(_ p: Vector) -> Bool { dot(p - origin, normal) <= 1e-10 }
}

private func appendJoin(_ edges: [JoinEdge], clip: JoinPlane?, vertex: Vector, radius: Double,
                        into outline: CGMutablePath) {
    let patch = CGMutablePath()
    var previous: Vector?
    for edge in edges {
        let cuts = [0] + (clip.map(edge.cuts) ?? []) + [1]
        for (a, b) in zip(cuts, cuts.dropFirst()) where a < b {
            if let clip, !clip.contains(edge.at((a + b) / 2)) { continue }
            let start = edge.at(a)
            if previous == nil { patch.move(to: cgPoint(start)) }
            else if previous != start { patch.addLine(to: cgPoint(start)) }
            edge.append(from: a, to: b, into: patch)
            previous = edge.at(b)
        }
    }
    if previous != nil {
        patch.closeSubpath()
        outline.addPath(patch, transform: CGAffineTransform(a: radius, b: 0, c: 0, d: radius,
                                                           tx: vertex.x, ty: vertex.y))
    }
}

private func miterClipJoin(_ first: StrokeEndpoint, _ second: StrokeEndpoint, vertex: Vector,
                           radius: Double, limit: Double, into outline: CGMutablePath) {
    let turn = cross(first.tangent, second.tangent)
    guard let bisector = unit(first.tangent - second.tangent), limit > 0 else { return }
    let outer = turn < 0 ? 1.0 : -1
    let p = perpendicular(first.tangent) * outer, q = perpendicular(second.tangent) * outer
    var edges: [JoinEdge]
    var clip: JoinPlane?
    if abs(turn) < 1e-10 {
        guard dot(first.tangent, second.tangent) < 0 else { return }
        let extensionVector = bisector * limit
        edges = [JoinEdge(p, p + extensionVector), JoinEdge(p + extensionVector, q + extensionVector),
                 JoinEdge(q + extensionVector, q), JoinEdge(q, p)]
    } else {
        // The outer edges meet on the bisector. Their normal distance to
        // the vertex is one pen radius in this coordinate system.
        let tipDistance = 2 / length(first.tangent + second.tangent)
        let tip = bisector * tipDistance
        edges = [JoinEdge(.zero, p), JoinEdge(p, tip), JoinEdge(tip, q), JoinEdge(q, .zero)]
        if tipDistance > limit { clip = JoinPlane(normal: bisector, distance: limit) }
    }
    if turn >= 0 { edges = edges.reversed().map(\.reversed) }
    appendJoin(edges, clip: clip, vertex: vertex, radius: radius, into: outline)
}

private func appendStrokeCap(_ cap: CGLineCap, outward: Vector, at vertex: Vector,
                             radius: Double, into outline: CGMutablePath) {
    let p = perpendicular(outward), q = -p
    let edges: [JoinEdge]
    switch cap {
    case .round: edges = [JoinEdge(p, q, center: .zero, sweep: -.pi), JoinEdge(q, p)]
    case .square: edges = [JoinEdge(p, p + outward), JoinEdge(p + outward, q + outward),
                           JoinEdge(q + outward, q), JoinEdge(q, p)]
    default: return
    }
    appendJoin(edges, clip: nil, vertex: vertex, radius: radius, into: outline)
}

private func arcJoin(_ first: StrokeEndpoint, _ second: StrokeEndpoint, vertex: Vector, radius: Double,
                     limit: Double, into outline: CGMutablePath) {
    let turn = cross(first.tangent, second.tangent)
    let reversal = abs(turn) < 1e-10
    if reversal, dot(first.tangent, second.tangent) > 0 { return }
    let outer = turn < 0 ? 1.0 : -1
    let p = perpendicular(first.tangent) * outer, q = perpendicular(second.tangent) * outer
    let a = StrokeExtension(start: p, direction: first.tangent)
    let b = StrokeExtension(start: q, direction: -second.tangent)
    var edges: [JoinEdge]
    var clip: JoinPlane?
    if abs(first.curvature) >= 1 || abs(second.curvature) >= 1 {
        let sweep = reversal ? (turn < 0 ? -Double.pi : .pi) : atan2(cross(p, q), dot(p, q))
        edges = [JoinEdge(.zero, p), JoinEdge(p, q, center: .zero, sweep: sweep), JoinEdge(q, .zero)]
    } else if reversal {
        let travel = first.tangent * limit
        edges = [JoinEdge(p, p + travel), JoinEdge(p + travel, q + travel),
                 JoinEdge(q + travel, q), JoinEdge(q, p)]
    } else {
        var u = a, v = b
        if abs(first.curvature) > 1e-8 { u.signedRadius = 1 / first.curvature - outer }
        if abs(second.curvature) > 1e-8 { v.signedRadius = outer - 1 / second.curvature }
        var target = meeting(u, v)
        if target == nil, let (adjustedU, adjustedV) = adjusted(u, v),
           let touch = meeting(adjustedU, adjustedV) {
            u = adjustedU
            v = adjustedV
            target = touch
        }
        if target == nil {
            u = a
            v = b
            target = meeting(a, b)
        }
        guard let tip = target, let bisector = unit(first.tangent - second.tangent),
              tip.x.isFinite, tip.y.isFinite else { return }
        clip = JoinPlane(tip: tip, bisector: bisector, limit: limit)
        edges = [JoinEdge(.zero, p), u.edge(to: tip), v.edge(to: tip).reversed, JoinEdge(q, .zero)]
    }
    // Match the clockwise winding of the native stroke outline, so overlap
    // with its bevel and with neighbouring joins is painted once.
    if turn >= 0 { edges = edges.reversed().map(\.reversed) }
    appendJoin(edges, clip: clip, vertex: vertex, radius: radius, into: outline)
}

extension GraphicsCG {
    /// Replace Quartz's diamond on zero-length square-capped subpaths with
    /// a pen-aligned square. Keep dashes on other subpaths in the native stroker.
    @_spi(Rendering) public static func strokeWithSquarePointCaps(
        _ path: CGPath, style: StrokeStyle, join: StrokeOutlineJoin?
    ) throws -> CGPath? {
        let elements = try GraphicsCG.path(path)
        let caps = CGMutablePath()
        let radius = style.width / 2
        var remaining: [PathElement2D] = []
        var offset = style.phase
        let firstDash = style.dash.firstIndex { length in
            if offset <= length { return true }
            offset -= length
            return false
        }
        let paintsPoint = firstDash?.isMultiple(of: 2) ?? true
        var start = Point2D(x: 0, y: 0)
        var subpath = 0, unmodified = 0
        var hasSegment = false, movesFromStart = false
        func finish(before end: Int) {
            guard hasSegment && !movesFromStart else { return }
            remaining.append(contentsOf: elements[unmodified..<subpath])
            unmodified = end
            guard paintsPoint else { return }
            let x = start.x, y = start.y
            // Use clockwise winding to union the square with other stroke ink.
            caps.move(to: CGPoint(x: x - radius, y: y - radius))
            caps.addLine(to: CGPoint(x: x - radius, y: y + radius))
            caps.addLine(to: CGPoint(x: x + radius, y: y + radius))
            caps.addLine(to: CGPoint(x: x + radius, y: y - radius))
            caps.closeSubpath()
        }
        for (index, element) in elements.enumerated() {
            if index.isMultiple(of: 512) { try Task.checkCancellation() }
            switch element {
            case .move(let p):
                finish(before: index)
                start = p
                subpath = index
                hasSegment = false
                movesFromStart = false
            case .line(let p):
                hasSegment = true
                movesFromStart = movesFromStart || p != start
            case .quad(let a, let b):
                hasSegment = true
                movesFromStart = movesFromStart || a != start || b != start
            case .cubic(let a, let b, let c):
                hasSegment = true
                movesFromStart = movesFromStart || a != start || b != start || c != start
            case .close:
                hasSegment = true
            }
        }
        finish(before: elements.count)
        guard unmodified > 0 else { return nil }
        remaining.append(contentsOf: elements[unmodified...])
        let centerline = try GraphicsCG.path(remaining)
        let result = CGMutablePath()
        if !centerline.isEmpty { result.addPath(try outlinedStroke(centerline, style: style, join: join, cap: .square)) }
        result.addPath(caps)
        return result
    }

    /// Expand an SVG join into an outline. Dash cuts precede the join pass
    /// so dash endpoints keep their original caps.
    @_spi(Rendering) public static func outlinedStroke(
        _ path: CGPath, style: StrokeStyle, join: StrokeOutlineJoin?, cap: CGLineCap, alreadyDashed: Bool = false
    ) throws -> CGPath {
        let centerline: CGPath
        if alreadyDashed || style.dash.isEmpty {
            centerline = path
        } else {
            var lengthBound = 0.0, subpaths = 0
            var previous = CGPoint.zero, start = CGPoint.zero
            path.applyWithBlock {
                let element = $0.pointee
                let points = element.points
                func advance(_ p: CGPoint) {
                    lengthBound += hypot(p.x - previous.x, p.y - previous.y)
                    previous = p
                }
                switch element.type {
                case .moveToPoint: start = points[0]; previous = start; subpaths += 1
                case .addLineToPoint: advance(points[0])
                case .addQuadCurveToPoint: advance(points[0]); advance(points[1])
                case .addCurveToPoint: advance(points[0]); advance(points[1]); advance(points[2])
                case .closeSubpath: advance(start)
                @unknown default: lengthBound = .infinity
                }
            }
            let period = style.dash.reduce(0, +)
            guard (lengthBound / period + Double(subpaths)) * Double(style.dash.count) <= 500_000
            else { throw ResourceError.limitExceeded }
            centerline = path.copy(dashingWithPhase: style.phase, lengths: style.dash.map { CGFloat($0) })
        }
        guard let join else {
            return centerline.copy(strokingWithWidth: style.width, lineCap: cap,
                lineJoin: style.join == .miter ? .miter : style.join == .round ? .round : .bevel,
                miterLimit: style.miterLimit)
        }
        let elements = try GraphicsCG.path(centerline)
        guard elements.count <= 200_000 else { throw ResourceError.limitExceeded }
        let outline = CGMutablePath()
        let clipsBevel: Bool
        let curvedJoins: Bool
        switch join {
        case .arcs: clipsBevel = false; curvedJoins = true
        case .miterClip(let limit): clipsBevel = limit < 1; curvedJoins = false
        }
        if !clipsBevel {
            outline.addPath(centerline.copy(strokingWithWidth: style.width, lineCap: cap, lineJoin: .bevel,
                                           miterLimit: style.miterLimit))
        }
        let radius = style.width / 2
        guard radius > 0 else { return outline }
        var start = Vector.zero, current = start
        var first: StrokeEndpoint?, last: StrokeEndpoint?
        var hasSegment = false
        func addJoin(_ a: StrokeEndpoint, _ b: StrokeEndpoint, at vertex: Vector) {
            switch join {
            case .arcs:
                arcJoin(a, b, vertex: vertex, radius: radius, limit: style.miterLimit, into: outline)
            case .miterClip(let limit):
                miterClipJoin(a, b, vertex: vertex, radius: radius, limit: limit, into: outline)
            }
        }
        // Below one pen radius the cut can remove part of the bevel itself.
        // Start from butt-ended segments so only the explicitly clipped join
        // is added, and put caps back at the ends of open contours.
        func appendSegment(to end: Vector, control1: Vector? = nil, control2: Vector? = nil) {
            guard clipsBevel else { return }
            let segment = CGMutablePath()
            segment.move(to: cgPoint(current))
            if let control1, let control2 {
                segment.addCurve(to: cgPoint(end), control1: cgPoint(control1), control2: cgPoint(control2))
            } else if let control1 {
                segment.addQuadCurve(to: cgPoint(end), control: cgPoint(control1))
            } else {
                segment.addLine(to: cgPoint(end))
            }
            outline.addPath(segment.copy(strokingWithWidth: style.width, lineCap: .butt, lineJoin: .bevel,
                                         miterLimit: style.miterLimit))
        }
        func appendOpenCaps() {
            guard clipsBevel, hasSegment else { return }
            appendStrokeCap(cap, outward: -(first?.tangent ?? Vector(1, 0)), at: start, radius: radius, into: outline)
            appendStrokeCap(cap, outward: last?.tangent ?? Vector(1, 0), at: current, radius: radius, into: outline)
        }
        func add(_ end: Vector, control1: Vector, control2: Vector?, factor: Double) {
            defer { current = end }
            hasSegment = true
            let scale = curvedJoins ? radius : 0
            if let startSide = StrokeEndpoint(from: current, through: control1, then: control2 ?? end, last: end,
                                              factor: factor, scale: scale, outgoing: true),
               let endSide = StrokeEndpoint(from: end, through: control2 ?? control1,
                                             then: control2 == nil ? current : control1, last: current,
                                             factor: factor, scale: scale, outgoing: false) {
                appendSegment(to: end, control1: control1, control2: control2)
                if let last { addJoin(last, startSide, at: current) }
                else { first = startSide }
                last = endSide
            }
        }
        func line(_ end: Vector) {
            defer { current = end }
            hasSegment = true
            guard let tangent = unit(end - current) else { return }
            appendSegment(to: end)
            let side = StrokeEndpoint(tangent: tangent)
            if let last { addJoin(last, side, at: current) }
            else { first = side }
            last = side
        }
        for (i, element) in elements.enumerated() {
            if i.isMultiple(of: 512) { try Task.checkCancellation() }
            switch element {
            case .move(let p):
                appendOpenCaps()
                start = vector(p)
                current = start
                first = nil
                last = nil
                hasSegment = false
            case .close:
                line(start)
                if let first, let last {
                    addJoin(last, first, at: start)
                }
                first = nil
                last = nil
                hasSegment = false
            case .line(let p): line(vector(p))
            case .quad(let control, let p):
                add(vector(p), control1: vector(control), control2: nil, factor: 0.5)
            case .cubic(let c1, let c2, let p):
                add(vector(p), control1: vector(c1), control2: vector(c2), factor: 2.0 / 3)
            }
        }
        appendOpenCaps()
        return outline
    }
}
