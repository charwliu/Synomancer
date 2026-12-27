import enum GraphicsCore.ColorSpace
import enum GraphicsCore.FillRule
import CoreGraphics
import Foundation

public typealias Point = SIMD2<Float>

/// Device coordinates start at the upper left. Transform columns are (a,b), (c,d), (tx,ty).
public struct Transform: Sendable, Equatable {
    var x, y, origin: Point
    public init(
        _ a: Float = 1, _ b: Float = 0, _ c: Float = 0, _ d: Float = 1,
        _ tx: Float = 0, _ ty: Float = 0
    ) {
        x = Point(a, b)
        y = Point(c, d)
        origin = Point(tx, ty)
    }
    public static let identity = Transform()
    public static func translation(_ x: Float, _ y: Float) -> Self { Self(1, 0, 0, 1, x, y) }
    public static func scale(_ x: Float, _ y: Float) -> Self { Self(x, 0, 0, y) }
    public static func rotation(_ radians: Float) -> Self {
        Self(cos(radians), sin(radians), -sin(radians), cos(radians))
    }
    public func apply(_ p: Point) -> Point { x * p.x + y * p.y + origin }
    public static func * (l: Self, r: Self) -> Self {
        let a = l.x * r.x.x + l.y * r.x.y
        let b = l.x * r.y.x + l.y * r.y.y
        let t = l.apply(r.origin)
        return Self(a.x, a.y, b.x, b.y, t.x, t.y)
    }
}

public struct VectorPath: Sendable {
    package enum Command: Sendable {
        case move(Point)
        case line(Point)
        case quad(Point, Point)
        case cubic(Point, Point, Point)
        case close
    }
    package private(set) var commands: [Command] = []
    var stableCoverage = false
    public init() {}
    mutating func reserveCapacity(_ count: Int) { commands.reserveCapacity(count) }
    public mutating func move(to p: Point) { commands.append(.move(p)) }
    public mutating func line(to p: Point) { commands.append(.line(p)) }
    public mutating func quad(to p: Point, control c: Point) { commands.append(.quad(c, p)) }
    public mutating func cubic(to p: Point, control1 c: Point, control2 d: Point) {
        commands.append(.cubic(c, d, p))
    }
    public mutating func close() { commands.append(.close) }
    public mutating func append(_ path: Self) { commands += path.commands }

    /// Copy a Quartz path (including Core Text glyph outlines) without rasterizing it.
    public init(_ path: CGPath) {
        self.init()
        path.applyWithBlock { element in
            let e = element.pointee
            func point(_ i: Int) -> Point { Point(Float(e.points[i].x), Float(e.points[i].y)) }
            switch e.type {
            case .moveToPoint: move(to: point(0))
            case .addLineToPoint: line(to: point(0))
            case .addQuadCurveToPoint: quad(to: point(1), control: point(0))
            case .addCurveToPoint: cubic(to: point(2), control1: point(0), control2: point(1))
            case .closeSubpath: close()
            @unknown default: break
            }
        }
    }
    public static func rect(_ x: Float, _ y: Float, _ width: Float, _ height: Float, radius: Float = 0)
        -> Self
    {
        guard width > 0, height > 0 else { return Self() }
        let r = min(max(0, radius), width / 2, height / 2)
        var path = Self()
        let dx = Point(width, 0)
        let dy = Point(0, height)
        let a = Point(x, y)
        let k: Float = 0.55228475
        path.move(to: a + Point(r, 0))
        for (corner, u, v) in [
            (a + dx, Point(r, 0), Point(0, r)), (a + dx + dy, Point(0, r), Point(-r, 0)),
            (a + dy, Point(-r, 0), Point(0, -r)), (a, Point(0, -r), Point(r, 0)),
        ] {
            path.line(to: corner - u)
            if r > 0 {
                path.cubic(to: corner + v, control1: corner - u * (1 - k), control2: corner + v * (1 - k))
            }
        }
        path.close()
        return path
    }
    public static func ellipse(center: Point, radii: Point) -> Self {
        guard radii.x > 0, radii.y > 0 else { return Self() }
        var path = Self()
        var p = Point(1, 0)
        path.move(to: center + p * radii)
        for _ in 0..<4 {
            let q = Point(-p.y, p.x)
            path.cubic(
                to: center + q * radii, control1: center + (p + q * 0.55228475) * radii,
                control2: center + (q + p * 0.55228475) * radii)
            p = q
        }
        path.close()
        return path
    }
}

/// Straight sRGB components. The renderer writes premultiplied RGBA8.
public struct RGBA: Sendable, Hashable {
    let value: SIMD4<Float>
    public init(_ red: Float, _ green: Float, _ blue: Float, _ alpha: Float = 1) {
        value = SIMD4(red, green, blue, alpha)
    }
    public static let clear = RGBA(0, 0, 0, 0)
    public static let black = RGBA(0, 0, 0)
    public static let white = RGBA(1, 1, 1)
}

public struct Gradient: Sendable, Hashable {
    public struct Stop: Sendable, Hashable {
        let offset: Double
        let color: RGBA
        public init(_ offset: Float, _ color: RGBA) {
            self.init(position: Double(offset), color)
        }
        init(position offset: Double, _ color: RGBA) {
            self.offset = offset
            self.color = color
        }
    }
    public enum Extend: UInt32, Sendable { case pad, repeatPattern, reflect }
    let stops: [Stop]
    let extend: Extend
    // The interpolation space and alpha convention are independent palette keys.
    package enum AlphaInterpolation: Sendable, Hashable { case straight, premultiplied }
    var interpolation: ColorSpace = .sRGB
    var alphaInterpolation: AlphaInterpolation = .straight
    // Relative to the outer circle, so tile localization does not change the focal circle.
    package var focalOffset = SIMD2<Double>.zero
    package var innerRatio = 0.0
    public init(_ stops: [Stop], extend: Extend = .pad) {
        self.stops = stops
        self.extend = extend
    }
}

public enum Paint: Sendable {
    case solid(RGBA)
    case linear(Gradient, from: Point, to: Point)
    case radial(Gradient, center: Point, radius: Float)
    case sweep(Gradient, center: Point, startRadians: Float, endRadians: Float)
    /// Index into the premultiplied textures supplied to render(). One unit per texel.
    case image(Int, opacity: Float = 1, extend: Gradient.Extend = .pad)
}

public struct Stroke: Sendable, Equatable {
    public enum Join: UInt32, Sendable { case bevel, miter, round }
    public enum Cap: UInt32, Sendable { case butt, square, round }
    public var width: Float
    public var join: Join
    public var startCap, endCap: Cap
    public var miterLimit: Float
    public init(width: Float, join: Join = .miter, cap: Cap = .butt, miterLimit: Float = 4) {
        self.width = width
        self.join = join
        self.startCap = cap
        self.endCap = cap
        self.miterLimit = miterLimit
    }
}

public enum Blend: UInt32, Sendable {
    case normal, multiply, screen, overlay, darken, lighten, colorDodge, colorBurn, hardLight, softLight
    case difference, exclusion, hue, saturation, color, luminosity
    case clip = 128
}

public struct Scene: Sendable {
    enum Operation: Sendable {
        case paint(Paint)
        case clip(Blend, Float)
        case end
        case blur(Point, Float, Float, RGBA)
    }
    struct Draw: Sendable {
        let path: VectorPath
        let transform: Transform
        let rule: FillRule
        let stroke: Stroke?
        let operation: Operation
        var nearestImage = false
        var periodicImage = false
        var stableImage = false
        var fixedImageSampling: FixedImageSampling?
    }
    var draws: [Draw] = []
    public var background: RGBA
    public init(background: RGBA = .clear) { self.background = background }

    public mutating func fill(
        _ path: VectorPath, with paint: Paint, rule: FillRule = .nonZero,
        transform: Transform = .identity
    ) {
        draws.append(
            Draw(path: path, transform: transform, rule: rule, stroke: nil, operation: .paint(paint)))
    }
    public mutating func stroke(
        _ path: VectorPath, with paint: Paint, style: Stroke,
        transform: Transform = .identity
    ) {
        draws.append(
            Draw(path: path, transform: transform, rule: .nonZero, stroke: style, operation: .paint(paint)))
    }
    /// The local origin of the blur kernel is the rectangle center.
    public mutating func blurredRect(
        center: Point, size: Point, radius: Float,
        standardDeviation sigma: Float, color: RGBA,
        transform: Transform = .identity
    ) {
        let extent = size + Point(repeating: 6 * sigma)
        let path = VectorPath.rect(-extent.x / 2, -extent.y / 2, extent.x, extent.y)
        draws.append(
            Draw(
                path: path, transform: transform * .translation(center.x, center.y),
                rule: .nonZero, stroke: nil, operation: .blur(size, radius, sigma, color)))
    }

    public mutating func beginClip(
        _ path: VectorPath, rule: FillRule = .nonZero, transform: Transform = .identity,
        blend: Blend = .clip, opacity: Float = 1
    ) {
        draws.append(
            Draw(path: path, transform: transform, rule: rule, stroke: nil, operation: .clip(blend, opacity)))
    }
    public mutating func endClip() {
        draws.append(
            Draw(path: VectorPath(), transform: .identity, rule: .nonZero, stroke: nil, operation: .end))
    }
}
