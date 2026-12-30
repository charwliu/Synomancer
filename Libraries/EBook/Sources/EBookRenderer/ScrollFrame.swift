import GraphicsCore
import Metal
@_spi(Reader) import MVGPresentation
@_spi(EBook) import MVG
@_spi(Reader) import EBook
import EBookLayout

/// A completed viewport consists of non-overlapping slices of immutable MVG outputs.
/// Texture coordinates are integral device pixels, independent of reading direction.
struct ScrollFrame: Sendable {
    struct Slice: Sendable {
        let tile: RenderedTile
        let source: Rect2D
        let origin: Point2D

        func read(into base: UnsafeMutableRawPointer, stride: Int) {
            tile.texture.getBytes(base.advanced(by: Int(origin.y) * stride + Int(origin.x) * 4),
                                  bytesPerRow: stride, from: MTLRegionMake2D(
                                    Int(source.minX), Int(source.minY), Int(source.width), Int(source.height)),
                                  mipmapLevel: 0)
        }
    }

    struct Leaf: Equatable, Sendable {
        let key: EBookMetalSurface.Key
        let origin: Point2D
        let frame: Rect2D
    }

    struct Geometry: Sendable {
        let scale: Double
        let bounds: Rect2D
        let leaves: [Leaf]

        init?(_ view: EBookTextViewportSnapshot) {
            let s = Double(view.pixelsPerPoint)
            let size = Size2D(width: Double(view.pageCrop.size.width) * s, height: Double(view.pageCrop.size.height) * s)
            guard size.width.rounded() == size.width, size.height.rounded() == size.height else { return nil }
            scale = s
            bounds = Rect2D(origin: .zero, size: size)
            var items = [Leaf]()
            for fragment in view.fragments {
                guard let key = EBookMetalSurface.Key(.page(fragment.placement.page), continuous: true)
                else { return nil }
                items.append(Leaf(key: key, origin: fragment.originInViewport, frame: fragment.region))
            }
            guard !items.isEmpty else { return nil }
            leaves = items
        }

        /// Match all content in the shared area, including gaps and chapter edges.
        func translation(from old: Geometry) -> Point2D? {
            guard scale == old.scale, bounds == old.bounds else { return nil }
            for leaf in leaves {
                guard let prior = old.leaves.first(where: { $0.key == leaf.key }) else { continue }
                let x = leaf.origin.x - prior.origin.x, y = leaf.origin.y - prior.origin.y
                let dx = x * scale, dy = y * scale
                guard dx.rounded() == dx, dy.rounded() == dy, dx == 0 || dy == 0 else { return nil }
                let area = Rect2D(origin: .zero, size: Size2D(width: bounds.width / scale, height: bounds.height / scale))
                    .intersection(Rect2D(x: x, y: y, width: bounds.width / scale, height: bounds.height / scale))
                guard !area.isEmpty else { return nil }
                func clipped(_ items: [Leaf], _ x: Double, _ y: Double) -> [Leaf] {
                    items.compactMap {
                        let rect = $0.frame.offsetBy(dx: x, dy: y).intersection(area)
                        guard !rect.isEmpty else { return nil }
                        return Leaf(key: $0.key, origin: Point2D(x: $0.origin.x + x, y: $0.origin.y + y), frame: rect)
                    }
                }
                guard clipped(leaves, 0, 0) == clipped(old.leaves, x, y) else { return nil }
                return Point2D(x: dx, y: dy)
            }
            return nil
        }
    }

    let geometry: Geometry
    let slices: [Slice]
    let image: EBookMetalFrame
    func account(in budget: inout MVGTextureBudget) {
        if !image.isShared { budget.include(bytes: image.bytesPerRow * image.height) }
        for slice in slices { budget.include(slice.tile.texture) }
        for leaf in geometry.leaves { budget.include(bytes: leaf.key.imageBytes) }
    }

    struct Update: Sendable {
        let geometry: Geometry
        let retained: [Slice]
        let exposed: Rect2D
        let exact: ScrollFrame?

        init(_ current: Geometry, history: [ScrollFrame]) {
            geometry = current
            let bounds = current.bounds
            var best = bounds
            var keep = [Slice]()
            for old in history.reversed() {
                guard let delta = current.translation(from: old.geometry) else { continue }
                if delta == .zero {
                    exact = old
                    retained = []
                    exposed = .zero
                    return
                }
                let x = delta.x, y = delta.y
                let strip = x == 0
                    ? Rect2D(x: 0, y: y > 0 ? 0 : bounds.height + y, width: bounds.width, height: abs(y))
                    : Rect2D(x: x > 0 ? 0 : bounds.width + x, y: 0, width: abs(x), height: bounds.height)
                guard strip.width * strip.height < best.width * best.height else { continue }
                let slices = old.slices.compactMap { slice -> Slice? in
                    let moved = Rect2D(origin: slice.origin, size: slice.source.size).offsetBy(dx: x, dy: y)
                    let visible = moved.intersection(bounds)
                    guard !visible.isEmpty else { return nil }
                    let source = visible.offsetBy(dx: slice.source.minX - moved.minX, dy: slice.source.minY - moved.minY)
                    return Slice(tile: slice.tile, source: source, origin: visible.origin)
                }
                guard slices.count < 16 else { continue }
                best = strip
                keep = slices
            }
            retained = keep
            exposed = best
            exact = nil
        }
    }
}
