import Foundation
import struct GraphicsCore.Affine2D
import enum GraphicsCore.FillRule
import struct GraphicsCore.Point2D

struct RecordedPattern: Sendable {
    let tile: DisplayList
    let shape: RecordedPath
    let rule: FillRule
    let tileToUser: Affine2D
    let state: GraphicsState
}

struct PatternRasterKey: Hashable {
    let tile: UUID
    let width, height: Int
}

extension PageReplay {
    func drawPattern(_ pattern: RecordedPattern, in page: PagePlan, transform: Affine2D) throws {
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
            try replayOversizedPattern(pattern, child: child, matrix: matrix, placement: placement)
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
                                        antialiasing: .area, textRasterization: self.options.textRasterization,
                                        textAntialiasing: self.options.textAntialiasing)
            let replay = PageReplay(options: options, atlas: atlasCache)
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
                                        matrix: Affine2D, placement: Affine2D) throws {
        let visible = pattern.shape.bounds.applying(matrix).intersection(canvas)
        let local = try visible.applying(placement.inverted())
        let tile = child.bounds
        func indices(_ start: Double, _ end: Double, origin: Double, period: Double) throws -> Range<Int> {
            let low = floor((start - origin) / period)
            let high = ceil((end - origin) / period)
            guard abs(low) < 1e12, abs(high) < 1e12, low <= high else { throw MVGError.capacityExceeded }
            return Int(low)..<Int(high)
        }
        let columns = try indices(local.minX, local.maxX, origin: tile.minX, period: tile.width)
        let rows = try indices(local.minY, local.maxY, origin: tile.minY, period: tile.height)
        guard !columns.isEmpty, !rows.isEmpty else { return }
        let cost = max(1, child.recording.commands.count)
        guard columns.count <= remainingPatternFallbackCommands / cost / rows.count
        else { throw MVGError.capacityExceeded }
        remainingPatternFallbackCommands -= columns.count * rows.count * cost

        let mode = pattern.state.blend == .normal && pattern.state.fill == 1 ? .clip : pattern.state.blend
        scene.beginClip(try pattern.shape.vectorPath(matrix, canvas: canvas), rule: pattern.rule,
                        blend: mode, opacity: pattern.state.fill)
        defer { scene.endClip() }
        for y in rows {
            for x in columns {
                try Task.checkCancellation()
                let offset = placement.translatedBy(x: Double(x) * tile.width, y: Double(y) * tile.height)
                try replay(child, transform: offset.checked(), opacity: 1, blend: .clip)
            }
        }
    }
}
