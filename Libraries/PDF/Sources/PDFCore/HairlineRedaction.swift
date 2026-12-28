import CoreGraphics
@_spi(Rendering) import GraphicsCore
import GraphicsCoreCG

/// Clip centerlines, never the painted width. A PDF hairline has no fixed
/// page-space width. Expanding it to a filled outline would bake in a DPI.
struct HairlineRedaction {
    let clip: CGRect
    let masks: [CGRect]

    func retained(_ path: CGPath, pen: StrokeStyle, space: PDFStrokeSpace,
                  budget: inout Int) throws -> CGPath {
        let center: CGPath
        if pen.dash.isEmpty {
            center = path
        } else {
            // Match MVG's user-space dash subdivision before removing any
            // portion of the line. Every surviving run is then solid.
            var forward = try GraphicsCG.transform(space.userToPage)
            var inverse = forward.inverted()
            let local = try require(path.copy(using: &inverse))
            let dashed = try pen.dashedPath(GraphicsCG.path(local))
            center = try require(GraphicsCG.path(dashed).copy(using: &forward))
        }
        let result = CGMutablePath()
        var start = CGPoint.zero, current = CGPoint.zero
        var connected = false, intact = true
        var count = 0

        // Intersect the parameter range of a straight segment with the
        // clip and subtract the sorted union of masked intervals. This
        // emits one line per visible span, even with overlapping masks.
        func cutLine(_ a: CGPoint, _ b: CGPoint) throws {
            let dx = b.x - a.x, dy = b.y - a.y
            guard dx.isFinite, dy.isFinite else { throw PDFUnsupported("hairline delta") }
            func interval(_ rect: CGRect) -> ClosedRange<CGFloat>? {
                var lo: CGFloat = 0, hi: CGFloat = 1
                func intersect(_ origin: CGFloat, _ delta: CGFloat, _ low: CGFloat, _ high: CGFloat) -> Bool {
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
            func point(_ t: CGFloat) -> CGPoint {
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
            func emit(to limit: CGFloat) {
                guard cursor < limit else { return }
                if !connected || cursor > 0 { result.move(to: point(cursor)) }
                result.addLine(to: point(limit))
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
                if !connected { result.move(to: points[0]) }
                if closing && intact {
                    result.closeSubpath()
                } else if points.count == 2 {
                    result.addLine(to: points[1])
                } else if points.count == 3 {
                    result.addQuadCurve(to: points[2], control: points[1])
                } else {
                    result.addCurve(to: points[3], control1: points[1], control2: points[2])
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

        for element in try GraphicsCG.path(center) {
            switch element {
            case .move(let point):
                start = try GraphicsCG.point(point)
                current = start
                connected = false
                intact = true
            case .line(let point):
                let end = try GraphicsCG.point(point)
                try append([current, end])
                current = end
            case .quad(let a, let point):
                let end = try GraphicsCG.point(point)
                try append([current, GraphicsCG.point(a), end])
                current = end
            case .cubic(let a, let b, let point):
                let end = try GraphicsCG.point(point)
                try append([current, GraphicsCG.point(a), GraphicsCG.point(b), end])
                current = end
            case .close:
                try append([current, start], closing: true)
                current = start
                connected = false
            }
        }
        return result
    }
}
