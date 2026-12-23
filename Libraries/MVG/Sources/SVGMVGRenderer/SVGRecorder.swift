import Foundation
import GraphicsCore
import SVG
import MVG

public enum SVGRecorder {
    public static func record(_ scene: SVGScene) throws -> DisplayList {
        try Task.checkCancellation()
        let builder = try Builder(scene)
        let recorder = try MVGRecorder(bounds: scene.bounds, resources: builder.resources)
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
        resources = try Resources(scene)
    }

    func record(_ commands: [SVGCommand], into r: MVGRecorder, depth: Int = 0,
                parent: Affine2D = .identity) throws {
        var index = 0
        try record(commands, index: &index, into: r, depth: depth, parent: parent, grouped: false)
    }

    private func record(_ commands: [SVGCommand], index: inout Int, into r: MVGRecorder,
                        depth: Int, parent: Affine2D, grouped: Bool) throws {
        guard depth <= 32 else { throw MVGError.capacityExceeded }
        while index < commands.count {
            let command = commands[index]
            index += 1
            try Task.checkCancellation()
            switch command {
            case .push(_, let t):
                try r.save()
                try r.concat(t)
            case .pop: try r.restore()
            case .beginGroup(let group):
                let clip = try group.clip.map(definition)
                let simple = try clip.flatMap { stream -> ([PathElement2D], GraphicsCore.Paint)? in
                    do { return try singleShape(stream[...]) }
                    catch MVGError.unsupportedFeature { return nil }
                }
                if group.filters.isEmpty, group.mask == nil, clip == nil || simple != nil {
                    try r.beginLayer(.init(bounds: group.region, opacity: Float(group.opacity)))
                    if let (shape, paint) = simple { try r.clip(shape, rule: paint.rule) }
                    try record(commands, index: &index, into: r, depth: depth + 1, parent: parent, grouped: true)
                    try r.endLayer()
                } else {
                    let bounds = group.region
                    let world = try parent.compose(r.transform)
                    let content = try MVGRecorder(bounds: bounds, resources: resources)
                    try record(commands, index: &index, into: content, depth: depth + 1, parent: world, grouped: true)
                    func layer(_ stream: [SVGCommand]) throws -> DisplayList {
                        let child = try MVGRecorder(bounds: bounds, resources: resources)
                        try record(stream, into: child, depth: depth + 1, parent: world)
                        return try finishEffectInput(child)
                    }
                    try r.composite(finishEffectInput(content), filters: group.filters.map(filter),
                                    clip: clip.map(layer), mask: group.mask.map { try layer(definition($0)) },
                                    mode: group.maskMode == .alpha ? .alpha : .luminosity, opacity: Float(group.opacity))
                }
            case .endGroup:
                guard grouped else { throw MVGError.invalidState }
                return
            case .image(let id, let frame):
                try r.drawImage(id, in: frame)
            case .path(let elements, let paint, let fixed):
                try r.draw(path: elements, paint: paint,
                           userToPen: fixed ? parent.compose(r.transform) : .identity)
            case .glyphs(let layout, let paint):
                if let fill = paint.fill {
                    try glyphs(layout.text, brush: fill, mode: .fill, into: r)
                }
                if let line = paint.stroke, let style = paint.style {
                    try glyphs(layout.text, brush: line, mode: .stroke(style), into: r)
                }
            case .pattern(let elements, let fillRule, let id, let area, let t):
                try r.save()
                try r.clip(elements, rule: fillRule)
                try r.concat(t)
                let bounds = try PathMeasure(elements, tolerance: 0.1).bounds
                let box = try bounds.applying(t.inverted())
                try pattern(id, tile: area, box: box, into: r, depth: depth)
                try r.restore()
            }
        }
        if grouped { throw MVGError.invalidState }
    }

    private func glyphs(_ text: TextSnapshot, brush: GraphicsCore.Brush, mode: TextDrawingMode, into r: MVGRecorder) throws {
        for run in text.runs {
            guard run.orientation == .horizontal else { throw MVGError.unsupportedFeature }
            let glyphs = run.glyphs
            let placed = MVG.GlyphRun(id: UUID(), font: try resources.fontID(run), fontSize: run.fontSize,
                glyphs: glyphs.map { $0.id.value }, positions: glyphs.map { $0.position },
                advances: glyphs.map { $0.advance }, orientation: .horizontal,
                glyphTransforms: glyphs.map { $0.transform ?? .identity },
                runToUser: run.runToUser, drawingMode: mode)
            try r.drawGlyphs(placed, brush: brush)
        }
    }

    private func definition(_ id: SVGInstance) throws -> [SVGCommand] {
        guard let stream = scene.definitions[id] else { throw MVGError.invalidResource }
        return stream
    }

    private func filter(_ step: SVGFilter) throws -> LayerFilter {
        switch step {
        case .blur(let x, let y): return .gaussian(x, y)
        case .offset(let p): return .offset(p.x, p.y)
        case .colorMatrix(let values): return .matrix(values)
        case .blend(let input, let mode):
            switch mode {
            case "normal": return .blend(input, .normal)
            case "multiply": return .blend(input, .multiply)
            case "screen": return .blend(input, .screen)
            default: throw MVGError.unsupportedFeature
            }
        }
    }

    private func singleShape(_ commands: ArraySlice<SVGCommand>) throws -> ([PathElement2D], GraphicsCore.Paint) {
        var stack = [Affine2D.identity]
        var result: ([PathElement2D], GraphicsCore.Paint)?
        for command in commands {
            try Task.checkCancellation()
            guard let current = stack.last else { throw MVGError.invalidState }
            switch command {
            case .push(_, let t): try stack.append(current.compose(t))
            case .pop: stack.removeLast()
            case .path(let elements, let paint, _):
                // Sibling paths form a union, never a sequence of intersecting clips.
                guard result == nil, paint.stroke == nil else { throw MVGError.unsupportedFeature }
                result = (elements.transformed(by: current), paint)
            default: throw MVGError.unsupportedFeature
            }
        }
        guard stack.count == 1, let result else { throw MVGError.unsupportedFeature }
        return result
    }

    // Include the child lists hidden behind a single composite command in the
    // expansion budget. Pattern instances inherit the cost of all their inputs.
    private func finishEffectInput(_ recorder: MVGRecorder) throws -> DisplayList {
        let list = try recorder.finish()
        guard list.commandCount <= remaining else { throw MVGError.capacityExceeded }
        remaining -= list.commandCount
        return list
    }

    private func pattern(_ id: SVGInstance, tile: Rect2D, box: Rect2D, into r: MVGRecorder, depth: Int) throws {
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
                let offset = Affine2D(translationX: CGFloat(x) * tile.width, y: CGFloat(y) * tile.height)
                try r.draw(child.list, transform: offset, opacity: 1)
            }
        }
    }
}
