@_spi(PDFRendering) import PDFCore
import SwiftUI

extension PDFCloudBorder {
    func preview(scale: CGFloat = 1) -> Path {
        let map = CGAffineTransform(scaleX: scale, y: scale)
        var path = Path()
        path.move(to: start.applying(map))
        for curve in curves {
            path.addCurve(to: curve.end.applying(map), control1: curve.first.applying(map),
                          control2: curve.second.applying(map))
        }
        path.closeSubpath()
        return path
    }
}

/// The drag preview lives above the Metal layers. Only the final edit creates a revision.
struct ViewerShapeHandles: View {
    let item: PDFReadingAnnotation
    let pen: PDFAnnotationStroke
    let size: CGSize
    let scope: UUID
    let scale: CGFloat
    let commit: ([CGPoint]) -> Void
    @GestureState private var drag: (Int, CGSize)?

    private var rectangular: Bool { item.kind == "Square" || item.kind == "Circle" }
    private var vertices: [CGPoint] {
        if rectangular {
            return PDFCloudBorder.corners(CGRect(origin: item.shapePoints[0], size: .zero)
                .union(CGRect(origin: item.shapePoints[1], size: .zero)))
        }
        return item.shapePoints
    }

    private func adjusted(_ index: Int, _ delta: CGSize) -> [CGPoint] {
        var points = vertices
        guard points.indices.contains(index), scale > 0 else { return item.shapePoints }
        let initial = points[index]
        let x = min(size.width, max(0, initial.x + delta.width / scale))
        let y = min(size.height, max(0, initial.y + delta.height / scale))
        points[index] = CGPoint(x: x, y: y)
        if rectangular {
            let other = points[(index + 2) % 4]
            guard abs(other.x - x) > 2, abs(other.y - y) > 2 else { return item.shapePoints }
            return [points[index], other]
        }
        if points.count == 2 && hypot(points[0].x - points[1].x, points[0].y - points[1].y) < 2 {
            return item.shapePoints
        }
        return points
    }

    private func outline(_ points: [CGPoint]) -> Path {
        let map = CGAffineTransform(scaleX: scale, y: scale)
        let rect = CGRect(origin: points[0], size: .zero).union(CGRect(origin: points[1], size: .zero))
        if let intensity = pen.cloudIntensity {
            let cloud = rectangular
                ? try? PDFCloudBorder(box: rect, ellipse: item.kind == "Circle", width: pen.width, intensity: intensity)
                : try? PDFCloudBorder(points, width: pen.width, intensity: intensity)
            if let cloud { return cloud.preview(scale: scale) }
        }
        if rectangular { return item.kind == "Circle" ? Path(ellipseIn: rect.applying(map)) : Path(rect.applying(map)) }
        var path = Path()
        path.addLines(points.map { $0.applying(map) })
        if item.kind == "Polygon" { path.closeSubpath() }
        return path
    }

    var body: some View {
        let controls = vertices
        if let drag {
            outline(adjusted(drag.0, drag.1)).stroke(Color.accentColor, lineWidth: 1.5).allowsHitTesting(false)
        }
        ForEach(controls.indices, id: \.self) { index in
            let offset = drag?.0 == index ? drag?.1 ?? .zero : .zero
            Circle().fill(.white).overlay(Circle().stroke(Color.accentColor, lineWidth: 1.5))
                .frame(width: 9, height: 9)
                .frame(width: 24, height: 24).contentShape(Rectangle())
                .highPriorityGesture(DragGesture(minimumDistance: 1, coordinateSpace: .named(scope))
                    .updating($drag) { value, state, _ in state = (index, value.translation) }
                    .onEnded { value in
                        let next = adjusted(index, value.translation)
                        if next != item.shapePoints { commit(next) }
                    })
                .position(x: controls[index].x * scale + offset.width, y: controls[index].y * scale + offset.height)
        }
    }
}
