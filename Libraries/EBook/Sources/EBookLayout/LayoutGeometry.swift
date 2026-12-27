import Foundation
import GraphicsCore

public extension Affine2D {
    static var identity: Self { .init(scaleX: 1, y: 1) }
    var isIdentity: Bool { self == .identity }
    init(scaleX x: Double, y: Double) {
        self.init(a: x, b: 0, c: 0, d: y, tx: 0, ty: 0)
    }
    init(translationX x: Double, y: Double) {
        self.init(a: 1, b: 0, c: 0, d: 1, tx: x, ty: y)
    }
    init(rotationAngle angle: Double) { self = Self.identity.rotated(by: angle) }
    func inverted() -> Self { (try? Geometry64.inverse(self)) ?? self }
    func concatenating(_ other: Self) -> Self {
        Self(a: other.a*a + other.c*b, b: other.b*a + other.d*b,
             c: other.a*c + other.c*d, d: other.b*c + other.d*d,
             tx: other.a*tx + other.c*ty + other.tx, ty: other.b*tx + other.d*ty + other.ty)
    }
    func rotated(by angle: Double) -> Self {
        let x = cos(angle), y = sin(angle)
        return Self(a: a*x + c*y, b: b*x + d*y, c: c*x - a*y, d: d*x - b*y, tx: tx, ty: ty)
    }
    func scaledBy(x: Double, y: Double) -> Self {
        Self(a: a*x, b: b*x, c: c*y, d: d*y, tx: tx, ty: ty)
    }
    func translatedBy(x: Double, y: Double) -> Self {
        Self(a: a, b: b, c: c, d: d, tx: tx + a*x + c*y, ty: ty + b*x + d*y)
    }
    func mapPoint(_ p: Point2D) -> Point2D {
        Point2D(x: a * p.x + c * p.y + tx, y: b * p.x + d * p.y + ty)
    }
}

public extension Rect2D {
    init(x: Double, y: Double, width: Double, height: Double) {
        self.init(origin: .init(x: x, y: y), size: .init(width: width, height: height))
    }
    static var zero: Self { .init(x: 0, y: 0, width: 0, height: 0) }
    // Empty accumulator for unions. Never accepted as a document or image frame.
    static var null: Self { .init(x: .infinity, y: .infinity, width: 0, height: 0) }
    var isNull: Bool { self == .null }
    var isEmpty: Bool { width <= 0 || height <= 0 }
    var minX: Double { origin.x }
    var minY: Double { origin.y }
    var width: Double { size.width }
    var height: Double { size.height }
    var maxX: Double { minX + width }
    var maxY: Double { minY + height }
    var midX: Double { minX + width / 2 }
    var midY: Double { minY + height / 2 }
    func insetBy(dx: Double, dy: Double) -> Self {
        guard !isNull else { return self }
        return Self(x: minX + dx, y: minY + dy, width: width - 2 * dx, height: height - 2 * dy)
    }
    func intersection(_ r: Self) -> Self {
        let x = max(minX, r.minX), y = max(minY, r.minY)
        let w = min(maxX, r.maxX) - x, h = min(maxY, r.maxY) - y
        guard w >= 0, h >= 0 else { return .null }
        return .init(x: x, y: y, width: w, height: h)
    }
    func intersects(_ r: Self) -> Bool {
        !isEmpty && !r.isEmpty && maxX > r.minX && minX < r.maxX && maxY > r.minY && minY < r.maxY
    }
    func contains(_ r: Self) -> Bool {
        minX <= r.minX && minY <= r.minY && maxX >= r.maxX && maxY >= r.maxY
    }
    func offsetBy(dx: Double, dy: Double) -> Self {
        Self(x: minX + dx, y: minY + dy, width: width, height: height)
    }
    func union(_ r: Self) -> Self {
        if isNull { return r }
        if r.isNull { return self }
        let x = min(minX, r.minX), y = min(minY, r.minY)
        return .init(x: x, y: y, width: max(maxX, r.maxX) - x, height: max(maxY, r.maxY) - y)
    }
    var integral: Self {
        guard !isNull else { return self }
        return .init(x: floor(minX), y: floor(minY), width: ceil(maxX) - floor(minX), height: ceil(maxY) - floor(minY))
    }
    func applying(_ t: Affine2D) -> Self {
        guard !isNull, !t.isIdentity else { return self }
        let x0 = t.a * minX, x1 = t.a * maxX, x2 = t.c * minY, x3 = t.c * maxY
        let y0 = t.b * minX, y1 = t.b * maxX, y2 = t.d * minY, y3 = t.d * maxY
        let x = min(x0, x1) + min(x2, x3) + t.tx, y = min(y0, y1) + min(y2, y3) + t.ty
        return .init(x: x, y: y, width: max(x0, x1) + max(x2, x3) + t.tx - x,
                     height: max(y0, y1) + max(y2, y3) + t.ty - y)
    }
}

public extension Point2D {
    static var zero: Self { .init(x: 0, y: 0) }
    func applying(_ t: Affine2D) -> Self { t.mapPoint(self) }
}
public extension Size2D {
    static var zero: Self { .init(width: 0, height: 0) }
    func applying(_ t: Affine2D) -> Self {
        .init(width: width*t.a + height*t.c, height: width*t.b + height*t.d)
    }
}
public extension Rect2D {
    static var infinite: Self {
        let span = Double.greatestFiniteMagnitude
        return Self(x: -span/2, y: -span/2, width: span, height: span)
    }
    var isInfinite: Bool { self == .infinite }
    func contains(_ point: Point2D) -> Bool {
        point.x >= minX && point.y >= minY && point.x < maxX && point.y < maxY
    }
}
