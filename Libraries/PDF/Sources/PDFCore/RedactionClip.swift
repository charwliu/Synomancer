import Foundation
import GraphicsCore

/// Rectangular intersections stay cheap for ordinary pages. A nonrectangular
/// clip is applied to the retained geometry before anything is serialized.
struct RedactionClip {
    var rectangles: [Rect2D]
    var contour: PDFContour?
    private var cost = 0

    init(_ paper: Rect2D) { rectangles = [paper] }

    private func charge(_ path: PDFContour, budget: inout Int) throws {
        let count = path.elements.count
        budget -= count + cost
        guard budget >= 0, count <= 500_000 else { throw PDFUnsupported("redaction contour complexity") }
    }

    func intersect(_ path: PDFContour, rule: FillRule, budget: inout Int) throws -> PDFContour {
        guard let contour else { return path }
        try charge(path, budget: &budget)
        var rect = Rect2D.zero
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
    func imageContour(in visible: Rect2D, grid: Affine2D, pixels: Rect2D, cuts: [Rect2D],
                      budget: inout Int, clear: (Rect2D) throws -> Void) throws -> PDFContour? {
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
        func visit(_ box: Rect2D, _ path: PDFContour) throws {
            try charge(path, budget: &budget)
            let cell = PDFContour(rect: box)
            guard path.boundingBoxOfPath.intersects(box), try !path.intersection(cell).isEmpty else {
                try clear(box)
                return
            }
            if box.width == 1 && box.height == 1 { return }
            if try cell.subtracting(path).isEmpty { return }
            let splitX = box.width >= box.height
            let dx = splitX ? floor(box.width / 2) : 0
            let dy = splitX ? 0 : floor(box.height / 2)
            let first = Rect2D(x: box.minX, y: box.minY, width: splitX ? dx : box.width, height: splitX ? box.height : dy)
            let second = Rect2D(x: box.minX + dx, y: box.minY + dy, width: box.width - dx, height: box.height - dy)
            for half in [first, second] {
                try visit(half, path.intersection(PDFContour(rect: half)))
            }
        }
        try visit(pixels, outline)
        return shape
    }
}
