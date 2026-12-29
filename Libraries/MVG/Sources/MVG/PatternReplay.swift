import Foundation
import struct GraphicsCore.Affine2D
import enum GraphicsCore.FillRule
import struct GraphicsCore.Point2D
import struct GraphicsCore.Rect2D

// A preparation can recursively build many streams and subdivide the output.
// All vector pattern expansion contributes to the same request-local limit.
final class PatternFallbackBudget {
    private(set) var remaining: Int

    init(limit: Int = 100_000) {
        remaining = limit
    }

    func check(_ tiles: Int, cost: Int) throws {
        guard tiles <= remaining / cost else { throw MVGError.capacityExceeded }
    }

    func charge(_ tiles: Int, cost: Int) throws {
        try check(tiles, cost: cost)
        remaining -= tiles * cost
    }
}

struct RecordedPattern: Sendable {
    let tile: DisplayList
    let shape: RecordedPath
    let rule: FillRule
    let tileToUser: Affine2D
    let state: GraphicsState
    let replayCost: Int
}

struct PatternRasterKey: Hashable {
    let tile: UUID
    let width, height: Int
}

extension PageReplay {
    func drawPattern(_ pattern: RecordedPattern, in page: PagePlan, transform: Affine2D, visible: Rect2D) throws {
        let matrix = try transform.compose(pattern.state.transform).checked()
        guard pattern.state.fill > 0, !pattern.shape.path.isEmpty,
              pattern.shape.bounds.applying(matrix).intersects(canvas) else { return }
        guard let child = page.children[pattern.tile.id] else { throw MVGError.invalidResource }
        let tile = child.bounds
        let placement = try matrix.compose(pattern.tileToUser).checked()
        let width = ceil(tile.width * hypot(placement.a, placement.b))
        let height = ceil(tile.height * hypot(placement.c, placement.d))
        if !(1...16384).contains(width) || !(1...16384).contains(height)
            || ceil(width / 256) * ceil(height / 256) > 256 {
            let coverage = pattern.shape.bounds.applying(matrix).intersection(visible)
            guard !coverage.isEmpty else { return }
            try replayOversizedPattern(pattern, child: child, matrix: matrix, placement: placement, visible: coverage)
            return
        }

        // The tile is rasterized on its own integral grid. Its texture can be
        // reused by any placement with the same device-space resolution.
        let key = PatternRasterKey(tile: child.id, width: Int(width), height: Int(height))
        let index: Int
        if let existing = patternSlots[key] {
            index = existing
        } else {
            let size = PixelRect(x: 0, y: 0, width: key.width, height: key.height)
            let toPixels = Affine2D(scaleX: width / tile.width, y: height / tile.height)
                .translatedBy(x: -tile.minX, y: -tile.minY)
            let options = RenderOptions(canvas: size, pageToPixels: toPixels, region: size,
                                        antialiasing: self.options.antialiasing == .singleSample ? .singleSample : .area,
                                        textRasterization: self.options.textRasterization,
                                        textAntialiasing: self.options.textAntialiasing)
            let replay = PageReplay(options: options, wide: wide, atlas: atlasCache, patternFallbackBudget: patternFallbackBudget)
            try replay.record(child)
            index = textures.count
            textures.append(.pattern(.init(scene: replay.scene, inputs: replay.textures), size))
            patternSlots[key] = index
        }

        // Rebase modulo the tile period in Double before passing the phase to
        // the shader. Cropping or rebasing the page cannot reset the lattice.
        let origin = try placement.inverted().mapPoint(.zero) - tile.origin
        let phase = Point2D(origin.x.truncatingRemainder(dividingBy: tile.width),
                            origin.y.truncatingRemainder(dividingBy: tile.height))
        let texels = Affine2D(a: placement.a, b: placement.b, c: placement.c, d: placement.d, tx: 0, ty: 0)
            .translatedBy(x: -phase.x, y: -phase.y)
            .scaledBy(x: tile.width / width, y: tile.height / height)
        let coordinates = try texels.inverted().compose(matrix).checked()
        let path = try pattern.shape.vectorPath(coordinates, canvas: canvas, placement: texels)
        withBlend(pattern.state.blend) {
            scene.draws.append(.init(path: path,
                transform: Transform(Float(texels.a), Float(texels.b), Float(texels.c), Float(texels.d),
                                     Float(texels.tx), Float(texels.ty)),
                rule: pattern.rule, stroke: nil,
                operation: .paint(.image(index, opacity: pattern.state.fill, extend: .repeatPattern)),
                periodicImage: true))
        }
    }

    // An oversized tile can cover a small visible region. Keep its vector
    // replay bounded by the same work limit as the old SVG expansion.
    private func replayOversizedPattern(_ pattern: RecordedPattern, child: PagePlan,
                                        matrix: Affine2D, placement: Affine2D, visible: Rect2D) throws {
        let inverse = try placement.inverted()
        let corners = [
            Point2D(visible.minX, visible.minY), Point2D(visible.maxX, visible.minY),
            Point2D(visible.maxX, visible.maxY), Point2D(visible.minX, visible.maxY),
        ].map(inverse.mapPoint)
        let edges = corners.indices.map { (corners[$0], corners[($0 + 1) % corners.count]) }
        let tile = child.bounds
        func indices(_ start: Double, _ end: Double, origin: Double, period: Double) throws -> Range<Int> {
            let low = floor((start - origin) / period)
            let high = ceil((end - origin) / period)
            guard abs(low) < 1e12, abs(high) < 1e12, low <= high else { throw MVGError.capacityExceeded }
            return Int(low)..<Int(high)
        }
        let yCoordinates = corners.map(\.y)
        guard let low = yCoordinates.min(), let high = yCoordinates.max() else { return }
        let rows = try indices(low, high, origin: tile.minY, period: tile.height)
        let cost = max(pattern.replayCost, child.recording.commands.count)
        try patternFallbackBudget.check(rows.count, cost: cost)

        let mode = pattern.state.blend == .normal && pattern.state.fill == 1 ? .clip : pattern.state.blend
        scene.beginClip(try pattern.shape.vectorPath(matrix, canvas: canvas), rule: pattern.rule,
                        blend: mode, opacity: pattern.state.fill)
        defer { scene.endClip() }
        let tileVisibility = visible.integral
        for y in rows {
            try Task.checkCancellation()
            let top = tile.minY + Double(y) * tile.height
            let bottom = top + tile.height
            var minX = Double.infinity, maxX = -Double.infinity
            // Project just this strip of the visible parallelogram. Its box
            // can otherwise charge thousands of empty tiles under strong shear.
            for (start, end) in edges {
                let low = max(top, min(start.y, end.y))
                let high = min(bottom, max(start.y, end.y))
                guard low <= high else { continue }
                if start.y == end.y {
                    minX = min(minX, start.x, end.x)
                    maxX = max(maxX, start.x, end.x)
                } else {
                    let rise = end.y - start.y
                    let run = end.x - start.x
                    let a = start.x + run * ((low - start.y) / rise)
                    let b = start.x + run * ((high - start.y) / rise)
                    minX = min(minX, a, b)
                    maxX = max(maxX, a, b)
                }
            }
            guard minX <= maxX else { continue }
            let columns = try indices(minX, maxX, origin: tile.minX, period: tile.width)
            try patternFallbackBudget.charge(columns.count, cost: cost)
            for x in columns {
                try Task.checkCancellation()
                let offset = placement.translatedBy(x: Double(x) * tile.width, y: Double(y) * tile.height)
                try replay(child, transform: offset.checked(), opacity: 1, blend: .clip,
                           visibility: tileVisibility)
            }
        }
    }
}
