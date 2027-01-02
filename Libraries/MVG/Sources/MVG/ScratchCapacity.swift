import Foundation

/// Slot counts, not bytes. Neither estimates nor feedback own textures or display lists.
struct ScratchCapacity: Sendable {
    var tiles = 0
    var blend = 0
    var dynamicCommands = 0
    var required = GeometryDemand()

    // Per-batch slot floors. Never copy these into the renderer-wide shape cache.
    struct GeometryDemand: Equatable, Sendable {
        var bins = 0
        var tiles = 0
        var lines = 0
        var segments = 0

        mutating func merge(_ other: Self) {
            bins = max(bins, other.bins)
            tiles = max(tiles, other.tiles)
            lines = max(lines, other.lines)
            segments = max(segments, other.segments)
        }
    }

    /// The same viewport can be re-recorded with a new root UUID on every frame.
    /// A collision can only change a reservation, never the contents of a frame.
    struct Shape: Hashable, Sendable {
        let columns, rows, draws, clips, depth, points: Int
        let wide: Bool

        init(_ batch: RasterBatch) {
            columns = (batch.rect.width + (batch.gridOffset.x & 15) + 15) / 16
            rows = (batch.rect.height + (batch.gridOffset.y & 15) + 15) / 16
            let e = batch.encoding
            draws = e.draws.count
            clips = e.clips
            depth = e.clipDepth
            points = e.points.count
            wide = e.wide
        }

        // A PDF page commonly has paper, a background image, text and
        // nested clips. Decorative paths can cover more tiles than their
        // count suggests. Cap speculation at three extra page layers.
        var pdfTiles: Int {
            let layers = min(draws - clips / 2, depth + 3 + min(3, draws / 128))
            return columns * rows * layers
        }

        var hasDensePDFClips: Bool {
            let clipPairs = clips / 2
            return depth > 4 && clipPairs >= 256 && clipPairs >= draws / 4
        }

        var densePDFEstimate: ScratchCapacity {
            guard hasDensePDFClips else { return .init() }
            let clipPairs = clips / 2
            let tileCount = columns * rows
            // Clip-heavy transparency can cover the same tiles thousands of
            // times. END_CLIP has no tile storage. Limit the extra coverage to
            // ten bins per clip pair or the total draw coverage, whichever is smaller.
            let tiles = min(tileCount * (draws - clipPairs), pdfTiles + clipPairs * (10 * 256))
            // When clip pairs outnumber output tiles, bound the estimate to
            // keep the shared arena packable. Spread-out draws can afford more
            // command words per tile entry. GPU counters refine either estimate.
            let commands = clipPairs >= tileCount ? (tiles * 3 + 1) / 2 : tiles * 8
            return .init(tiles: tiles, dynamicCommands: commands,
                         required: .init(lines: points * 2, segments: points * 7))
        }

        var estimate: ScratchCapacity {
            guard depth > 0 else { return .init() }
            // A nested viewport typically covers the active clip chain, paper
            // and one text surface. END_CLIP does not allocate tiles.
            let layers = min(draws - clips / 2, depth + 2)
            // coarse.metal keeps the first four levels inline. For rectangular
            // clips the boundary tiles are the likely spill sites. Nonrectangular
            // clips and overlapping groups can exceed this initial estimate.
            let boundary = min(columns * rows, 2 * (columns + rows))
            return .init(tiles: columns * rows * layers,
                         blend: boundary * 256 * max(0, depth - 4))
        }
    }
}

/// Bounded per renderer. Record only overflowing slots and leave the existing
/// per-list exponential retry in charge of all other GPU failure flags.
final class ScratchHistory: @unchecked Sendable {
    private let lock = NSLock()
    private var entries = [ScratchCapacity.Shape: ScratchCapacity]()
    private var order = [ScratchCapacity.Shape]()

    func capacity(for shape: ScratchCapacity.Shape) -> ScratchCapacity {
        var result = shape.estimate
        if let previous = lock.withLock({ entries[shape] }) {
            result.tiles = max(result.tiles, previous.tiles)
            result.blend = max(result.blend, previous.blend)
        }
        return result
    }

    func record(_ shape: ScratchCapacity.Shape, tiles: Int, blend: Int) {
        guard tiles > 0 || blend > 0 else { return }
        lock.withLock {
            if entries[shape] == nil {
                if order.count == 128 { entries.removeValue(forKey: order.removeFirst()) }
                order.append(shape)
            }
            var value = entries[shape] ?? .init()
            value.tiles = max(value.tiles, tiles)
            value.blend = max(value.blend, blend)
            entries[shape] = value
        }
    }
}
