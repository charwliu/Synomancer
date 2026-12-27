import struct GraphicsCore.Rect2D

/// Only complete glyph atlas tiles qualify. A failed check leaves the original
/// scene intact for vector compositing (including antialiased clip edges).
struct DirectText: Sendable {
    let paper: RGBA
    let scissors: [PixelRect]

    init?(_ scene: Scene, sources: [RasterSource], width: Int, height: Int) {
        guard !sources.isEmpty, scene.background == .clear,
              sources.allSatisfy({ if case .atlas = $0 { true } else { false } }) else { return nil }
        let canvas = Rect2D(x: 0, y: 0, width: Double(width), height: Double(height))
        var clip = canvas
        var stack = [Rect2D]()
        var regions = [PixelRect]()
        var paperBand: Rect2D?
        var color: RGBA?
        for draw in scene.draws {
            guard draw.stroke == nil else { return nil }
            switch draw.operation {
            case .clip(let mode, let alpha):
                guard (mode == .clip || mode == .normal), alpha == 1,
                      let rect = Self.rectangle(draw) else { return nil }
                stack.append(clip)
                clip = clip.intersection(rect)
            case .end:
                guard let prior = stack.popLast() else { return nil }
                clip = prior
            case .paint(.solid(let ink)):
                // A single load-action clear replaces only non-overlapping,
                // full-width opaque paper bands painted before their own ink.
                guard (color != nil || regions.isEmpty), ink.value.w == 1, color == nil || color == ink,
                      let rect = Self.rectangle(draw) else { return nil }
                let band = clip.intersection(rect)
                guard !band.isEmpty, band == band.integral, band.width == canvas.width,
                      band.minY == (paperBand?.maxY ?? 0) else { return nil }
                color = ink
                paperBand = band
            case .paint(.image(let index, let alpha, _)):
                // appendAtlas emits exactly one unscaled placement per source.
                guard index == regions.count, index < sources.count, alpha == 1,
                      case .atlas(let page) = sources[index] else { return nil }
                let b = page.bounds
                let bounds = Rect2D(x: b.minX, y: b.minY, width: b.width, height: b.height)
                guard Self.rectangle(draw) == bounds, canvas.contains(bounds),
                      bounds == bounds.integral else { return nil }
                let visible = clip.intersection(bounds)
                guard !visible.isEmpty, visible == visible.integral,
                      paperBand?.contains(visible) ?? true else { return nil }
                regions.append(.init(x: Int(visible.minX), y: Int(visible.minY),
                                     width: Int(visible.width), height: Int(visible.height)))
            default: return nil
            }
        }
        guard stack.isEmpty, regions.count == sources.count,
              paperBand == nil || paperBand?.maxY == canvas.maxY else { return nil }
        paper = color ?? .clear
        scissors = regions
    }

    // The PDF recorder wraps all ink in two page clips with opaque
    // paper between them. Exact canvas edges need no coverage masks.
    static func foldPaper(_ scene: inout Scene, width: Int, height: Int) {
        let draws = scene.draws
        let canvas = Rect2D(x: 0, y: 0, width: Double(width), height: Double(height))
        guard draws.count > 5, scene.background == .clear,
              draws.prefix(3).allSatisfy({ $0.stroke == nil && rectangle($0) == canvas }),
              case .clip(.clip, 1) = draws[0].operation,
              case .paint(.solid(let paper)) = draws[1].operation,
              paper.value == SIMD4<Float>(repeating: 1),
              case .clip(.clip, 1) = draws[2].operation,
              case .end = draws[draws.count - 2].operation, case .end = draws.last?.operation else { return }
        var depth = 0
        let content = draws.dropFirst(3).dropLast(2)
        for draw in content {
            switch draw.operation {
            case .clip: depth += 1
            case .end:
                guard depth > 0 else { return }
                depth -= 1
            default: break
            }
        }
        guard depth == 0 else { return }
        scene.background = paper
        scene.draws = Array(content)
    }

    private static func rectangle(_ draw: Scene.Draw) -> Rect2D? {
        let path = draw.path.commands
        guard path.count == 5 || path.count == 6,
              case .move(let a) = path[0], case .line(let b) = path[1],
              case .line(let c) = path[2], case .line(let d) = path[3],
              case .close = path.last else { return nil }
        if path.count == 6 {
            guard case .line(let end) = path[4], end == a else { return nil }
        }
        let t = draw.transform
        let p = t.apply(a), q = t.apply(b), r = t.apply(c), s = t.apply(d)
        guard p.y == q.y, q.x == r.x, r.y == s.y, s.x == p.x,
              p.x < r.x, p.y < r.y, p.x.isFinite, p.y.isFinite, r.x.isFinite, r.y.isFinite else { return nil }
        return Rect2D(x: Double(p.x), y: Double(p.y), width: Double(r.x) - Double(p.x),
                      height: Double(r.y) - Double(p.y))
    }
}
