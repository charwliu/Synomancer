import Foundation

private typealias Vector = SIMD2<Double>

private func dot(_ a: Vector, _ b: Vector) -> Double { a.x * b.x + a.y * b.y }
private func cross(_ a: Vector, _ b: Vector) -> Double { a.x * b.y - a.y * b.x }
private func perpendicular(_ a: Vector) -> Vector { Vector(-a.y, a.x) }
private func length(_ a: Vector) -> Double { hypot(a.x, a.y) }

private func unit(_ a: Vector) -> Vector? {
    let size = length(a)
    return size.isFinite && size > 0 ? a / size : nil
}

private func point(_ v: Vector) -> Point2D { .init(x: v.x, y: v.y) }

/// Endpoint in pen space. Join patches are relative to the vertex, in units of one pen radius.
@_spi(Rendering) public struct StrokeEndpoint {
    public typealias Vector = SIMD2<Double>
    public let tangent: Vector
    // Signed curvature in units of the half stroke width.
    let curvature: Double

    public init(tangent: Vector) {
        self.tangent = tangent
        curvature = 0
    }

    public init?(from tip: Vector, through control: Vector, then next: Vector, last: Vector, factor: Double,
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

    func append(from lo: Double, to hi: Double, into path: inout [PathElement2D]) {
        guard let center else { path.append(.line(point(at(hi)))); return }
        let angle = (hi - lo) * sweep
        let pieces = max(1, Int(ceil(abs(angle) / (.pi / 4))))
        let arc = angle / Double(pieces)
        let factor = 4.0 / 3 * tan(arc / 4)
        var a = at(lo)
        for i in 1...pieces {
            let b = at(lo + (hi - lo) * Double(i) / Double(pieces))
            path.append(.cubic(point(a + perpendicular(a - center) * factor),
                               point(b - perpendicular(b - center) * factor), point(b)))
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

private func joinPatch(_ edges: [JoinEdge], clip: JoinPlane?) -> [PathElement2D] {
    var patch = [PathElement2D]()
    var previous: Vector?
    for edge in edges {
        let cuts = [0] + (clip.map(edge.cuts) ?? []) + [1]
        for (a, b) in zip(cuts, cuts.dropFirst()) where a < b {
            if let clip, !clip.contains(edge.at((a + b) / 2)) { continue }
            let start = edge.at(a)
            if previous == nil { patch.append(.move(point(start))) }
            else if previous != start { patch.append(.line(point(start))) }
            edge.append(from: a, to: b, into: &patch)
            previous = edge.at(b)
        }
    }
    if previous != nil { patch.append(.close) }
    return patch
}

@_spi(Rendering) extension StrokeEndpoint {
    public func miterClipJoin(to second: Self, limit: Double) -> [PathElement2D] {
        let first = self
        let turn = cross(first.tangent, second.tangent)
        guard let bisector = unit(first.tangent - second.tangent), limit > 0 else { return [] }
        let outer = turn < 0 ? 1.0 : -1
        let p = perpendicular(first.tangent) * outer, q = perpendicular(second.tangent) * outer
        var edges: [JoinEdge]
        var clip: JoinPlane?
        if abs(turn) < 1e-10 {
            guard dot(first.tangent, second.tangent) < 0 else { return [] }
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
        return joinPatch(edges, clip: clip)
    }

    public static func capPatch(_ cap: LineCap, outward: Vector) -> [PathElement2D] {
        let p = perpendicular(outward), q = -p
        let edges: [JoinEdge]
        switch cap {
        case .round: edges = [JoinEdge(p, q, center: .zero, sweep: -.pi), JoinEdge(q, p)]
        case .square: edges = [JoinEdge(p, p + outward), JoinEdge(p + outward, q + outward),
                               JoinEdge(q + outward, q), JoinEdge(q, p)]
        case .butt: return []
        }
        return joinPatch(edges, clip: nil)
    }

    public func arcJoin(to second: Self, limit: Double) -> [PathElement2D] {
        let first = self
        let turn = cross(first.tangent, second.tangent)
        let reversal = abs(turn) < 1e-10
        if reversal, dot(first.tangent, second.tangent) > 0 { return [] }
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
                  tip.x.isFinite, tip.y.isFinite else { return [] }
            clip = JoinPlane(tip: tip, bisector: bisector, limit: limit)
            edges = [JoinEdge(.zero, p), u.edge(to: tip), v.edge(to: tip).reversed, JoinEdge(q, .zero)]
        }
        // Match the clockwise winding of the native stroke outline, so overlap
        // with its bevel and with neighbouring joins is painted once.
        if turn >= 0 { edges = edges.reversed().map(\.reversed) }
        return joinPatch(edges, clip: clip)
    }
}
