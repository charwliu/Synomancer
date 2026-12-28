import simd

private typealias XY = SIMD2<Double>
private func vector(_ p: Point2D) -> XY { XY(p.x, p.y) }
private func point2(_ p: XY) -> Point2D { Point2D(x: p.x, y: p.y) }

extension StrokeStyle {
    @_spi(Rendering) public func dashedPath(_ path: [PathElement2D]) throws -> [PathElement2D] {
        guard !dash.isEmpty else { return path }
        var result = [PathElement2D]()
        var budget = 500_000
        try PathMeasure.strokeContours(path) { points, closed, _ in
            var index = 0, offset = phase
            while offset > 0 && offset >= dash[index] {
                offset -= dash[index]
                index = (index + 1) % dash.count
                budget -= 1
                guard budget > 0 else { throw ResourceError.limitExceeded }
            }
            var left = dash[index] - offset
            var runs = [[Point2D]](), run = [Point2D]()
            for (p, q) in zip(points, points.dropFirst()) {
                let a = vector(p), b = vector(q)
                let length = simd_length(b - a)
                guard length.isFinite else { throw GraphicsValueError.nonFinite }
                var position = 0.0
                repeat {
                    budget -= 1
                    guard budget > 0 else { throw ResourceError.limitExceeded }
                    let step = min(left, length - position)
                    if index.isMultiple(of: 2) {
                        if run.isEmpty { run.append(position == 0 ? p : point2(a + (b - a) * (position / length))) }
                        run.append(position + step >= length ? q : point2(a + (b - a) * ((position + step) / length)))
                    }
                    position += step
                    left -= step
                    if left == 0 {
                        if !run.isEmpty { runs.append(run); run = [] }
                        index = (index + 1) % dash.count
                        left = dash[index]
                    }
                } while position < length
            }
            // A dash ending exactly at the seam was already emitted, even
            // when its following gap is zero. Only an unfinished dash can
            // wrap into the first run. Coincident endpoints alone are not enough.
            let wraps = closed && !run.isEmpty && run.last == points.first
            if !run.isEmpty { runs.append(run) }
            if wraps, runs.first?.first == points.first {
                if runs.count == 1 {
                    result.append(.move(points[0]))
                    result += points.dropFirst().dropLast().map(PathElement2D.line)
                    result.append(.close)
                    return
                }
                let tail = runs.removeLast()
                runs[0] = tail.dropLast() + runs[0]
            }
            for run in runs {
                result.append(.move(run[0]))
                result += run.dropFirst().map(PathElement2D.line)
            }
        }
        return result
    }

    /// Expand in pen space. Rectangles and join/cap patches share clockwise
    /// winding so overlapping parts of a stroke remain filled under nonzero.
    @_spi(Rendering) public func strokeOutline(_ path: [PathElement2D]) throws -> [PathElement2D] {
        let radius = width / 2
        var output = [PathElement2D]()
        func patch(_ elements: [PathElement2D], at origin: XY) {
            func place(_ p: Point2D) -> Point2D { point2(origin + vector(p) * radius) }
            for e in elements {
                switch e {
                case .move(let p): output.append(.move(place(p)))
                case .line(let p): output.append(.line(place(p)))
                case .quad(let a, let p): output.append(.quad(place(a), place(p)))
                case .cubic(let a, let b, let p): output.append(.cubic(place(a), place(b), place(p)))
                case .close: output.append(.close)
                }
            }
        }
        func joinAt(_ p: XY, _ u: StrokeEndpoint, _ v: StrokeEndpoint) {
            let a = u.tangent, b = v.tangent
            switch outlineJoin {
            case .miterClip(let limit): patch(u.miterClipJoin(to: v, limit: limit), at: p)
            case .arcs: patch(u.arcJoin(to: v, limit: miterLimit), at: p)
            case nil:
                if join == .round {
                    patch(StrokeEndpoint.capPatch(.round, outward: a), at: p)
                } else if join == .miter && simd_length(a + b) * miterLimit >= 2 {
                    patch(u.miterClipJoin(to: v, limit: miterLimit), at: p)
                } else {
                    let first = XY(-a.y, a.x), second = XY(-b.y, b.x)
                    let right = a.x * b.y > a.y * b.x
                    output += [.move(point2(p)), .line(point2(p + (right ? -second : first) * radius)),
                               .line(point2(p + (right ? -first : second) * radius)), .close]
                }
            }
        }
        try PathMeasure.strokeContours(path, radius: radius) { points, closed, ends in
            var first: StrokeEndpoint?, last: StrokeEndpoint?
            for i in 1..<points.count where points[i - 1] != points[i] {
                guard output.count < 2_000_000 else { throw ResourceError.limitExceeded }
                let a = vector(points[i - 1]), b = vector(points[i])
                let chord = StrokeEndpoint(tangent: simd_normalize(b - a))
                let u = ends.outgoing[i - 1] ?? chord, v = ends.incoming[i] ?? chord
                let n = XY(-u.tangent.y, u.tangent.x) * radius
                let m = XY(-v.tangent.y, v.tangent.x) * radius
                output += [.move(point2(a + n)), .line(point2(b + m)), .line(point2(b - m)), .line(point2(a - n)), .close]
                if let last { joinAt(a, last, u) } else { first = u }
                last = v
            }
            if closed, let first, let last {
                joinAt(vector(points[0]), last, first)
            } else if first == nil && startCap == .square && endCap == .square {
                // A single square avoids an artificial edge at the midpoint
                // when the pen is transformed before coverage evaluation.
                let p = vector(points[0])
                output += [.move(point2(p + XY(-radius, -radius))), .line(point2(p + XY(-radius, radius))),
                           .line(point2(p + XY(radius, radius))), .line(point2(p + XY(radius, -radius))), .close]
            } else {
                patch(StrokeEndpoint.capPatch(startCap, outward: -(first?.tangent ?? XY(1, 0))), at: vector(points[0]))
                patch(StrokeEndpoint.capPatch(endCap, outward: last?.tangent ?? XY(1, 0)), at: vector(points[points.count - 1]))
            }
        }
        return output
    }
}
