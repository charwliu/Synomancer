import CoreGraphics
@_spi(Rendering) import GraphicsCore

private typealias Vector = SIMD2<Double>

private func length(_ a: Vector) -> Double { hypot(a.x, a.y) }

private func unit(_ a: Vector) -> Vector? {
    let size = length(a)
    return size.isFinite && size > 0 ? a / size : nil
}

private func cgPoint(_ a: Vector) -> CGPoint { CGPoint(x: a.x, y: a.y) }
private func vector(_ a: Point2D) -> Vector { Vector(a.x, a.y) }

extension GraphicsCG {
    /// Replace Quartz's diamond on zero-length square-capped subpaths with
    /// a pen-aligned square. Keep dashes on other subpaths in the native stroker.
    @_spi(Rendering) public static func strokeWithSquarePointCaps(
        _ path: CGPath, style: StrokeStyle, join: StrokeOutlineJoin?
    ) throws -> CGPath? {
        guard let parts = try squarePointStrokeParts(path, style: style, join: join) else { return nil }
        let result = CGMutablePath()
        result.addPath(parts.body)
        result.addPath(parts.caps)
        return result
    }

    /// Keep the two sets of contours available for renderers that can prove
    /// they cover disjoint pixels. Otherwise fill them as a single winding path.
    @_spi(Rendering) public static func squarePointStrokeParts(
        _ path: CGPath, style: StrokeStyle, join: StrokeOutlineJoin?
    ) throws -> (body: CGPath, caps: CGPath)? {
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
        let body = centerline.isEmpty ? centerline : try outlinedStroke(centerline, style: style, join: join, cap: .square)
        return (body, caps)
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
        func appendPatch(_ patch: [PathElement2D], at vertex: Vector) throws {
            guard !patch.isEmpty else { return }
            outline.addPath(try GraphicsCG.path(patch), transform: CGAffineTransform(
                a: radius, b: 0, c: 0, d: radius, tx: vertex.x, ty: vertex.y))
        }
        func addJoin(_ a: StrokeEndpoint, _ b: StrokeEndpoint, at vertex: Vector) throws {
            switch join {
            case .arcs:
                try appendPatch(a.arcJoin(to: b, limit: style.miterLimit), at: vertex)
            case .miterClip(let limit):
                try appendPatch(a.miterClipJoin(to: b, limit: limit), at: vertex)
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
        func appendOpenCaps() throws {
            guard clipsBevel, hasSegment else { return }
            let lineCap: LineCap = cap == .round ? .round : cap == .square ? .square : .butt
            try appendPatch(StrokeEndpoint.capPatch(lineCap, outward: -(first?.tangent ?? Vector(1, 0))), at: start)
            try appendPatch(StrokeEndpoint.capPatch(lineCap, outward: last?.tangent ?? Vector(1, 0)), at: current)
        }
        func add(_ end: Vector, control1: Vector, control2: Vector?, factor: Double) throws {
            defer { current = end }
            hasSegment = true
            let scale = curvedJoins ? radius : 0
            if let startSide = StrokeEndpoint(from: current, through: control1, then: control2 ?? end, last: end,
                                              factor: factor, scale: scale, outgoing: true),
               let endSide = StrokeEndpoint(from: end, through: control2 ?? control1,
                                             then: control2 == nil ? current : control1, last: current,
                                             factor: factor, scale: scale, outgoing: false) {
                appendSegment(to: end, control1: control1, control2: control2)
                if let last { try addJoin(last, startSide, at: current) }
                else { first = startSide }
                last = endSide
            }
        }
        func line(_ end: Vector) throws {
            defer { current = end }
            hasSegment = true
            guard let tangent = unit(end - current) else { return }
            appendSegment(to: end)
            let side = StrokeEndpoint(tangent: tangent)
            if let last { try addJoin(last, side, at: current) }
            else { first = side }
            last = side
        }
        for (i, element) in elements.enumerated() {
            if i.isMultiple(of: 512) { try Task.checkCancellation() }
            switch element {
            case .move(let p):
                try appendOpenCaps()
                start = vector(p)
                current = start
                first = nil
                last = nil
                hasSegment = false
            case .close:
                try line(start)
                if let first, let last {
                    try addJoin(last, first, at: start)
                }
                first = nil
                last = nil
                hasSegment = false
            case .line(let p): try line(vector(p))
            case .quad(let control, let p):
                try add(vector(p), control1: vector(control), control2: nil, factor: 0.5)
            case .cubic(let c1, let c2, let p):
                try add(vector(p), control1: vector(c1), control2: vector(c2), factor: 2.0 / 3)
            }
        }
        try appendOpenCaps()
        return outline
    }
}
