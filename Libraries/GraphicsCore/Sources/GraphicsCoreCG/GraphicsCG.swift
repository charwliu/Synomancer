import CoreGraphics
import GraphicsCore

public enum GraphicsCG {
    private static func finite(_ values: CGFloat...) throws {
        guard values.allSatisfy(\.isFinite) else { throw GraphicsValueError.nonFinite }
    }

    public static func point(_ value: CGPoint) throws -> Point2D {
        try finite(value.x, value.y)
        return Point2D(x: value.x, y: value.y)
    }

    public static func point(_ value: Point2D) throws -> CGPoint {
        try finite(value.x, value.y)
        return CGPoint(x: value.x, y: value.y)
    }

    public static func size(_ value: CGSize) throws -> Size2D {
        try finite(value.width, value.height)
        guard value.width >= 0, value.height >= 0 else { throw GraphicsValueError.outOfRange }
        return Size2D(width: value.width, height: value.height)
    }

    public static func size(_ value: Size2D) throws -> CGSize {
        let result = CGSize(width: value.width, height: value.height)
        _ = try size(result)
        return result
    }

    public static func rect(_ value: CGRect) throws -> Rect2D {
        guard !value.isNull, !value.isInfinite else { throw GraphicsValueError.outOfRange }
        return try Rect2D(origin: point(value.origin), size: size(value.size))
    }

    public static func rect(_ value: Rect2D) throws -> CGRect {
        let result = try CGRect(origin: point(value.origin), size: size(value.size))
        guard !result.isNull, !result.isInfinite else { throw GraphicsValueError.outOfRange }
        return result
    }

    public static func transform(_ value: CGAffineTransform) throws -> Affine2D {
        try finite(value.a, value.b, value.c, value.d, value.tx, value.ty)
        return Affine2D(a: value.a, b: value.b, c: value.c, d: value.d, tx: value.tx, ty: value.ty)
    }

    public static func transform(_ value: Affine2D) throws -> CGAffineTransform {
        try finite(value.a, value.b, value.c, value.d, value.tx, value.ty)
        return CGAffineTransform(a: value.a, b: value.b, c: value.c, d: value.d, tx: value.tx, ty: value.ty)
    }

    public static func path(_ value: CGPath) throws -> [PathElement2D] {
        var result = [PathElement2D]()
        var failure: Error?
        value.applyWithBlock { pointer in
            guard failure == nil else { return }
            let element = pointer.pointee
            let p = element.points
            do {
                switch element.type {
                case .moveToPoint: result.append(try .move(point(p[0])))
                case .addLineToPoint: result.append(try .line(point(p[0])))
                case .addQuadCurveToPoint: result.append(try .quad(point(p[0]), point(p[1])))
                case .addCurveToPoint: result.append(try .cubic(point(p[0]), point(p[1]), point(p[2])))
                case .closeSubpath: result.append(.close)
                @unknown default: throw ResourceError.unsupported
                }
            } catch { failure = error }
        }
        if let failure { throw failure }
        return result
    }

    public static func path(_ value: [PathElement2D]) throws -> CGPath {
        let result = CGMutablePath()
        var previous: PathElement2D?
        for element in value {
            switch element {
            case let .move(p):
                // CGMutablePath replaces a pending move, losing the first subpath.
                if case .move? = previous { throw ResourceError.unsupported }
                result.move(to: try point(p))
            case .close:
                guard previous != nil else { throw GraphicsValueError.outOfRange }
                if case .close? = previous { throw ResourceError.unsupported }
                result.closeSubpath()
            case let .line(p):
                guard previous != nil else { throw GraphicsValueError.outOfRange }
                result.addLine(to: try point(p))
            case let .quad(c, p):
                guard previous != nil else { throw GraphicsValueError.outOfRange }
                result.addQuadCurve(to: try point(p), control: try point(c))
            case let .cubic(a, b, p):
                guard previous != nil else { throw GraphicsValueError.outOfRange }
                result.addCurve(to: try point(p), control1: try point(a), control2: try point(b))
            }
            previous = element
        }
        guard let copy = result.copy() else { throw ResourceError.invalid }
        return copy
    }

    public static func color(_ value: CGColor) throws -> SRGBA {
        guard let source = value.colorSpace, source.model != .pattern,
              value.components?.allSatisfy(\.isFinite) == true,
              let space = CGColorSpace(name: CGColorSpace.extendedSRGB) else { throw ResourceError.unsupported }
        // A bounded destination would silently clamp wide-gamut primaries.
        let converted: CGColor?
        if source == space || source == CGColorSpace(name: CGColorSpace.sRGB) {
            converted = value
        } else {
            converted = value.converted(to: space, intent: .relativeColorimetric, options: nil)
        }
        guard let c = converted?.components, c.count == 4 else { throw ResourceError.unsupported }
        return try SRGBA(c[0], c[1], c[2], c[3])
    }

    public static func color(_ value: SRGBA) throws -> CGColor {
        let c = value.components
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let result = CGColor(colorSpace: space, components: [c.x, c.y, c.z, c.w])
        else { throw ResourceError.unsupported }
        return result
    }
}
