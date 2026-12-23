import Foundation
import GraphicsCore

extension Affine2D {
    package static var identity: Self { .init(scaleX: 1, y: 1) }
    package var isIdentity: Bool { self == .identity }
    package init(scaleX x: Double, y: Double) {
        self.init(a: x, b: 0, c: 0, d: y, tx: 0, ty: 0)
    }
    package init(translationX x: Double, y: Double) {
        self.init(a: 1, b: 0, c: 0, d: 1, tx: x, ty: y)
    }
    package func inverted() throws -> Self {
        do { return try Geometry64.inverse(self) }
        catch { throw MVGError.invalidGeometry }
    }
    func checked() throws -> Self {
        _ = try inverted()
        return self
    }
    package func compose(_ inner: Self) throws -> Self {
        do { return try Geometry64.compose(self, inner) }
        catch { throw MVGError.invalidGeometry }
    }
    package func rotated(by angle: Double) -> Self {
        let x = cos(angle), y = sin(angle)
        return Self(a: a*x + c*y, b: b*x + d*y, c: c*x - a*y, d: d*x - b*y, tx: tx, ty: ty)
    }
    package func scaledBy(x: Double, y: Double) -> Self {
        Self(a: a*x, b: b*x, c: c*y, d: d*y, tx: tx, ty: ty)
    }
    package func translatedBy(x: Double, y: Double) -> Self {
        Self(a: a, b: b, c: c, d: d, tx: tx + a*x + c*y, ty: ty + b*x + d*y)
    }
    func mapPoint(_ p: Point2D) -> Point2D {
        Point2D(a * p.x + c * p.y + tx, b * p.x + d * p.y + ty)
    }
}

extension Rect2D {
    package init(x: Double, y: Double, width: Double, height: Double) {
        self.init(origin: .init(x: x, y: y), size: .init(width: width, height: height))
    }
    package static var zero: Self { .init(x: 0, y: 0, width: 0, height: 0) }
    // Empty accumulator for unions. Never accepted as a document or image frame.
    package static var null: Self { .init(x: .infinity, y: .infinity, width: 0, height: 0) }
    package var isNull: Bool { self == .null }
    package var isEmpty: Bool { width <= 0 || height <= 0 }
    package var minX: Double { origin.x }
    package var minY: Double { origin.y }
    package var width: Double { size.width }
    package var height: Double { size.height }
    package var maxX: Double { minX + width }
    package var maxY: Double { minY + height }
    package var midX: Double { minX + width / 2 }
    package var midY: Double { minY + height / 2 }
    package func insetBy(dx: Double, dy: Double) -> Self {
        guard !isNull else { return self }
        return Self(x: minX + dx, y: minY + dy, width: width - 2 * dx, height: height - 2 * dy)
    }
    package func intersection(_ r: Self) -> Self {
        let x = max(minX, r.minX), y = max(minY, r.minY)
        let w = min(maxX, r.maxX) - x, h = min(maxY, r.maxY) - y
        guard w >= 0, h >= 0 else { return .null }
        return .init(x: x, y: y, width: w, height: h)
    }
    package func intersects(_ r: Self) -> Bool {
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
    package func applying(_ t: Affine2D) -> Self {
        guard !isNull, !t.isIdentity else { return self }
        let x0 = t.a * minX, x1 = t.a * maxX, x2 = t.c * minY, x3 = t.c * maxY
        let y0 = t.b * minX, y1 = t.b * maxX, y2 = t.d * minY, y3 = t.d * maxY
        let x = min(x0, x1) + min(x2, x3) + t.tx, y = min(y0, y1) + min(y2, y3) + t.ty
        return .init(x: x, y: y, width: max(x0, x1) + max(x2, x3) + t.tx - x,
                     height: max(y0, y1) + max(y2, y3) + t.ty - y)
    }
}
