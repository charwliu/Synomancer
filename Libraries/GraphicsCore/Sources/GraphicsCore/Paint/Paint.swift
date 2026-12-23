public struct ImageID: Hashable, Sendable {
    public let scope: SIMD2<UInt64>
    public let key: String
    public let revision: UInt64
    public init(scope: SIMD2<UInt64>, key: String, revision: UInt64) throws {
        guard !key.isEmpty else { throw ResourceError.invalid }
        self.scope = scope
        self.key = key
        self.revision = revision
    }
}

public struct Pattern: Sendable {
    public let tile: ImageID
    public let step: Size2D
    public let toUser: Affine2D
    public init(tile: ImageID, step: Size2D, toUser: Affine2D) throws {
        try step.validate()
        guard step.width > 0, step.height > 0 else { throw GraphicsValueError.outOfRange }
        _ = try Geometry64.inverse(toUser)
        self.tile = tile
        self.step = step
        self.toUser = toUser
    }
}

public enum ResourceError: Error { case missing, wrongScope, stale, invalid, limitExceeded, unsupported }

public enum FillRule: Sendable { case nonZero, evenOdd }

public enum LineCap: Sendable { case butt, round, square }

public enum LineJoin: Sendable { case miter, round, bevel }

public struct StrokeStyle: Sendable {
    public let width, miterLimit, phase: Double
    public let join: LineJoin
    public let startCap, endCap: LineCap
    public let dash: [Double]
    public init(width: Double, join: LineJoin = .miter, startCap: LineCap = .butt,
        endCap: LineCap = .butt, miterLimit: Double = 4, dash: [Double] = [],
        phase: Double = 0) throws {
        try requireFinite(width, miterLimit, phase)
        guard width > 0, miterLimit >= 1 else { throw GraphicsValueError.outOfRange }
        var period = 0.0
        for segment in dash {
            try requireFinite(segment)
            guard segment >= 0 else { throw GraphicsValueError.outOfRange }
            period += segment
        }
        let odd = !dash.count.isMultiple(of: 2)
        if odd { period *= 2 }
        try requireFinite(period)
        guard dash.isEmpty || period > 0 else { throw GraphicsValueError.outOfRange }
        let remainder = dash.isEmpty ? 0 : phase.truncatingRemainder(dividingBy: period)
        let offset = remainder < 0 ? remainder + period : remainder
        self.phase = offset == period || offset == 0 ? 0 : offset
        self.dash = odd ? dash + dash : dash
        self.width = width
        self.join = join
        self.startCap = startCap
        self.endCap = endCap
        self.miterLimit = miterLimit
    }
}

public enum SpreadMode: Sendable { case pad, repeatPattern, reflect }

public struct ColorStop: Sendable {
    public let offset: Double
    public let color: ColorValue
    public init(offset: Double, color: ColorValue) throws {
        try requireFinite(offset)
        guard (0...1).contains(offset) else { throw GraphicsValueError.outOfRange }
        self.offset = offset
        self.color = color
    }
}

public enum GradientGeometry: Sendable {
    case linear(start: Point2D, end: Point2D)
    case radial(center: Point2D, radius: Double, focus: Point2D, focalRadius: Double)
    case sweep(center: Point2D, startRadians: Double, endRadians: Double)
}

public enum Brush: Sendable {
    case solid(SRGBA)
    case color(ColorValue), image(ImageID, toUser: Affine2D), pattern(Pattern)
    case gradient(GradientGeometry, stops: [ColorStop], interpolation: GraphicsSpace, spread: SpreadMode, toUser: Affine2D)
}

public struct Paint: Sendable {
    public let fill: Brush?
    public let rule: FillRule
    public let stroke: Brush?
    public let style: StrokeStyle?
    public init(fill: Brush?, rule: FillRule = .nonZero, stroke: Brush? = nil,
        style: StrokeStyle? = nil) throws {
        guard fill != nil || stroke != nil, (stroke == nil) == (style == nil) else {
            throw GraphicsValueError.outOfRange
        }
        try fill?.validate()
        try stroke?.validate()
        self.fill = fill
        self.rule = rule
        self.stroke = stroke
        self.style = style
    }
}

private extension Brush {
    func validate() throws {
        switch self {
        case .solid, .color, .pattern: break
        case .image(_, let transform):
            _ = try Geometry64.inverse(transform)
        case let .gradient(geometry, stops, interpolation, _, transform):
            guard stops.count >= 2 else { throw GraphicsValueError.outOfRange }
            for i in stops.indices.dropFirst() where stops[i].offset < stops[i - 1].offset {
                throw GraphicsValueError.outOfRange
            }
            try interpolation.validate()
            _ = try Geometry64.inverse(transform)
            switch geometry {
            case let .linear(start, end):
                try requireFinite(end.x - start.x, end.y - start.y)
                guard start != end else { throw GraphicsValueError.outOfRange }
            case let .radial(center, radius, focus, focalRadius):
                try center.validate()
                try focus.validate()
                try requireFinite(radius, focalRadius)
                guard radius > 0, focalRadius >= 0 else { throw GraphicsValueError.outOfRange }
            case let .sweep(center, start, end):
                try center.validate()
                try requireFinite(end - start)
                guard start != end else { throw GraphicsValueError.outOfRange }
            }
        }
    }
}
