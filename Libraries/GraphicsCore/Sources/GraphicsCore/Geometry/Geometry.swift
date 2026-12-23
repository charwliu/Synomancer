public struct Point2D: Sendable, Hashable {
    public let x, y: Double
    public init(x: Double, y: Double) { self.x = x; self.y = y }
}
public struct Size2D: Sendable, Hashable {
    public let width, height: Double
    public init(width: Double, height: Double) { self.width = width; self.height = height }
}
public struct Rect2D: Sendable, Hashable {
    public let origin: Point2D
    public let size: Size2D
    public init(origin: Point2D, size: Size2D) { self.origin = origin; self.size = size }
}
public struct Affine2D: Sendable, Hashable {
    public let a, b, c, d, tx, ty: Double
    public init(a: Double, b: Double, c: Double, d: Double, tx: Double, ty: Double) {
        self.a = a; self.b = b; self.c = c; self.d = d; self.tx = tx; self.ty = ty
    }
}
public enum PathElement2D: Sendable, Hashable {
    case move(Point2D), line(Point2D), quad(Point2D, Point2D)
    case cubic(Point2D, Point2D, Point2D), close
}

public enum GraphicsValueError: Error { case nonFinite, outOfRange, singular }

func requireFinite(_ values: Double...) throws {
    guard values.allSatisfy(\.isFinite) else { throw GraphicsValueError.nonFinite }
}

extension Point2D {
    func validate() throws { try requireFinite(x, y) }
}

extension Size2D {
    func validate() throws {
        try requireFinite(width, height)
        guard width >= 0, height >= 0 else { throw GraphicsValueError.outOfRange }
    }
}

extension Affine2D {
    func checked() throws -> Self {
        try requireFinite(a, b, c, d, tx, ty)
        return self
    }
}

public enum Geometry64 {
    public static func compose(_ outer: Affine2D, _ inner: Affine2D) throws -> Affine2D {
        let l = try outer.checked()
        let r = try inner.checked()
        return try Affine2D(
            a: l.a * r.a + l.c * r.b, b: l.b * r.a + l.d * r.b,
            c: l.a * r.c + l.c * r.d, d: l.b * r.c + l.d * r.d,
            tx: l.a * r.tx + l.c * r.ty + l.tx,
            ty: l.b * r.tx + l.d * r.ty + l.ty
        ).checked()
    }

    public static func inverse(_ transform: Affine2D) throws -> Affine2D {
        let t = try transform.checked()
        // Scale each column by a power of two before taking the determinant.
        let x = max(abs(t.a), abs(t.b)), y = max(abs(t.c), abs(t.d))
        guard x > 0, y > 0 else { throw GraphicsValueError.singular }
        let sx = Double(sign: .plus, exponent: x.exponent, significand: 1)
        let sy = Double(sign: .plus, exponent: y.exponent, significand: 1)
        let a = t.a / sx, b = t.b / sx, c = t.c / sy, d = t.d / sy
        let bc = b * c
        let det = (-bc).addingProduct(a, d) + bc.addingProduct(-b, c)
        guard det != 0 else { throw GraphicsValueError.singular }
        let ia = d / det / sx, ib = -b / det / sy
        let ic = -c / det / sx, id = a / det / sy
        return try Affine2D(a: ia, b: ib, c: ic, d: id,
                            tx: -(ia * t.tx + ic * t.ty),
                            ty: -(ib * t.tx + id * t.ty)).checked()
    }

    public static func fittedRadii(in size: Size2D, topLeft: Size2D, topRight: Size2D,
                                   bottomRight: Size2D, bottomLeft: Size2D) throws
        -> (topLeft: Size2D, topRight: Size2D, bottomRight: Size2D, bottomLeft: Size2D) {
        for value in [size, topLeft, topRight, bottomRight, bottomLeft] { try value.validate() }
        var factor = 1.0
        func constrain(_ edge: Double, _ sum: Double) throws {
            try requireFinite(sum)
            if sum > edge { factor = min(factor, edge / sum) }
        }
        try constrain(size.width, topLeft.width + topRight.width)
        try constrain(size.width, bottomLeft.width + bottomRight.width)
        try constrain(size.height, topLeft.height + bottomLeft.height)
        try constrain(size.height, topRight.height + bottomRight.height)
        func fit(_ radius: Size2D) -> Size2D {
            Size2D(width: radius.width * factor, height: radius.height * factor)
        }
        return (fit(topLeft), fit(topRight), fit(bottomRight), fit(bottomLeft))
    }
}
