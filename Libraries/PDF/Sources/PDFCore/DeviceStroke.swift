import CoreGraphics
import GraphicsCore

extension PDFStrokeSpace {
    /// Resolve an already dashed centerline in page coordinates. Use the
    /// complete page grid even when replaying a single off-origin tile.
    @_spi(PDFRendering) public func devicePen(_ center: [PathElement2D], width: Double, scale: CGSize) throws
        -> (center: [PathElement2D], pageToPen: Affine2D) {
        try devicePen(center, width: width, scale: Size2D(scale))
    }

    func devicePen(_ center: [PathElement2D], width: Double, scale: Size2D) throws
        -> (center: [PathElement2D], pageToPen: Affine2D) {
        guard scale.width.isFinite, scale.height.isFinite, scale.width > 0, scale.height > 0 else {
            throw PDFUnsupported("stroke device scale")
        }
        var pen = Affine2D(a: scale.width, b: 0, c: 0, d: scale.height, tx: 0, ty: 0)
        guard adjust else { return (center, pen) }
        // Project the pen onto both axes. Keep its shear while rounding
        // each projected diameter separately. Hairlines are one pixel.
        let t = userToPage
        let x = width * hypot(t.a, t.c) * scale.width
        let y = width * hypot(t.b, t.d) * scale.height
        let w = hairline ? 1 : max(1, x.rounded())
        let h = hairline ? 1 : max(1, y.rounded())
        if !hairline {
            let fx = w / x, fy = h / y
            pen = try Geometry64.inverse(Affine2D(a: t.a * fx, b: t.b * fy, c: t.c * fx, d: t.d * fy, tx: 0, ty: 0))
        }
        return (alignedLines(center, scale: scale, width: Size2D(width: w, height: h)), pen)
    }

    // Align parallel stroke edges to the absolute page grid. Each vertex
    // can receive its x and y from different segments, including the closing
    // edge of a rectangle. Leave curved subpaths continuous.
    private func alignedLines(_ path: [PathElement2D], scale: Size2D, width: Size2D) -> [PathElement2D] {
        var result = path
        func snap(_ value: Double, _ factor: Double, _ width: Double) -> Double {
            let phase = width.truncatingRemainder(dividingBy: 2) * 0.5
            return (floor(value * factor - phase + 0.5 + 1e-9) + phase) / factor
        }
        func vertex(_ item: PathElement2D) -> Point2D? {
            switch item {
            case .move(let p), .line(let p): return p
            default: return nil
            }
        }
        func align(_ i: Int, _ j: Int) {
            guard let a = vertex(path[i]), let b = vertex(path[j]), a != b else { return }
            let vertical = abs(a.x - b.x) < 1e-9
            guard vertical || abs(a.y - b.y) < 1e-9 else { return }
            let x = snap(a.x, scale.width, width.width)
            let y = snap(a.y, scale.height, width.height)
            func update(_ index: Int) {
                guard let old = vertex(result[index]) else { return }
                let point = vertical ? Point2D(x: x, y: old.y) : Point2D(x: old.x, y: y)
                if case .move = result[index] { result[index] = .move(point) }
                else { result[index] = .line(point) }
            }
            update(i)
            update(j)
        }
        var start = 0
        while start < path.count {
            var end = start + 1
            var straight = true
            while end < path.count {
                if case .move = path[end] { break }
                switch path[end] {
                case .quad, .cubic: straight = false
                default: break
                }
                end += 1
            }
            if straight {
                for i in (start + 1)..<end {
                    if case .close = path[i] {
                        if i > start + 2, vertex(path[i - 1]) == vertex(path[start]) {
                            align(i - 2, start)
                            align(i - 1, start + 1)
                        } else { align(i - 1, start) }
                    } else { align(i - 1, i) }
                }
            }
            start = end
        }
        return result
    }
}
