import Foundation
@_spi(Rendering) import GraphicsCore
@_spi(MVG) import SVG
import MVG
private typealias RasterBlend = MVG.Blend

public enum SVGRecorder {
    public static func record(_ scene: SVGScene) throws -> DisplayList {
        try Task.checkCancellation()
        let builder = Builder(scene)
        let recorder = try builder.recorder(scene.bounds)
        try builder.record(scene.commands, into: recorder)
        return try recorder.finish()
    }
}

private extension SVGGroupBlend {
    var rasterMode: RasterBlend {
        switch self {
        case .normal: .normal
        case .multiply: .multiply
        case .screen: .screen
        case .overlay: .overlay
        case .darken: .darken
        case .lighten: .lighten
        case .colorDodge: .colorDodge
        case .colorBurn: .colorBurn
        case .hardLight: .hardLight
        case .softLight: .softLight
        case .difference: .difference
        case .exclusion: .exclusion
        case .hue: .hue
        case .saturation: .saturation
        case .color: .color
        case .luminosity: .luminosity
        }
    }
}

private final class Builder {
    let scene: SVGScene
    // SVG interpolates unassociated RGB and opacity before compositing.
    func recorder(_ bounds: Rect2D) throws -> MVGRecorder {
        try MVGRecorder(bounds: bounds, resources: scene.resources, gradientAlpha: .straight)
    }
    private struct TileKey: Hashable {
        let id: SVGInstance
        let linear: Affine2D
    }
    var remaining = 100_000
    private var remainingPatternGeometry = 100_000
    private var tiles: [TileKey: (list: DisplayList, cost: Int)] = [:]

    init(_ scene: SVGScene) {
        self.scene = scene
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
                let outputIsCropped = group.filterOptions.outputIsCropped
                if group.filters.isEmpty, outputIsCropped, clip == nil, group.mask == nil,
                   group.opacity == 1, group.blend == .normal {
                    try record(commands, index: &index, into: r, depth: depth + 1, parent: parent, grouped: true)
                    continue
                }
                let simple = try clip.flatMap { stream -> ([PathElement2D], GraphicsCore.Paint)? in
                    do { return try singleShape(stream[...]) }
                    catch MVGError.unsupportedFeature { return nil }
                }
                if group.filters.isEmpty, !outputIsCropped, group.mask == nil, clip == nil || simple != nil {
                    try r.beginLayer(.init(bounds: group.region, opacity: group.opacity),
                                     blend: group.blend.rasterMode)
                    if let (shape, paint) = simple { try r.clip(shape, rule: paint.rule) }
                    try record(commands, index: &index, into: r, depth: depth + 1, parent: parent, grouped: true)
                    try r.endLayer()
                } else {
                    let bounds = group.region
                    let world = try parent.compose(r.transform)
                    let content = try recorder(bounds)
                    try record(commands, index: &index, into: content, depth: depth + 1, parent: world, grouped: true)
                    func layer(_ stream: [SVGCommand]) throws -> DisplayList {
                        let child = try recorder(bounds)
                        try record(stream, into: child, depth: depth + 1, parent: world)
                        return try finishEffectInput(child)
                    }
                    let wrapsBlend = group.blend != .normal && !outputIsCropped
                    if wrapsBlend {
                        try r.beginLayer(.init(bounds: bounds, opacity: 1), blend: group.blend.rasterMode)
                    }
                    let filters = try group.filters.enumerated().map {
                        try filter($0.element, index: $0.offset, options: group.filterOptions)
                    }
                    let inputs = try group.filterOptions.inputDefinitions.mapValues { try layer(definition($0)) }
                    let clips = inputs.keys.reduce(into: [Int: Rect2D]()) { clips, index in
                        clips[index] = group.filterOptions.inputClip(at: index, in: bounds)
                    }
                    let inputClips = LayerInputClips(source: group.filterOptions.sourceClip(in: bounds), inputs: clips)
                    try r.composite(finishEffectInput(content), filters: filters,
                                    clip: clip.map(layer), mask: group.mask.map { try layer(definition($0)) },
                                    inputs: inputs,
                                    inputClips: inputClips,
                                    outputIsCropped: outputIsCropped,
                                    blend: outputIsCropped ? group.blend.rasterMode : .normal,
                                    mode: group.maskMode == .alpha ? .alpha : (group.linearLuminance ? .linearLuminosity : .luminosity),
                                    opacity: Float(group.opacity))
                    if wrapsBlend { try r.endLayer() }
                }
            case .endGroup:
                guard grouped else { throw MVGError.invalidState }
                return
            case .image(let id, let frame):
                try r.draw(image: id, in: frame, nearest: scene.nearestImages.contains(id))
            case .path(let elements, let paint, let fixed):
                let outlineCandidate = !fixed && elements.count == 5 &&
                    (paint.style?.join == .round || paint.style?.join == .miter)
                let world = try fixed || outlineCandidate ? parent.compose(r.transform) : .identity
                let mixesAxes = (world.b != 0 || world.c != 0) && (world.a != 0 || world.d != 0)
                try r.draw(path: elements, paint: paint,
                           userToPen: fixed ? world : .identity, outlineRectangle: outlineCandidate && mixesAxes)
            case .glyphs(let layout, let paint):
                try r.draw(text: layout.text, paint: paint)
            case .pattern(let elements, let fillRule, let id, let area, let t):
                if let fills = try scene.rectangularPattern(elements, content: id, tile: area,
                                                            toUser: t, budget: &remainingPatternGeometry),
                   fills.count <= remaining {
                    remaining -= fills.count
                    for (path, paint) in fills { try r.draw(path: path, paint: paint) }
                    continue
                }
                if try drawGrid(id, tile: area, mapping: t, target: elements, rule: fillRule, into: r) { continue }
                let world = try parent.compose(r.transform).compose(t)
                let tile = try pattern(id, tile: area, depth: depth, world: world)
                try r.fillPattern(elements, rule: fillRule, tile: tile.list, tileToUser: t, replayCost: tile.cost)
            }
        }
        if grouped { throw MVGError.invalidState }
    }

    private func definition(_ id: SVGInstance) throws -> [SVGCommand] {
        guard let stream = scene.definitions[id] else { throw MVGError.invalidResource }
        return stream
    }

    private func filter(_ step: SVGFilter, index: Int, options: SVGFilterOptions) throws -> LayerFilter {
        switch step {
        case .blur(let x, let y):
            let linear = !options.sRGBSteps.contains(index)
            if let dilate = options.morphologyDilates[index] {
                return .morphology(x, y, dilate: dilate, linear: linear)
            }
            return .gaussian(x, y, linear: linear)
        case .offset(let p):
            if let source = options.references[index] { return .reference(source) }
            let passesThrough = options.authoredZeroOffsets.contains(index)
                || (index == 0 && options.retainsSourceGraphic)
            return .offset(p.x, p.y, pixelAligned: options.pixelAlignedOffsets.contains(index),
                           passthrough: passesThrough)
        case .colorMatrix(let values):
            if let tile = options.tiles[index] { return .tile(input: tile.input, output: tile.output) }
            if let info = options.turbulence[index] {
                return .turbulence(.init(table: info.table, gradientX: info.gradientX, gradientY: info.gradientY,
                    frequency: info.frequency, origin: info.origin, stitchOrigin: info.stitchOrigin,
                    period: info.period, octaves: info.octaves, fractal: info.fractal, area: info.area),
                    linear: !options.sRGBSteps.contains(index))
            }
            if let info = options.convolutions[index] {
                let edge: LayerConvolution.Edge = switch info.edge {
                case .duplicate: .duplicate
                case .wrap: .wrap
                case .none: .none
                }
                return .convolve(.init(order: info.order, target: info.target, weights: info.weights, bias: info.bias,
                    edge: edge, preserveAlpha: info.preserveAlpha, unitLength: info.unitLength, area: info.area),
                    linear: !options.sRGBSteps.contains(index))
            }
            if let info = options.lighting[index] {
                let light: LayerLighting.Light = switch info.light {
                case .distant(let direction): .distant(direction)
                case .point(let position): .point(position)
                case .spot(let position, let direction, let exponent, let cone):
                    .spot(position: position, direction: direction, exponent: exponent, cone: cone)
                }
                return .lighting(.init(light: light, color: info.color, surfaceScale: info.surfaceScale,
                    constant: info.constant, exponent: info.exponent,
                    kernel: info.kernel, usesUserSpaceNormalByDefault: info.usesUserSpaceNormalByDefault,
                    area: info.area), linear: !options.sRGBSteps.contains(index))
            }
            if let functions = options.transfers[index] {
                let channels = functions.map { function -> LayerChannelFunction in
                    switch function {
                    case .identity: return .identity
                    case .table(let values, let discrete): return .table(values.map(Float.init), discrete: discrete)
                    case .linear(let m, let b): return .linear(Float(m), Float(b))
                    case .gamma(let a, let e, let b): return .gamma(Float(a), Float(e), Float(b))
                    }
                }
                return .componentTransfer(channels, linear: !options.sRGBSteps.contains(index))
            }
            if let area = options.floodAreas[index] {
                guard values.count == 20 else { throw MVGError.invalidGeometry }
                return .flood(area, .init(Float(values[4]), Float(values[9]), Float(values[14]), Float(values[19])))
            }
            return .matrix(values, linear: !options.sRGBSteps.contains(index), clamp: options.cssFunctions)
        case .blend(let input, let mode):
            if let info = options.displacements[index] {
                return .displace(.init(source: info.source, map: input, sourceAlpha: info.sourceAlpha,
                    mapAlpha: info.mapAlpha, scale: info.scale, channels: info.channels, area: info.area),
                    linear: !options.sRGBSteps.contains(index))
            }
            if let info = options.composites[index] {
                let operation: LayerComposite.Operation = switch info.operation {
                case .over: .over
                case .in: .inside
                case .out: .out
                case .atop: .atop
                case .xor: .xor
                case .arithmetic: .arithmetic
                }
                let pass = LayerComposite(source: info.source, backdrop: input,
                                          sourceAlpha: info.sourceAlpha, backdropAlpha: info.backdropAlpha,
                                          area: info.area, operation: operation, coefficients: SIMD4<Float>(info.coefficients),
                                          inputCrop: info.inputCrop)
                return .composite(pass, linear: !options.sRGBSteps.contains(index))
            }
            guard let blend = SVGGroupBlend(rawValue: mode) else { throw MVGError.unsupportedFeature }
            return .blend(input, blend.rasterMode, linear: !options.sRGBSteps.contains(index),
                          savedIsFront: options.foregroundInputs.contains(index))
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

    // A single solid stroke centered on the tile boundary repeats as a
    // continuous grid. Record the holes together so fractional seams and
    // intersections receive exactly one area integration on the final grid.
    private func drawGrid(_ id: SVGInstance, tile: Rect2D, mapping: Affine2D,
                          target: [PathElement2D], rule: FillRule, into r: MVGRecorder) throws -> Bool {
        guard let commands = scene.definitions[id], commands.count <= 32,
              mapping.b == 0, mapping.c == 0, let inverse = try? Geometry64.inverse(mapping) else { return false }
        let w = tile.size.width, h = tile.size.height
        let x = tile.origin.x, y = tile.origin.y
        var ink: Brush?
        var inset = 0.0
        for command in commands {
            switch command {
            case .push(_, let t) where t == .identity: continue
            case .pop: continue
            case .path(let path, let paint, false):
                guard ink == nil, paint.fill == nil, let stroke = paint.stroke,
                      let style = paint.style, style.dash.isEmpty,
                      path.count == 5, case .move(let a) = path[0], a == Point2D(x: x, y: y),
                      case .line(let b) = path[1], b == Point2D(x: x + w, y: y),
                      case .line(let c) = path[2], c == Point2D(x: x + w, y: y + h),
                      case .line(let d) = path[3], d == Point2D(x: x, y: y + h),
                      case .close = path[4], style.width < min(w, h) else { return false }
                switch stroke {
                case .solid, .color: ink = stroke
                default: return false
                }
                inset = style.width / 2
            default: return false
            }
        }
        guard let ink, let box = try? PathMeasure.bounds(of: target, transformedBy: inverse) else { return false }
        // Include the neighboring cells at the clipping boundary. An outer
        // edge coincident with the target would multiply its coverage twice.
        let left = floor((box.origin.x - x) / w) - 1, top = floor((box.origin.y - y) / h) - 1
        let right = ceil((box.origin.x + box.size.width - x) / w) + 1
        let bottom = ceil((box.origin.y + box.size.height - y) / h) + 1
        let cells = (right - left) * (bottom - top)
        guard left < right, top < bottom, max(abs(left), abs(top), abs(right), abs(bottom)) < 1e12,
              cells <= Double(min(512, remainingPatternGeometry, remaining)) else { return false }
        remainingPatternGeometry -= Int(cells)
        remaining -= Int(cells)
        var grid: [PathElement2D] = []
        grid.reserveCapacity(5 * (Int(cells) + 1))
        func rectangle(_ l: Double, _ t: Double, _ r: Double, _ b: Double) {
            grid += [.move(Point2D(x: l, y: t)), .line(Point2D(x: r, y: t)),
                     .line(Point2D(x: r, y: b)), .line(Point2D(x: l, y: b)), .close]
        }
        rectangle(x + left * w, y + top * h, x + right * w, y + bottom * h)
        for row in Int(top)..<Int(bottom) {
            for column in Int(left)..<Int(right) {
                let l = x + Double(column) * w, t = y + Double(row) * h
                rectangle(l + inset, t + inset, l + w - inset, t + h - inset)
            }
        }
        try r.save()
        try r.clip(target, rule: rule)
        try r.draw(path: grid.transformed(by: mapping), paint: GraphicsCore.Paint(fill: ink, rule: .evenOdd))
        try r.restore()
        return true
    }

    private func pattern(_ id: SVGInstance, tile: Rect2D, depth: Int, world: Affine2D) throws
        -> (list: DisplayList, cost: Int) {
        guard let stream = scene.definitions[id] else { throw MVGError.invalidResource }
        // Tile translations change placement, but not the pen used for fixed strokes.
        let linear = Affine2D(a: world.a, b: world.b, c: world.c, d: world.d, tx: 0, ty: 0)
        let key = TileKey(id: id, linear: linear)
        if tiles[key] == nil {
            let start = remaining
            let child = try recorder(tile)
            try record(stream, into: child, depth: depth + 1, parent: linear)
            let list = try child.finish()
            // Charge a single rasterized tile, including its nested content.
            tiles[key] = (list, max(1, list.commandCount) + start - remaining)
            remaining = start
        }
        guard let child = tiles[key], child.cost <= remaining else { throw MVGError.capacityExceeded }
        remaining -= child.cost
        return child
    }
}
