import CoreGraphics
import GraphicsCore

/// Rectangular intersections stay cheap for ordinary pages. A nonrectangular
/// clip is applied to the retained geometry before anything is serialized.
struct RedactionClip {
    var rectangles: [CGRect]
    var contour: PDFContour?
    private var cost = 0

    init(_ paper: CGRect) { rectangles = [paper] }

    private func charge(_ path: PDFContour, budget: inout Int) throws {
        let count = path.elements.count
        budget -= count + cost
        guard budget >= 0, count <= 500_000 else { throw PDFUnsupported("redaction contour complexity") }
    }

    func intersect(_ path: PDFContour, rule: FillRule, budget: inout Int) throws -> PDFContour {
        guard let contour else { return path }
        try charge(path, budget: &budget)
        var rect = CGRect.zero
        if path.isRect(&rect), rect.contains(contour.boundingBox) { return contour }
        return try path.intersection(contour, using: rule)
    }

    mutating func constrain(_ path: PDFContour, rule: FillRule, budget: inout Int) throws {
        try charge(path, budget: &budget)
        let result = try contour.map { try path.intersection($0, using: rule) } ?? path.normalized(using: rule)
        contour = result
        cost = result.elements.count
        guard cost <= 500_000 else { throw PDFUnsupported("redaction clip complexity") }
        if result.isEmpty { rectangles = [] }
    }

    /// Only retain image samples whose pixel cells actually contribute to
    /// the clipped drawing. The visible boundary stays a vector clip.
    func imageContour(in visible: CGRect, grid: CGAffineTransform, pixels: CGRect, cuts: [CGRect],
                      budget: inout Int, clear: (CGRect) throws -> Void) throws -> PDFContour? {
        guard contour != nil else { return nil }
        var shape = try intersect(PDFContour(rect: visible), rule: .nonZero, budget: &budget)
        for cut in cuts where shape.boundingBoxOfPath.intersects(cut) {
            try charge(shape, budget: &budget)
            shape = try shape.subtracting(PDFContour(rect: cut))
        }
        guard !shape.isEmpty else { return shape }
        let outline = try shape.transformed(grid)
        // Divide blocks only along the outline. Uniform regions need no
        // per-pixel scan and no full-size scratch bitmap.
        func visit(_ box: CGRect, _ path: PDFContour) throws {
            try charge(path, budget: &budget)
            let cell = PDFContour(rect: box)
            guard path.boundingBoxOfPath.intersects(box), try !path.intersection(cell).isEmpty else {
                try clear(box)
                return
            }
            if box.width == 1 && box.height == 1 { return }
            if try cell.subtracting(path).isEmpty { return }
            let splitX = box.width >= box.height
            let halves = box.divided(atDistance: floor((splitX ? box.width : box.height) / 2),
                                     from: splitX ? .minXEdge : .minYEdge)
            for half in [halves.slice, halves.remainder] {
                try visit(half, path.intersection(PDFContour(rect: half)))
            }
        }
        try visit(pixels, outline)
        return shape
    }
}
