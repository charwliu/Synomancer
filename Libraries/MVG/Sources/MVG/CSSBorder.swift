import Foundation
import CoreGraphics

private extension RGBA {
    func shaded(_ dark: Bool) -> RGBA {
        func channel(_ x: Float) -> Float { dark ? x * 0.72 : x + (1 - x) * 0.28 }
        return RGBA(channel(value.x), channel(value.y), channel(value.z), value.w)
    }
}

extension MVGRecorder {
    func borders(_ box: CSSBox, _ geometry: CSSGeometry) throws {
        let sides = box.borders.values
        guard sides.contains(where: { $0.used > 0 && $0.color.value.w > 0 }) else { return }
        let outer = geometry.outer, inner = geometry.inner
        let outside = outer.path, inside = inner.path
        let uniform = sides.allSatisfy { $0 == sides[0] }
        if uniform && sides[0].style == .solid {
            try fill(outside.elements64 + inside.elements64, paint: .solid(sides[0].color), rule: .evenOdd)
            return
        }

        func edge(_ f: Double) -> CGPath {
            if f == 0 { return outside }
            if f == 1 { return inside }
            return outer.inset(geometry.widths, by: f).path
        }
        func ring(_ start: Double, _ end: Double) -> CGPath {
            let a = edge(start), b = edge(end)
            return b.isEmpty ? a : a.subtracting(b)
        }
        let border = ring(0, 1)
        let corners = outer.vertices, centers = inner.centers
        var pieces = [(RGBA, CGPath)]()
        for (i, side) in sides.enumerated() where side.used > 0 && side.color.value.w > 0 {
            try Task.checkCancellation()
            let next = (i + 1) % 4
            let wedge = CGMutablePath()
            wedge.addLines(between: [corners[i], corners[next], centers[next], centers[i]])
            wedge.closeSubpath()
            let continuous = uniform && (side.style == .double || side.style == .dotted || side.style == .dashed)
            func append(_ path: CGPath, _ color: RGBA) {
                let part = continuous ? path : path.intersection(wedge)
                guard !part.isEmpty else { return }
                // Avoid antialiased diagonal seams between equal adjacent sides.
                if let index = pieces.firstIndex(where: { $0.0 == color }) {
                    pieces[index].1 = pieces[index].1.union(part)
                } else { pieces.append((color, part)) }
            }

            let topOrLeft = i == 0 || i == 3
            switch side.style {
            case .none, .hidden: continue
            case .solid: append(border, side.color)
            case .double:
                append(ring(0, 1.0 / 3), side.color)
                append(ring(2.0 / 3, 1), side.color)
            case .inset, .outset:
                append(border, side.color.shaded((side.style == .inset) == topOrLeft))
            case .groove, .ridge:
                let dark = (side.style == .groove) == topOrLeft
                append(ring(0, 0.5), side.color.shaded(dark))
                append(ring(0.5, 1), side.color.shaded(!dark))
            case .dotted, .dashed:
                let dotted = side.style == .dotted, width = side.used
                let lengths: [CGFloat] = dotted ? [width * 0.01, width * 2] : [width * 3, width * 2]
                guard 2 * (box.bounds.width + box.bounds.height) / (lengths[0] + lengths[1]) <= 4096
                else { throw MVGError.capacityExceeded }
                let path = edge(0.5).copy(dashingWithPhase: 0, lengths: lengths)
                let outline = path.copy(strokingWithWidth: width, lineCap: dotted ? .round : .butt,
                                        lineJoin: .miter, miterLimit: 2)
                append(outline.intersection(border), side.color)
            }
            if continuous { break }
        }
        for (color, path) in pieces {
            try fill(path.elements64, paint: .solid(color), rule: .evenOdd)
        }
    }
}
