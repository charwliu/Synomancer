import Foundation
import GraphicsCore
import SVG
import MVG

public enum SVGRecorder {
    public static func record(_ scene: SVGScene) throws -> DisplayList {
        try Task.checkCancellation()
        let builder = try Builder(scene)
        let recorder = try MVGRecorder(bounds: rect(scene.bounds), resources: builder.resources)
        try builder.record(scene.commands, into: recorder)
        return try recorder.finish()
    }
}

private final class Builder {
    let scene: SVGScene
    let resources: Resources
    var remaining = 100_000
    var tiles: [SVGInstance: (list: DisplayList, cost: Int)] = [:]

    init(_ scene: SVGScene) throws {
        self.scene = scene
        // Reject unsupported effects even in definitions before allocating any textures.
        for stream in [scene.commands] + scene.definitions.values {
            for command in stream {
                try Task.checkCancellation()
                if case .beginGroup(let g) = command, !g.filters.isEmpty {
                    throw MVGError.unsupportedFeature
                }
            }
        }
        resources = try Resources(scene)
    }

    func record(_ commands: [SVGCommand], into r: MVGRecorder, depth: Int = 0) throws {
        guard depth <= 32 else { throw MVGError.capacityExceeded }
        for command in commands {
            try Task.checkCancellation()
            switch command {
            case .push(_, let t):
                try r.save()
                try r.concat(matrix(t))
            case .pop: try r.restore()
            case .beginGroup(let group):
                let mask = try group.mask.map { try maskClip($0, group.maskMode) }
                try r.beginLayer(.init(bounds: rect(group.region), opacity: Float(group.opacity) * (mask?.alpha ?? 1)))
                if let mask {
                    if let crop = mask.crop { try clip(crop, into: r) }
                    try r.clip(mask.shape, rule: mask.rule)
                }
                if let id = group.clip { try clip(id, into: r) }
            case .endGroup: try r.endLayer()
            case .image(let id, let frame):
                try r.drawImage(resources.imageID(id), in: rect(frame))
            case .path(let elements, let paint, let fixed):
                if let fill = paint.fill {
                    let ink = try Ink(fill)
                    try r.save()
                    try r.concat(ink.placement)
                    try r.fill(path(elements, ink.placement.inverted()), paint: ink.brush, rule: rule(paint.rule))
                    try r.restore()
                }
                if let line = paint.stroke, let style = paint.style {
                    let ink = try Ink(line, stroke: true)
                    if fixed {
                        guard case .solid = ink.brush, depth == 0 else { throw MVGError.unsupportedFeature }
                        let t = r.transform
                        try r.save()
                        try r.concat(t.inverted())
                        try r.stroke(path(elements, t), paint: ink.brush, style: stroke(style))
                        try r.restore()
                    } else { try r.stroke(path(elements), paint: ink.brush, style: stroke(style)) }
                }
            case .glyphs(let layout, let paint):
                if let fill = paint.fill {
                    try glyphs(layout.text, ink: Ink(fill), mode: .fill, into: r)
                }
                if let line = paint.stroke, let style = paint.style {
                    try glyphs(layout.text, ink: Ink(line, stroke: true), mode: .stroke(stroke(style)), into: r)
                }
            case .pattern(let elements, let fillRule, let id, let area, let t):
                try r.save()
                try r.clip(path(elements), rule: rule(fillRule))
                try r.concat(matrix(t))
                let bounds = try PathMeasure(elements, tolerance: 0.1).bounds
                let box = rect(bounds).applying(matrix(t).inverted())
                try pattern(id, tile: rect(area), box: box, into: r, depth: depth)
                try r.restore()
            }
        }
    }

    private func glyphs(_ text: TextSnapshot, ink: Ink, mode: TextDrawingMode, into r: MVGRecorder) throws {
        try r.save()
        try r.concat(ink.placement)
        for run in text.runs {
            guard run.orientation == .horizontal else { throw MVGError.unsupportedFeature }
            let glyphs = run.glyphs
            let placed = MVG.GlyphRun(id: UUID(), font: try resources.fontID(run), fontSize: run.fontSize,
                glyphs: glyphs.map { $0.id.value }, positions: glyphs.map { point($0.position) },
                advances: glyphs.map { point($0.advance) }, orientation: .horizontal,
                glyphTransforms: glyphs.map { $0.transform.map(matrix) ?? .identity },
                runToUser: matrix(run.runToUser).concatenating(ink.placement.inverted()), drawingMode: mode)
            try r.drawGlyphs(placed, paint: ink.brush)
        }
        try r.restore()
    }

    private struct MaskClip {
        let crop: SVGInstance?
        let shape: Path64
        let rule: MVG.FillRule
        let alpha: Float
    }

    // A uniform single-fill mask is equivalent to a clip and one isolated opacity.
    // The SVG builder wraps mask content in a crop for the maskUnits rectangle.
    private func maskClip(_ id: SVGInstance, _ mode: SVGMaskMode) throws -> MaskClip {
        guard let commands = scene.definitions[id], case .beginGroup(let bounds) = commands.first,
              case .endGroup = commands.last, bounds.mask == nil, bounds.opacity == 1
        else { throw MVGError.unsupportedFeature }
        let (shape, paint) = try singleShape(commands.dropFirst().dropLast())
        guard case .color(let value) = paint.fill, value.space == .sRGB else { throw MVGError.unsupportedFeature }
        let c = value.channels
        let brightness = mode == .alpha ? 1 : 0.2126 * c.x + 0.7152 * c.y + 0.0722 * c.z
        return MaskClip(crop: bounds.clip, shape: shape, rule: rule(paint.rule), alpha: Float(c.w * brightness))
    }

    private func clip(_ id: SVGInstance, into r: MVGRecorder) throws {
        guard let commands = scene.definitions[id] else { throw MVGError.invalidResource }
        let (shape, paint) = try singleShape(commands[...])
        try r.clip(shape, rule: rule(paint.rule))
    }

    private func singleShape(_ commands: ArraySlice<SVGCommand>) throws -> (Path64, GraphicsCore.Paint) {
        var stack = [Matrix64.identity]
        var result: (Path64, GraphicsCore.Paint)?
        for command in commands {
            try Task.checkCancellation()
            guard let current = stack.last else { throw MVGError.invalidState }
            switch command {
            case .push(_, let t): stack.append(matrix(t).concatenating(current))
            case .pop: stack.removeLast()
            case .path(let elements, let paint, _):
                // Sibling paths form a union, never a sequence of intersecting clips.
                guard result == nil, paint.stroke == nil else { throw MVGError.unsupportedFeature }
                result = (path(elements, current), paint)
            default: throw MVGError.unsupportedFeature
            }
        }
        guard stack.count == 1, let result else { throw MVGError.unsupportedFeature }
        return result
    }

    private func pattern(_ id: SVGInstance, tile: CGRect, box: CGRect, into r: MVGRecorder, depth: Int) throws {
        guard let stream = scene.definitions[id] else { throw MVGError.invalidResource }
        if tiles[id] == nil {
            let start = remaining
            let child = try MVGRecorder(bounds: tile, resources: resources)
            try child.beginLayer(.init(bounds: tile))
            try record(stream, into: child, depth: depth + 1)
            try child.endLayer()
            let list = try child.finish()
            // Charge the transitive replay cost per instance, including nested tiles.
            tiles[id] = (list, max(1, list.commandCount) + start - remaining)
            remaining = start
        }
        guard let child = tiles[id] else { throw MVGError.invalidResource }
        func range(_ low: CGFloat, _ high: CGFloat, _ origin: CGFloat, _ size: CGFloat) throws -> Range<Int> {
            let a = floor((low - origin) / size), b = ceil((high - origin) / size)
            guard abs(a) < 1e12, abs(b) < 1e12, a <= b else { throw MVGError.capacityExceeded }
            return Int(a)..<Int(b)
        }
        let xs = try range(box.minX, box.maxX, tile.minX, tile.width)
        let ys = try range(box.minY, box.maxY, tile.minY, tile.height)
        guard !xs.isEmpty, !ys.isEmpty else { return }
        guard xs.count <= remaining / child.cost / ys.count else { throw MVGError.capacityExceeded }
        remaining -= xs.count * ys.count * child.cost
        for y in ys {
            for x in xs {
                try Task.checkCancellation()
                let offset = Matrix64(translationX: CGFloat(x) * tile.width, y: CGFloat(y) * tile.height)
                try r.draw(child.list, transform: offset, opacity: 1)
            }
        }
    }
}
