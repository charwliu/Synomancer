import GraphicsCore

package extension Point2D {
    static var zero: Self { .init(x: 0, y: 0) }
}

/// Page and pixel rectangles have nonnegative extents. Disjoint intersections
/// have zero area and are discarded before submitting a Metal region.
package extension Rect2D {
    init(x: Double, y: Double, width: Double, height: Double) {
        self.init(origin: .init(x: x, y: y), size: .init(width: width, height: height))
    }

    static var zero: Self { .init(x: 0, y: 0, width: 0, height: 0) }
    var width: Double { size.width }
    var height: Double { size.height }
    var minX: Double { origin.x }
    var minY: Double { origin.y }
    var maxX: Double { origin.x + width }
    var maxY: Double { origin.y + height }
    var midX: Double { origin.x + width / 2 }
    var midY: Double { origin.y + height / 2 }
    var isEmpty: Bool { width <= 0 || height <= 0 }

    func offsetBy(dx: Double, dy: Double) -> Self {
        Self(origin: .init(x: minX + dx, y: minY + dy), size: size)
    }

    func intersection(_ other: Self) -> Self {
        let x = max(minX, other.minX), y = max(minY, other.minY)
        let right = min(maxX, other.maxX), bottom = min(maxY, other.maxY)
        guard right > x, bottom > y else { return .zero }
        return Self(x: x, y: y, width: right - x, height: bottom - y)
    }

    func contains(_ point: Point2D) -> Bool {
        minX <= point.x && point.x < maxX && minY <= point.y && point.y < maxY
    }

    func contains(_ rect: Self) -> Bool {
        minX <= rect.minX && rect.maxX <= maxX && minY <= rect.minY && rect.maxY <= maxY
    }

    func union(_ other: Self) -> Self {
        if isEmpty { return other }
        if other.isEmpty { return self }
        let x = min(minX, other.minX), y = min(minY, other.minY)
        return Self(x: x, y: y, width: max(maxX, other.maxX) - x, height: max(maxY, other.maxY) - y)
    }
}
