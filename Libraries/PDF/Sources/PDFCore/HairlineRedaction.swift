import CoreGraphics
@_spi(Rendering) import GraphicsCore

/// Clip centerlines, never the painted width. A PDF hairline has no fixed
/// page-space width. Expanding it to a filled outline would bake in a DPI.
struct HairlineRedaction {
    let clip: CGRect
    let masks: [CGRect]

    func retained(_ path: PDFContour, pen: StrokeStyle, space: PDFStrokeSpace,
                  budget: inout Int) throws -> PDFContour {
        let center: PDFContour
        if pen.dash.isEmpty {
            center = path
        } else {
            // Match MVG's user-space dash subdivision before removing any
            // portion of the line. Every surviving run is then solid.
            let local = try Geometry64.apply(Geometry64.inverse(space.userToPage), to: path.elements)
            center = try PDFContour(Geometry64.apply(space.userToPage, to: pen.dashedPath(local)))
        }
        var result = [PathElement2D]()
        func point2(_ p: CGPoint) -> Point2D { Point2D(x: p.x, y: p.y) }
        var start = CGPoint.zero, current = CGPoint.zero
        var connected = false, intact = true
        var count = 0

        // Intersect the parameter range of a straight segment with the
        // clip and subtract the sorted union of masked intervals. This
        // emits one line per visible span, even with overlapping masks.
        func cutLine(_ a: CGPoint, _ b: CGPoint) throws {
            let dx = b.x - a.x, dy = b.y - a.y
            guard dx.isFinite, dy.isFinite else { throw PDFUnsupported("hairline delta") }
            func interval(_ rect: CGRect) -> ClosedRange<Double>? {
                var lo: Double = 0, hi: Double = 1
                func intersect(_ origin: Double, _ delta: Double, _ low: Double, _ high: Double) -> Bool {
                    if delta == 0 { return low <= origin && origin <= high }
                    let p = (low - origin) / delta, q = (high - origin) / delta
                    lo = max(lo, min(p, q))
                    hi = min(hi, max(p, q))
                    return lo < hi
                }
                guard intersect(a.x, dx, rect.minX, rect.maxX),
                      intersect(a.y, dy, rect.minY, rect.maxY) else { return nil }
                return lo...hi
            }
            func point(_ t: Double) -> CGPoint {
                if t == 0 { return a }
                if t == 1 { return b }
                return CGPoint(x: a.x + t * dx, y: a.y + t * dy)
            }
            guard let visible = interval(clip) else {
                connected = false
                intact = false
                return
            }
            var cursor = visible.lowerBound
            let end = visible.upperBound
            func emit(to limit: Double) {
                guard cursor < limit else { return }
                if !connected || cursor > 0 { result.append(.move(point2(point(cursor)))) }
                result.append(.line(point2(point(limit))))
                connected = true
            }
            for cut in masks.compactMap(interval).sorted(by: { $0.lowerBound < $1.lowerBound }) {
                if cut.lowerBound >= end { break }
                if cut.upperBound <= cursor { continue }
                emit(to: cut.lowerBound)
                cursor = cut.upperBound
                connected = false
                intact = false
            }
            emit(to: end)
            if end < 1 { connected = false }
            if visible.lowerBound > 0 || end < 1 { intact = false }
        }

        // Test the convex hull's bounding box, including all control points.
        // Explicit comparisons also cover horizontal and vertical lines.
        func append(_ points: [CGPoint], depth: Int = 0, closing: Bool = false) throws {
            budget -= 1 + masks.count
            count += 1
            guard budget >= 0, count <= 500_000 else { throw PDFUnsupported("hairline clipping complexity") }
            if count.isMultiple(of: 1024) { try Task.checkCancellation() }
            var box = CGRect.null
            for p in points {
                guard abs(p.x) <= 1e7, abs(p.y) <= 1e7 else {
                    throw PDFUnsupported("hairline coordinates")
                }
                box = box.union(CGRect(origin: p, size: .zero))
            }
            func outside(_ r: CGRect) -> Bool {
                box.maxX < r.minX || box.minX > r.maxX || box.maxY < r.minY || box.minY > r.maxY
            }
            func inside(_ r: CGRect) -> Bool {
                box.minX >= r.minX && box.maxX <= r.maxX && box.minY >= r.minY && box.maxY <= r.maxY
            }
            if outside(clip) || masks.contains(where: inside) {
                connected = false
                intact = false
                return
            }
            if inside(clip) && masks.allSatisfy(outside) {
                if !connected { result.append(.move(point2(points[0]))) }
                if closing && intact {
                    result.append(.close)
                } else if points.count == 2 {
                    result.append(.line(point2(points[1])))
                } else if points.count == 3 {
                    result.append(.quad(point2(points[1]), point2(points[2])))
                } else {
                    result.append(.cubic(point2(points[1]), point2(points[2]), point2(points[3])))
                }
                connected = true
                return
            }
            if points.count == 2 {
                try cutLine(points[0], points[1])
                return
            }
            // Discard only the unresolved boundary sliver, well inside the
            // 0.01 pt safety margin. Never approximate a curve by a chord.
            if max(box.width, box.height) <= 0.0001 {
                connected = false
                intact = false
                return
            }
            guard depth < 48 else { throw PDFUnsupported("hairline subdivision depth") }
            var row = points, left = [points[0]], right = [points[points.count - 1]]
            while row.count > 1 {
                for index in 0..<(row.count - 1) {
                    let a = row[index], b = row[index + 1]
                    row[index] = CGPoint(x: (a.x + b.x) / 2, y: (a.y + b.y) / 2)
                }
                row.removeLast()
                left.append(row[0])
                right.append(row[row.count - 1])
            }
            try append(left, depth: depth + 1)
            try append(right.reversed(), depth: depth + 1)
        }

        for element in center.elements {
            switch element {
            case .move(let point):
                start = try PDFGeometry.point(point)
                current = start
                connected = false
                intact = true
            case .line(let point):
                let end = try PDFGeometry.point(point)
                try append([current, end])
                current = end
            case .quad(let a, let point):
                let end = try PDFGeometry.point(point)
                try append([current, PDFGeometry.point(a), end])
                current = end
            case .cubic(let a, let b, let point):
                let end = try PDFGeometry.point(point)
                try append([current, PDFGeometry.point(a), PDFGeometry.point(b), end])
                current = end
            case .close:
                try append([current, start], closing: true)
                current = start
                connected = false
            }
        }
        return try PDFContour(result)
    }
}
