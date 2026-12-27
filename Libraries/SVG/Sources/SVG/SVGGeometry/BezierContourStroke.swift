import Foundation
@_spi(Rendering) import GraphicsCore

/// Projects an undashed path stroke from the pen space into the reference box axes.
struct BezierContourStroke {
    private typealias Vector = SIMD2<Double>

    private struct Segment {
        let points: [Vector]

        var start: Vector { points[0] }
        var end: Vector { points[points.count - 1] }
        var startTangent: Vector {
            points.dropFirst().lazy.compactMap { Self.unit($0 - start) }.first ?? .zero
        }
        var endTangent: Vector {
            points.dropLast().reversed().lazy.compactMap { Self.unit(end - $0) }.first ?? .zero
        }

        func endpoint(outgoing: Bool, radius: Double) -> StrokeEndpoint? {
            if points.count == 2 {
                return StrokeEndpoint(tangent: outgoing ? startTangent : endTangent)
            }
            let last = points.count - 1
            return StrokeEndpoint(from: outgoing ? start : end,
                                  through: points[outgoing ? 1 : last - 1],
                                  then: points[outgoing ? 2 : last - 2],
                                  last: outgoing ? end : start,
                                  factor: last == 2 ? 0.5 : 2.0 / 3,
                                  scale: radius, outgoing: outgoing)
        }

        var derivative: [Vector] {
            let degree = Double(points.count - 1)
            return zip(points.dropFirst(), points).map { (next, previous) in (next - previous) * degree }
        }

        static func unit(_ vector: Vector) -> Vector? {
            let length = hypot(vector.x, vector.y)
            return length > 0 && length.isFinite ? vector / length : nil
        }

        static func evaluate(_ controls: [Vector], at t: Double) -> Vector {
            var row = controls
            for last in (1..<row.count).reversed() {
                for i in 0..<last { row[i] = row[i] * (1 - t) + row[i + 1] * t }
            }
            return row[0]
        }

        func halves() -> (Segment, Segment) {
            var row = points
            var left = [start], right = [end]
            for last in (1..<row.count).reversed() {
                for i in 0..<last { row[i] = row[i] / 2 + row[i + 1] / 2 }
                left.append(row[0])
                right.append(row[last - 1])
            }
            return (.init(points: left), .init(points: right.reversed()))
        }

        func projectionsHaveOnlyTangentExtrema(_ derivatives: [Vector], radius: Double) -> Bool {
            guard let direction = Self.unit(end - start) else { return false }
            let minimumSpeed = derivatives.map { StrokeTerminals.dot($0, direction) }.min() ?? 0
            guard minimumSpeed > 0 else { return false }

            let degree = Double(derivatives.count - 1)
            let acceleration = zip(derivatives.dropFirst(), derivatives).map { (next, previous) in (next - previous) * degree }
            let maximumAcceleration = acceleration.map { hypot($0.x, $0.y) }.max() ?? 0
            // The derivative of an offset curve is parallel to the centreline
            // derivative, except where the pen radius equals the curvature radius.
            if radius * (maximumAcceleration / minimumSpeed) < minimumSpeed { return true }

            // The velocity–acceleration cross product removes tangential
            // acceleration, which can be large even on a straight curve.
            let crosses = derivatives.flatMap { velocity in acceleration.map { StrokeTerminals.cross(velocity, $0) } }
            let lowerCross = crosses.min() ?? 0, upperCross = crosses.max() ?? 0
            let maximumCross = max(abs(lowerCross), abs(upperCross))
            if radius * (maximumCross / minimumSpeed) < minimumSpeed * minimumSpeed { return true }

            // A curve tighter than the pen can also be certified if its signed
            // curvature stays on one side of ±1/r across the whole interval.
            let maximumSpeed = derivatives.map { hypot($0.x, $0.y) }.max() ?? 0
            return radius * (max(lowerCross, -upperCross) / maximumSpeed) > maximumSpeed * maximumSpeed
        }
    }

    private struct Contour {
        let segments: [Segment]
        let closed: Bool
    }

    private let origin: Point2D
    private let contours: [Contour]
    private let pointContours: [Vector]
    private let style: StrokeStyle
    private let penToLocal: Affine2D

    init?(_ path: [PathElement2D], style: StrokeStyle, toPen: Affine2D, penToLocal: Affine2D) throws {
        guard case .move(let origin)? = path.first else { return nil }
        var contours = [Contour]()
        var pointContours = [Vector]()
        var segments = [Segment]()
        var current = Vector.zero, first = Vector.zero
        var hasZeroSegment = false
        func pen(_ p: Point2D) -> Vector {
            Self.project(.init(p.x - origin.x, p.y - origin.y), in: toPen)
        }
        func append(_ controls: [Vector], endingAt end: Vector) {
            let points = [current] + controls + [end]
            if points.dropFirst().contains(where: { $0 != current }) {
                segments.append(.init(points: points))
            } else {
                hasZeroSegment = true
            }
            current = end
        }
        func finish(closed: Bool) {
            if !segments.isEmpty {
                contours.append(.init(segments: segments, closed: closed))
            } else if hasZeroSegment {
                // A move alone has no cap. Repeated vertices within a
                // nonempty contour already share its tangents and joins.
                pointContours.append(first)
            }
            segments = []
            hasZeroSegment = false
        }
        for (index, element) in path.enumerated() {
            if index.isMultiple(of: 512) { try Task.checkCancellation() }
            switch element {
            case .move(let point):
                finish(closed: false)
                current = pen(point)
                first = current
            case .line(let point):
                append([], endingAt: pen(point))
            case .quad(let control, let end):
                append([pen(control)], endingAt: pen(end))
            case .cubic(let firstControl, let secondControl, let end):
                append([pen(firstControl), pen(secondControl)], endingAt: pen(end))
            case .close:
                if current != first { append([], endingAt: first) }
                finish(closed: true)
            }
        }
        finish(closed: false)
        guard !contours.isEmpty || !pointContours.isEmpty else { return nil }
        self.pointContours = pointContours
        self.origin = origin
        self.contours = contours
        self.style = style
        self.penToLocal = penToLocal
    }

    func bounds(in reference: Affine2D, charge: () throws -> Void) throws -> Rect2D {
        let anchor = reference.map(origin)
        let projection = try Geometry64.compose(reference, penToLocal)
        let rows = [Vector(projection.a, projection.c), Vector(projection.b, projection.d)]
        let radius = style.width / 2
        let terminals = StrokeTerminals(style, penToReference: projection)
        var low = Vector(repeating: .infinity), high = -low

        func include(_ point: Vector) throws {
            guard point.x.isFinite, point.y.isFinite else { throw SVGError.invalidGeometry }
            low = .init(min(low.x, point.x), min(low.y, point.y))
            high = .init(max(high.x, point.x), max(high.y, point.y))
        }

        func includeSides(at point: Vector, tangent: Vector) throws {
            let centre = Self.project(point, in: projection)
            let normal = Self.project(StrokeTerminals.normal(tangent) * radius, in: projection)
            try include(centre + normal)
            try include(centre - normal)
        }

        func includeCurve(_ segment: Segment, depth: Int) throws {
            try charge()
            let derivatives = segment.derivative
            if derivatives.count == 1 || segment.projectionsHaveOnlyTangentExtrema(derivatives, radius: radius) {
                try includeSides(at: segment.start, tangent: segment.startTangent)
                try includeSides(at: segment.end, tangent: segment.endTangent)
                for row in rows {
                    for t in Self.derivativeRoots(derivatives.map { StrokeTerminals.dot($0, row) }) where t > 0 && t < 1 {
                        let direction = Segment.evaluate(derivatives, at: t)
                        if let tangent = Segment.unit(direction) {
                            try includeSides(at: Segment.evaluate(segment.points, at: t), tangent: tangent)
                        }
                    }
                }
            } else if depth < 9 {
                let (left, right) = segment.halves()
                try includeCurve(left, depth: depth + 1)
                try includeCurve(right, depth: depth + 1)
            } else {
                // Bound unresolved offset singularities by the subdivided
                // control hull plus the possible normal offsets.
                let padding = Self.normalPadding(rows: rows, derivatives: derivatives) * radius
                for point in segment.points {
                    let centre = Self.project(point, in: projection)
                    try include(centre - padding)
                    try include(centre + padding)
                }
            }
        }

        if !pointContours.isEmpty {
            let padding = StrokeTerminals.pointPadding(style.startCap, radius: radius, projection: projection)
            for point in pointContours {
                try charge()
                let centre = Self.project(point, in: projection)
                try include(centre - padding)
                try include(centre + padding)
            }
        }

        for contour in contours {
            let segments = contour.segments
            for (index, segment) in segments.enumerated() {
                try includeCurve(segment, depth: 0)
                let previous = index > 0 ? segments[index - 1] : (contour.closed ? segments.last : nil)
                let centre = Self.project(segment.start, in: projection)
                if case .arcs? = style.outlineJoin, let previous,
                   let incoming = previous.endpoint(outgoing: false, radius: radius),
                   let outgoing = segment.endpoint(outgoing: true, radius: radius) {
                    let patch = incoming.arcJoin(to: outgoing, limit: style.miterLimit)
                    guard !patch.isEmpty else { continue }
                    let transform = Affine2D(a: projection.a * radius, b: projection.b * radius,
                                             c: projection.c * radius, d: projection.d * radius,
                                             tx: centre.x, ty: centre.y)
                    let box = try PathMeasure.bounds(of: patch, transformedBy: transform)
                    try include(.init(box.origin.x, box.origin.y))
                    try include(.init(box.origin.x + box.size.width, box.origin.y + box.size.height))
                    continue
                }
                try terminals.include(incoming: previous?.endTangent, outgoing: segment.startTangent) { offset in
                    try include(centre + Self.project(offset * radius, in: projection))
                }
            }
            if !contour.closed, let last = segments.last {
                let centre = Self.project(last.end, in: projection)
                try terminals.include(incoming: last.endTangent, outgoing: nil) { offset in
                    try include(centre + Self.project(offset * radius, in: projection))
                }
            }
        }
        let x = anchor.x + low.x, y = anchor.y + low.y, width = high.x - low.x, height = high.y - low.y
        guard x.isFinite, y.isFinite, width.isFinite, height.isFinite else { throw SVGError.invalidGeometry }
        return .init(origin: .init(x: x, y: y), size: .init(width: width, height: height))
    }

    private static func project(_ point: Vector, in transform: Affine2D) -> Vector {
        .init(transform.a * point.x + transform.c * point.y, transform.b * point.x + transform.d * point.y)
    }

    private static func normalPadding(rows: [Vector], derivatives: [Vector]) -> Vector {
        let normals = derivatives.compactMap(Segment.unit).map(StrokeTerminals.normal)
        func support(_ axis: Vector) -> Double {
            // When all directions fit in a common half plane, the extrema
            // of the normal cone are at its edges or along the projected axis.
            let length = hypot(axis.x, axis.y)
            guard normals.count == derivatives.count, let direction = Segment.unit(normals.reduce(.zero, +)),
                  normals.allSatisfy({ StrokeTerminals.dot($0, direction) > 0 }) else { return length }
            let cross = normals.map { StrokeTerminals.cross($0, axis) }
            if cross.allSatisfy({ $0 > 0 }) || cross.allSatisfy({ $0 < 0 }) {
                return normals.map { abs(StrokeTerminals.dot($0, axis)) }.max() ?? length
            }
            return length
        }
        return .init(support(rows[0]), support(rows[1]))
    }

    private static func derivativeRoots(_ values: [Double]) -> [Double] {
        guard values.count > 1, let scale = values.map(abs).max(), scale > 0, scale.isFinite else { return [] }
        let first = values[0] / scale, middle = values[1] / scale
        let last = values[values.count - 1] / scale
        let a = values.count == 3 ? first - 2 * middle + last : 0
        let b = (values.count == 3 ? 2 : 1) * (middle - first)
        if a == 0 { return b == 0 ? [] : [-first / b] }
        let discriminant = b * b - 4 * a * first
        guard discriminant >= 0 else { return [] }
        let q = -(b + copysign(sqrt(discriminant), b)) / 2
        return q == 0 ? [-b / (2 * a)] : [q / a, first / q]
    }
}
