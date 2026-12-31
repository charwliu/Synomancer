import CoreGraphics
@_spi(Rendering) import GraphicsCore

/// The PDFKit Swift surface and platform clipping operations exchange system
/// values here. Validation and affine arithmetic belong to GraphicsCore.
@_spi(PDFRendering) public enum PDFGeometry {
    public static func point(_ p: CGPoint) throws -> Point2D {
        try Geometry64.checked(Point2D(x: p.x, y: p.y))
    }

    public static func point(_ p: Point2D) throws -> CGPoint {
        _ = try Geometry64.checked(p)
        return CGPoint(x: p.x, y: p.y)
    }

    public static func rect(_ r: CGRect) throws -> Rect2D {
        guard !r.isNull, !r.isInfinite else { throw GraphicsValueError.outOfRange }
        return try Geometry64.checked(Rect2D(origin: point(r.origin), size: Size2D(width: r.size.width, height: r.size.height)))
    }

    public static func rect(_ r: Rect2D) throws -> CGRect {
        _ = try Geometry64.checked(r)
        let result = CGRect(x: r.origin.x, y: r.origin.y, width: r.size.width, height: r.size.height)
        guard !result.isNull, !result.isInfinite else { throw GraphicsValueError.outOfRange }
        return result
    }

    public static func transform(_ t: CGAffineTransform) throws -> Affine2D {
        try Geometry64.checked(Affine2D(a: t.a, b: t.b, c: t.c, d: t.d, tx: t.tx, ty: t.ty))
    }

    public static func transform(_ t: Affine2D) throws -> CGAffineTransform {
        _ = try Geometry64.checked(t)
        return CGAffineTransform(a: t.a, b: t.b, c: t.c, d: t.d, tx: t.tx, ty: t.ty)
    }

    static func color(_ value: SRGBA) throws -> CGColor {
        let c = value.components
        return CGColor(srgbRed: c.x, green: c.y, blue: c.z, alpha: c.w)
    }

    public static func path(_ value: CGPath) throws -> [PathElement2D] {
        var result = [PathElement2D]()
        var failure: Error?
        value.applyWithBlock { item in
            guard failure == nil else { return }
            let p = item.pointee.points
            do {
                switch item.pointee.type {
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

    public static func path(_ elements: [PathElement2D]) throws -> CGPath {
        let result = CGMutablePath()
        var previous: PathElement2D?
        for element in elements {
            switch element {
            case .move(let p):
                if case .move? = previous { throw ResourceError.unsupported }
                result.move(to: try point(p))
            case .close:
                guard previous != nil else { throw GraphicsValueError.outOfRange }
                if case .close? = previous { throw ResourceError.unsupported }
                result.closeSubpath()
            case .line(let p):
                guard previous != nil else { throw GraphicsValueError.outOfRange }
                result.addLine(to: try point(p))
            case .quad(let c, let p):
                guard previous != nil else { throw GraphicsValueError.outOfRange }
                result.addQuadCurve(to: try point(p), control: try point(c))
            case .cubic(let a, let b, let p):
                guard previous != nil else { throw GraphicsValueError.outOfRange }
                result.addCurve(to: try point(p), control1: try point(a), control2: try point(b))
            }
            previous = element
        }
        return try require(result.copy())
    }
}

extension Rect2D {
    init(_ value: CGRect) {
        self.init(x: value.origin.x, y: value.origin.y, width: value.size.width, height: value.size.height)
    }
    var platform: CGRect { CGRect(x: origin.x, y: origin.y, width: size.width, height: size.height) }
}
extension Point2D {
    init(_ value: CGPoint) { self.init(x: value.x, y: value.y) }
    var platform: CGPoint { CGPoint(x: x, y: y) }
}
extension Size2D {
    init(_ value: CGSize) { self.init(width: value.width, height: value.height) }
    var platform: CGSize { CGSize(width: width, height: height) }
}
extension Affine2D {
    init(_ t: CGAffineTransform) { self.init(a: t.a, b: t.b, c: t.c, d: t.d, tx: t.tx, ty: t.ty) }
    var platform: CGAffineTransform { CGAffineTransform(a: a, b: b, c: c, d: d, tx: tx, ty: ty) }
}

extension PageGeometry {
    public var size: CGSize { pageSize.platform }
    public var userBounds: CGRect { bounds2D.platform }
    public var userToPage: CGAffineTransform { pageTransform.platform }
}
