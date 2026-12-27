import enum GraphicsCore.PathElement2D
import Foundation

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
            try fill(outside + inside, paint: .solid(sides[0].color), rule: .evenOdd)
            return
        }

        func edge(_ f: Double) -> [PathElement2D] {
            if f == 0 { return outside }
            if f == 1 { return inside }
            return outer.inset(geometry.widths, by: f).path
        }
        func ring(_ start: Double, _ end: Double) -> [PathElement2D] {
            let a = edge(start), b = edge(end)
            return a + b
        }
        let border = ring(0, 1)
        let corners = outer.vertices, centers = inner.centers
        var pieces = [(color: RGBA, path: [PathElement2D], clip: [PathElement2D], dashed: Bool)]()
        for (i, side) in sides.enumerated() where side.used > 0 && side.color.value.w > 0 {
            try Task.checkCancellation()
            let next = (i + 1) % 4
            let wedge: [PathElement2D] = [.move(corners[i]), .line(corners[next]),
                                          .line(centers[next]), .line(centers[i]), .close]
            let continuous = uniform && (side.style == .double || side.style == .dotted || side.style == .dashed)
            func append(_ path: [PathElement2D], _ color: RGBA, dashed: Bool = false) {
                guard !path.isEmpty else { return }
                // Clip matching sides together to avoid diagonal seams.
                if let index = pieces.firstIndex(where: { $0.color == color && $0.path == path && $0.dashed == dashed }) {
                    pieces[index].clip += wedge
                } else { pieces.append((color, path, continuous ? [] : wedge, dashed)) }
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
                let lengths: [Double] = dotted ? [width * 0.01, width * 2] : [width * 3, width * 2]
                guard 2 * (box.bounds.width + box.bounds.height) / (lengths[0] + lengths[1]) <= 4096
                else { throw MVGError.capacityExceeded }
                let path = try RecordedPath(edge(0.5)).stroked(.init(width: width,
                    startCap: dotted ? .round : .butt, endCap: dotted ? .round : .butt,
                    miterLimit: 2, dash: lengths))
                append(path.path, side.color, dashed: true)
            }
            if continuous { break }
        }
        for piece in pieces {
            try save()
            if !piece.clip.isEmpty { try clip(piece.clip, rule: .nonZero) }
            if piece.dashed { try clip(border, rule: .evenOdd) }
            try fill(piece.path, paint: .solid(piece.color), rule: piece.dashed ? .nonZero : .evenOdd)
            try restore()
        }
    }
}
