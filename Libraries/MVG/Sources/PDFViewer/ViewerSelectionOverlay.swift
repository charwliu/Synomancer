import PDFCore
import SwiftUI

/// A stable spatial key keeps the untouched part of a selection intact even
/// when extending backwards changes every character index.
struct ViewerSelectionOverlay: View {
    let quads: [PDFTextQuad]
    let factor: CGFloat

    var color: Color = .blue

    private struct Cell: Hashable {
        let x, y: Int
    }

    private struct Tile: View, Equatable {
        let color: Color
        let rect: CGRect
        let factor: CGFloat
        let quads: [PDFTextQuad]

        var body: some View {
            Path { path in
                for quad in quads {
                    path.addLines(quad.points.map {
                        CGPoint(x: $0.x * factor - rect.minX, y: $0.y * factor - rect.minY)
                    })
                    path.closeSubpath()
                }
            }
            .fill(color.opacity(0.28))
            .frame(width: rect.width, height: rect.height)
            .clipped(antialiased: false)
            .position(x: rect.midX, y: rect.midY)
        }
    }

    private func tiles(in size: CGSize) -> [Cell: [PDFTextQuad]] {
        let viewport = CGRect(origin: .zero, size: size)
        var result = [Cell: [PDFTextQuad]]()
        for quad in quads {
            let box = quad.points.reduce(CGRect.null) { rect, point in
                rect.union(CGRect(origin: CGPoint(x: point.x * factor, y: point.y * factor), size: .zero))
            }.intersection(viewport)
            guard !box.isEmpty else { continue }
            for y in Int(box.minY / 128)...Int(box.maxY / 128) {
                for x in Int(box.minX / 256)...Int(box.maxX / 256) {
                    result[Cell(x: x, y: y), default: []].append(quad)
                }
            }
        }
        return result
    }

    var body: some View {
        GeometryReader { geometry in
            let cells = tiles(in: geometry.size)
            let ordered = cells.keys.sorted { ($0.y, $0.x) < ($1.y, $1.x) }
            ForEach(ordered, id: \.self) { cell in
                Tile(color: color, rect: CGRect(x: cell.x * 256, y: cell.y * 128, width: 256, height: 128),
                     factor: factor, quads: cells[cell] ?? []).equatable()
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

/// Adjacent chunks share one endpoint. The round caps cover their join.
struct ViewerInkOverlay: View {
    let points: [CGPoint]
    let width: CGFloat
    let color: Color

    private struct Segment: View, Equatable {
        let points: [CGPoint]
        let width: CGFloat
        let color: Color

        var body: some View {
            let rect = points.reduce(CGRect.null) { $0.union(CGRect(origin: $1, size: .zero)) }
                .insetBy(dx: -width, dy: -width)
            Path { path in
                path.addLines(points.map { CGPoint(x: $0.x - rect.minX, y: $0.y - rect.minY) })
            }
            .stroke(color, style: StrokeStyle(lineWidth: width, lineCap: .round, lineJoin: .round))
            .frame(width: rect.width, height: rect.height)
            .position(x: rect.midX, y: rect.midY)
        }
    }

    var body: some View {
        let count = (points.count + 30) / 32
        ZStack {
            ForEach(0..<count, id: \.self) { index in
                let start = index * 32
                Segment(points: Array(points[start..<min(start + 33, points.count)]),
                        width: width, color: color).equatable()
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}
