import Foundation
import GraphicsCore

extension Affine2D {
    static var identity: Self { .init(scaleX: 1, y: 1) }
    init(scaleX x: Double, y: Double) { self.init(a: x, b: 0, c: 0, d: y, tx: 0, ty: 0) }
    init(translationX x: Double, y: Double) { self.init(a: 1, b: 0, c: 0, d: 1, tx: x, ty: y) }
    init(rotationAngle angle: Double) {
        self.init(a: cos(angle), b: sin(angle), c: -sin(angle), d: cos(angle), tx: 0, ty: 0)
    }
    func concatenating(_ next: Self) -> Self {
        Self(a: next.a*a + next.c*b, b: next.b*a + next.d*b,
             c: next.a*c + next.c*d, d: next.b*c + next.d*d,
             tx: next.a*tx + next.c*ty + next.tx, ty: next.b*tx + next.d*ty + next.ty)
    }
    func translatedBy(x: Double, y: Double) -> Self { Self(translationX: x, y: y).concatenating(self) }
    func scaledBy(x: Double, y: Double) -> Self { Self(scaleX: x, y: y).concatenating(self) }
    func rotated(by angle: Double) -> Self { Self(rotationAngle: angle).concatenating(self) }
    func inverted() -> Self {
        let det = a*d - b*c
        guard det != 0 else { return self }
        return Self(a: d/det, b: -b/det, c: -c/det, d: a/det,
                    tx: (c*ty - d*tx)/det, ty: (b*tx - a*ty)/det)
    }
}

extension Point2D {
    static var zero: Self { .init(x: 0, y: 0) }
    func applying(_ t: Affine2D) -> Self {
        Self(x: x*t.a + y*t.c + t.tx, y: x*t.b + y*t.d + t.ty)
    }
}

extension Size2D {
    static var zero: Self { .init(width: 0, height: 0) }
}

extension Rect2D {
    init(x: Double, y: Double, width: Double, height: Double) {
        self.init(origin: .init(x: x, y: y), size: .init(width: width, height: height))
    }
    static var zero: Self { Self(origin: .zero, size: .zero) }
    static var null: Self { Self(x: .infinity, y: .infinity, width: 0, height: 0) }
    static var infinite: Self {
        let span = Double.greatestFiniteMagnitude
        return Self(x: -span/2, y: -span/2, width: span, height: span)
    }
    var isNull: Bool { origin.x == .infinity || origin.y == .infinity }
    var isInfinite: Bool { self == .infinite }
    var minX: Double { origin.x + min(0, size.width) }
    var minY: Double { origin.y + min(0, size.height) }
    var maxX: Double { origin.x + max(0, size.width) }
    var maxY: Double { origin.y + max(0, size.height) }
    var midX: Double { origin.x + size.width/2 }
    var midY: Double { origin.y + size.height/2 }
    var width: Double { abs(size.width) }
    var height: Double { abs(size.height) }
    var isEmpty: Bool { isNull || width == 0 || height == 0 }
    var standardized: Self { Self(x: minX, y: minY, width: width, height: height) }
    var integral: Self {
        guard !isNull else { return .null }
        return Self(x: floor(minX), y: floor(minY), width: ceil(maxX)-floor(minX), height: ceil(maxY)-floor(minY))
    }
    func intersection(_ r: Self) -> Self {
        let x = max(minX, r.minX), y = max(minY, r.minY)
        let u = min(maxX, r.maxX), v = min(maxY, r.maxY)
        guard u >= x, v >= y, !isNull, !r.isNull else { return .null }
        return Self(x: x, y: y, width: u-x, height: v-y)
    }
    func intersects(_ r: Self) -> Bool { !intersection(r).isEmpty }
    func union(_ r: Self) -> Self {
        if isNull { return r.standardized }
        if r.isNull { return standardized }
        let x = min(minX, r.minX), y = min(minY, r.minY)
        return Self(x: x, y: y, width: max(maxX, r.maxX)-x, height: max(maxY, r.maxY)-y)
    }
    func insetBy(dx: Double, dy: Double) -> Self {
        guard width >= 2*dx, height >= 2*dy else { return .null }
        return Self(x: minX+dx, y: minY+dy, width: width-2*dx, height: height-2*dy)
    }
    func offsetBy(dx: Double, dy: Double) -> Self {
        Self(x: minX+dx, y: minY+dy, width: width, height: height)
    }
    func contains(_ r: Self) -> Bool {
        !isNull && !r.isNull && minX <= r.minX && minY <= r.minY && maxX >= r.maxX && maxY >= r.maxY
    }
    func contains(_ p: Point2D) -> Bool { minX <= p.x && p.x < maxX && minY <= p.y && p.y < maxY }
    func applying(_ t: Affine2D) -> Self {
        guard !isNull else { return .null }
        let start = origin.applying(t)
        let a = t.a*size.width, b = t.b*size.width, c = t.c*size.height, d = t.d*size.height
        return Self(x: start.x + min(0,a) + min(0,c), y: start.y + min(0,b) + min(0,d),
                    width: abs(a)+abs(c), height: abs(b)+abs(d))
    }
}
