import Foundation
@_spi(Rendering) import GraphicsCore

private extension Affine2D {
    var mapsGridAxes: Bool {
        (b == 0 && c == 0 && a != 0 && d != 0) ||
        (a == 0 && d == 0 && b != 0 && c != 0)
    }

    // Map distances without translation. A quarter turn exchanges the
    // source axes even when the inner frame already has unequal insets.
    func gridInset(_ inset: Size2D) -> Size2D {
        Size2D(width: abs(a) * inset.width + abs(c) * inset.height,
               height: abs(b) * inset.width + abs(d) * inset.height)
    }
}

extension SVGScene {
    /// Draw small solid rectangular patterns on the destination pixel grid.
    /// Intersecting the geometry avoids resampling nested tiles and applying
    /// two antialiased coverage masks to the same fractional edge.
    @_spi(MVG)
    public func rectangularPattern(_ path: [PathElement2D], content: SVGInstance, tile: Rect2D,
                                   toUser: Affine2D, budget: inout Int) throws -> [([PathElement2D], Paint)]? {
        guard let target = PatternGeometry.rectangle(path), budget > 0 else { return nil }
        let allowance = min(budget, 4_096)
        var geometry = PatternGeometry(definitions: table, remaining: allowance)
        defer { budget -= allowance - geometry.remaining }
        return try geometry.tiles(content, cell: tile, mapping: toUser, target: target, depth: 0)?
            .map { ($0.rect.outline, $0.paint) }
    }

    // Match the frame and its pen in tile coordinates. An axis-aligned
    // reflection changes the order of the edges but not the inset signs.
    private func gridStroke(_ id: SVGInstance, tile: Rect2D, depth: Int = 0) -> (ink: Brush, inset: Size2D)? {
        guard depth < 8, let commands = table[id], commands.count <= 32 else { return nil }
        var stack = [Affine2D.identity]
        var result: (Brush, Size2D)?
        var underlay: Size2D?
        for command in commands {
            guard let current = stack.last else { return nil }
            switch command {
            case .push(_, let t):
                guard t.mapsGridAxes,
                      let next = try? Geometry64.compose(current, t) else { return nil }
                stack.append(next)
            case .pop:
                guard stack.count > 1 else { return nil }
                stack.removeLast()
            case .pattern(_, _, let child, let cell, let t):
                // The nested fill is clipped to its own path. Its entire ink
                // must lie inside the later opaque stroke on this same lattice.
                guard result == nil, underlay == nil, t.mapsGridAxes,
                      let placement = try? Geometry64.compose(current, t),
                      (try? placement.enclosing(cell)) == tile,
                      let inner = gridStroke(child, tile: cell, depth: depth + 1) else { return nil }
                underlay = placement.gridInset(inner.inset)
            case .path(let path, let paint, false):
                guard result == nil, paint.fill == nil, let stroke = paint.stroke,
                      let style = paint.style, style.dash.isEmpty,
                      let frame = PatternGeometry.rectangle(path),
                      (try? current.enclosing(frame)) == tile,
                      style.width < min(frame.size.width, frame.size.height) else { return nil }
                let alpha: Double
                switch stroke {
                case .solid(let color): alpha = color.components.w
                case .color(let color): alpha = color.channels.w
                default: return nil
                }
                let inset = current.gridInset(Size2D(width: style.width / 2, height: style.width / 2))
                guard inset.width > 0, inset.height > 0,
                      inset.width < tile.size.width / 2, inset.height < tile.size.height / 2 else { return nil }
                if let underlay {
                    guard alpha == 1, underlay.width <= inset.width, underlay.height <= inset.height else { return nil }
                }
                result = (stroke, inset)
            default: return nil
            }
        }
        return stack.count == 1 ? result : nil
    }

    // Record the holes together so fractional seams and intersections
    // receive exactly one area integration on the final grid.
    @_spi(MVG)
    public func boundaryGrid(_ target: [PathElement2D], content id: SVGInstance, tile: Rect2D,
                             mapping: Affine2D, limit: Int, budget: inout Int) throws
        -> (path: [PathElement2D], paint: Paint, cells: Int)? {
        guard mapping.mapsGridAxes, let inverse = try? Geometry64.inverse(mapping),
              let (ink, inset) = gridStroke(id, tile: tile),
              let box = try? PathMeasure.bounds(of: target, transformedBy: inverse) else { return nil }
        let w = tile.size.width, h = tile.size.height
        let x = tile.origin.x, y = tile.origin.y
        // Include the neighboring cells at the clipping boundary. An outer
        // edge coincident with the target would multiply its coverage twice.
        let left = floor((box.origin.x - x) / w) - 1, top = floor((box.origin.y - y) / h) - 1
        let right = ceil((box.origin.x + box.size.width - x) / w) + 1
        let bottom = ceil((box.origin.y + box.size.height - y) / h) + 1
        let cells = (right - left) * (bottom - top)
        guard left < right, top < bottom, max(abs(left), abs(top), abs(right), abs(bottom)) < 1e12,
              cells <= Double(min(512, budget, limit)) else { return nil }
        budget -= Int(cells)
        var grid: [PathElement2D] = []
        grid.reserveCapacity(5 * (Int(cells) + 1))
        func rectangle(_ l: Double, _ t: Double, _ r: Double, _ b: Double) {
            grid += [.move(Point2D(x: l, y: t)), .line(Point2D(x: r, y: t)),
                     .line(Point2D(x: r, y: b)), .line(Point2D(x: l, y: b)), .close]
        }
        rectangle(x + left * w, y + top * h, x + right * w, y + bottom * h)
        for row in Int(top)..<Int(bottom) {
            try Task.checkCancellation()
            for column in Int(left)..<Int(right) {
                let l = x + Double(column) * w, t = y + Double(row) * h
                rectangle(l + inset.width, t + inset.height, l + w - inset.width, t + h - inset.height)
            }
        }
        return (grid, try Paint(fill: ink, rule: .evenOdd), Int(cells))
    }
}

extension SceneBuilder {
    // A full-opacity text paint can still sample translucent ink or gaps.
    // Reuse the bounded rectangle analysis to prove a cell is fully opaque.
    func opaquePatternCell(_ id: SVGInstance, tile: Rect2D) throws -> Bool {
        var geometry = PatternGeometry(definitions: table, remaining: 4096)
        guard let fills = try geometry.tiles(id, cell: tile, mapping: .identity, target: tile, depth: 0) else {
            return false
        }
        let area = tile.size.width * tile.size.height
        return area.isFinite && area > 0 && fills.reduce(0.0) {
            $0 + $1.rect.size.width * $1.rect.size.height
        } == area
    }
}

private struct PatternGeometry {
    typealias Fill = (rect: Rect2D, paint: Paint)
    let definitions: [SVGInstance: [SVGCommand]]
    var remaining: Int

    mutating func tiles(_ id: SVGInstance, cell: Rect2D, mapping: Affine2D,
                        target: Rect2D, depth: Int) throws -> [Fill]? {
        guard depth < 8, mapping.b == 0, mapping.c == 0,
              let inverse = try? Geometry64.inverse(mapping),
              let box = try? inverse.enclosing(target),
              let columns = Self.range(box.origin.x, box.size.width, cell.origin.x, cell.size.width),
              let rows = Self.range(box.origin.y, box.size.height, cell.origin.y, cell.size.height),
              columns.count <= remaining / rows.count else { return nil }
        guard let content = try fills(id, cell: cell, depth: depth),
              disjoint(content) else { return nil }
        if content.isEmpty { return [] }
        let count = columns.count * rows.count
        guard count <= remaining / content.count else { return nil }
        remaining -= count * content.count

        var result: [Fill] = []
        result.reserveCapacity(count * content.count)
        for row in rows {
            try Task.checkCancellation()
            for column in columns {
                let offset = Point2D(Double(column) * cell.size.width, Double(row) * cell.size.height)
                for (rect, paint) in content {
                    let translated = Rect2D(origin: rect.origin + offset, size: rect.size)
                    if let clipped = Self.intersection(translated, box) {
                        guard let mapped = try? mapping.enclosing(clipped) else { return nil }
                        result.append((mapped, paint))
                    }
                }
            }
        }
        return result
    }

    private mutating func fills(_ id: SVGInstance, cell: Rect2D, depth: Int) throws -> [Fill]? {
        guard let commands = definitions[id], commands.count <= remaining else { return nil }
        remaining -= commands.count
        var result: [Fill] = []
        var mapping = Affine2D.identity
        var stack: [Affine2D] = []
        for command in commands {
            switch command {
            case .push(_, let transform):
                guard transform.b == 0, transform.c == 0,
                      let composed = try? Geometry64.compose(mapping, transform) else { return nil }
                stack.append(mapping)
                mapping = composed
            case .pop:
                guard let parent = stack.popLast() else { return nil }
                mapping = parent
            case .path(let path, let paint, _):
                guard paint.stroke == nil, Self.opaque(paint.fill),
                      let rect = Self.rectangle(path),
                      let mapped = try? mapping.enclosing(rect) else { return nil }
                if let clipped = Self.intersection(mapped, cell) { result.append((clipped, paint)) }
            case .pattern(let path, _, let content, let tile, let transform):
                guard let rect = Self.rectangle(path),
                      let mapped = try? mapping.enclosing(rect),
                      let placement = try? Geometry64.compose(mapping, transform) else { return nil }
                guard let clipped = Self.intersection(mapped, cell) else { continue }
                guard let nested = try tiles(content, cell: tile, mapping: placement,
                                             target: clipped, depth: depth + 1) else { return nil }
                result.append(contentsOf: nested)
            default:
                return nil
            }
        }
        return stack.isEmpty ? result : nil
    }

    // Applying one cell clip after compositing overlapping ink is different
    // from clipping each shape before compositing. Leave those cells isolated.
    private mutating func disjoint(_ fills: [Fill]) -> Bool {
        let rectangles = fills.map { $0.rect }.sorted { $0.origin.x < $1.origin.x }
        for (index, rect) in rectangles.enumerated() {
            let end = rect.origin.x + rect.size.width
            for next in rectangles.dropFirst(index + 1) {
                if next.origin.x >= end { break }
                guard remaining > 0 else { return false }
                remaining -= 1
                if Self.intersection(rect, next) != nil { return false }
            }
        }
        return true
    }

    static func rectangle(_ path: [PathElement2D]) -> Rect2D? {
        guard path.count == 5, case .move(let a) = path[0], case .line(let b) = path[1],
              case .line(let c) = path[2], case .line(let d) = path[3], case .close = path[4],
              a.x != c.x, a.y != c.y,
              (a.y == b.y && b.x == c.x && c.y == d.y && d.x == a.x)
              || (a.x == b.x && b.y == c.y && c.x == d.x && d.y == a.y) else { return nil }
        return Rect2D(origin: Point2D(min(a.x, c.x), min(a.y, c.y)),
                      size: Size2D(width: abs(c.x - a.x), height: abs(c.y - a.y)))
    }

    private static func opaque(_ brush: Brush?) -> Bool {
        switch brush {
        case .solid(let color): color.components.w == 1
        case .color(let color): color.channels.w == 1
        default: false
        }
    }

    private static func range(_ start: Double, _ size: Double, _ origin: Double, _ step: Double) -> Range<Int>? {
        let low = floor((start - origin) / step)
        let high = ceil((start + size - origin) / step)
        guard step > 0, abs(low) < 1e12, abs(high) < 1e12, low < high else { return nil }
        return Int(low)..<Int(high)
    }

    private static func intersection(_ first: Rect2D, _ second: Rect2D) -> Rect2D? {
        let x = max(first.origin.x, second.origin.x)
        let y = max(first.origin.y, second.origin.y)
        let width = min(first.origin.x + first.size.width, second.origin.x + second.size.width) - x
        let height = min(first.origin.y + first.size.height, second.origin.y + second.size.height) - y
        guard width > 0, height > 0 else { return nil }
        return Rect2D(origin: Point2D(x, y), size: Size2D(width: width, height: height))
    }
}
