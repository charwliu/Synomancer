import struct GraphicsCore.StrokeStyle
import struct GraphicsCore.Affine2D
import struct GraphicsCore.Rect2D
import enum GraphicsCore.PathElement2D
import struct GraphicsCore.Point2D
import CoreGraphics

extension RecordedPath {
    /// Restrict distant controls before conversion to Float. A contour entirely in
    /// one exterior half-plane can follow a chord in that same half-plane without
    /// changing winding anywhere in the sample. Never drop a contour's closing edge.
    func localized(to canvas: Rect2D, transform: Affine2D, stroke: StrokeStyle?) throws -> RecordedPath {
        let box = bounds.applying(transform)
        let limit = Rect2D(x: -32768, y: -32768, width: 65536, height: 65536)
        guard !limit.contains(box), !path.isEmpty else { return self }
        let reach = (stroke?.width ?? 0) * max(2, stroke?.miterLimit ?? 0) *
            max(abs(transform.a) + abs(transform.c), abs(transform.b) + abs(transform.d))
        let safe = canvas.insetBy(dx: -reach - 16, dy: -reach - 16)
        guard limit.contains(safe) else { throw MVGError.invalidGeometry }
        let inverse = try transform.inverted()
        var output = [PathElement2D]()
        func bounded(_ p: Point2D) -> Point2D {
            inverse.mapPoint(.init(max(-32768, min(32768, p.x)), max(-32768, min(32768, p.y))))
        }
        func segment(_ controls: [Point2D], depth: Int = 0) throws {
            guard depth < 64, controls.allSatisfy(\.finitePoint) else { throw MVGError.invalidGeometry }
            let last = controls[controls.count - 1]
            if controls.allSatisfy({ $0.x < safe.minX }) || controls.allSatisfy({ $0.x > safe.maxX }) ||
                controls.allSatisfy({ $0.y < safe.minY }) || controls.allSatisfy({ $0.y > safe.maxY }) {
                output.append(.line(bounded(last)))
            } else if controls.allSatisfy({ abs($0.x) <= 32768 && abs($0.y) <= 32768 }) {
                switch controls.count {
                case 2: output.append(.line(bounded(last)))
                case 3: output.append(.quad(bounded(controls[1]), bounded(last)))
                default: output.append(.cubic(bounded(controls[1]), bounded(controls[2]), bounded(last)))
                }
            } else {
                try Task.checkCancellation()
                // de Casteljau subdivision at t = 1/2 in pixel-space Double.
                var row = controls
                var left = [controls[0]], right = [last]
                while row.count > 1 {
                    row = zip(row, row.dropFirst()).map { $0 * 0.5 + $1 * 0.5 }
                    left.append(row[0])
                    right.append(row[row.count - 1])
                }
                try segment(left, depth: depth + 1)
                try segment(right.reversed(), depth: depth + 1)
            }
        }
        var start = Point2D.zero, previous = Point2D.zero
        var open = false
        func closeContour() throws {
            if previous != start { try segment([previous, start]) }
            output.append(.close)
            previous = start
            open = false
        }
        for element in path {
            switch element {
            case .move(let point):
                if open && stroke == nil { try closeContour() }
                start = transform.mapPoint(point)
                guard start.finitePoint else { throw MVGError.invalidGeometry }
                previous = start
                output.append(.move(bounded(start)))
                continue
            case .close: try closeContour(); continue
            case .line(let point):
                let end = transform.mapPoint(point)
                try segment([previous, end])
                previous = end
            case .quad(let a, let point):
                let end = transform.mapPoint(point)
                try segment([previous, transform.mapPoint(a), end])
                previous = end
            case .cubic(let a, let b, let point):
                let end = transform.mapPoint(point)
                try segment([previous, transform.mapPoint(a), transform.mapPoint(b), end])
                previous = end
            }
            open = true
        }
        if open && stroke == nil { try closeContour() }
        return try RecordedPath(output)
    }
}
