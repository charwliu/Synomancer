import CoreGraphics
import GraphicsCore
import GraphicsCoreCG

/// Rectangular intersections stay cheap for ordinary pages. A nonrectangular
/// clip is applied to the retained geometry before anything is serialized.
struct RedactionClip {
    var rectangles: [CGRect]
    var contour: CGPath?
    private var cost = 0

    init(_ paper: CGRect) { rectangles = [paper] }

    private func charge(_ path: CGPath, budget: inout Int) throws {
        var count = 0
        path.applyWithBlock { _ in count += 1 }
        budget -= count + cost
        guard budget >= 0, count <= 500_000 else { throw PDFUnsupported("redaction contour complexity") }
    }

    func intersect(_ path: CGPath, rule: FillRule, budget: inout Int) throws -> CGPath {
        guard let contour else { return path }
        try charge(path, budget: &budget)
        var rect = CGRect.zero
        if path.isRect(&rect), rect.contains(contour.boundingBox) { return contour }
        let shape = rule == .evenOdd ? path.normalized(using: .evenOdd) : path
        return contour.intersection(shape)
    }

    mutating func constrain(_ path: CGPath, rule: FillRule, budget: inout Int) throws {
        try charge(path, budget: &budget)
        let normalized = path.normalized(using: rule == .evenOdd ? .evenOdd : .winding)
        let result = contour.map { $0.intersection(normalized) } ?? normalized
        contour = result
        var count = 0
        result.applyWithBlock { _ in count += 1 }
        cost = count
        guard cost <= 500_000 else { throw PDFUnsupported("redaction clip complexity") }
        if result.isEmpty { rectangles = [] }
    }

    /// Only retain image samples whose pixel cells actually contribute to
    /// the clipped drawing. The visible boundary stays a vector clip.
    func imageContour(in visible: CGRect, grid: CGAffineTransform, pixels: CGRect, cuts: [CGRect],
                      budget: inout Int, clear: (CGRect) throws -> Void) throws -> CGPath? {
        guard contour != nil else { return nil }
        var shape = try intersect(CGPath(rect: visible, transform: nil), rule: .nonZero, budget: &budget)
        for cut in cuts where shape.boundingBoxOfPath.intersects(cut) {
            try charge(shape, budget: &budget)
            shape = shape.subtracting(CGPath(rect: cut, transform: nil))
        }
        guard !shape.isEmpty else { return shape }
        var matrix = grid
        let outline = try require(shape.copy(using: &matrix))
        // Divide blocks only along the outline. Uniform regions need no
        // per-pixel scan and no full-size scratch bitmap.
        func visit(_ box: CGRect, _ path: CGPath) throws {
            try charge(path, budget: &budget)
            let cell = CGPath(rect: box, transform: nil)
            guard path.boundingBoxOfPath.intersects(box), path.intersects(cell) else {
                try clear(box)
                return
            }
            if box.width == 1 && box.height == 1 { return }
            if cell.subtracting(path).isEmpty { return }
            let splitX = box.width >= box.height
            let halves = box.divided(atDistance: floor((splitX ? box.width : box.height) / 2),
                                     from: splitX ? .minXEdge : .minYEdge)
            for half in [halves.slice, halves.remainder] {
                try visit(half, path.intersection(CGPath(rect: half, transform: nil)))
            }
        }
        try visit(pixels, outline)
        return shape
    }
}
