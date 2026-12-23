import enum GraphicsCore.FillRule
import enum GraphicsCore.PathElement2D
import CoreGraphics
import Foundation

struct GraphicsState: Sendable {
    var transform = Matrix64.identity
    var fill: Float = 1
    var stroke: Float = 1
    var blend = Blend.normal
    var clips = 0
}

enum Command: Sendable {
    case shape(RecordedPath, Brush, FillRule, Stroke64?, GraphicsState)
    case image(ImageID, CGRect, GraphicsState)
    case text(GlyphRun, Brush, GraphicsState)
    case effect(EffectLayer)
    case child(DisplayList, Matrix64, Float, Blend)
    case clip(RecordedPath, Matrix64, FillRule, Float, Blend)
    case end
}

struct Recording: Sendable {
    let commands: [Command]
    let resources: any MVGResources
    let images: [ImageID: CGImage]
    let legacyOutlines: [GlyphKey: RecordedPath]?
    let depth: Int
}

/// A task-local builder. No mutable recording state escapes finish().
public final class MVGRecorder: MVGRecording {
    private let bounds: CGRect
    private let resources: any MVGResources
    private var state = GraphicsState()
    private var stack: [(saved: GraphicsState, layer: Bool)] = []
    private var commands: [Command] = []
    // Tile coordinates are resolved to texels only after image resources freeze.
    private var normalizedPatterns = [Int]()
    private var sealed = false
    private var freezing = false
    private var depth = 1
    public var transform: Matrix64 { state.transform }

    public init(bounds: CGRect, resources: any MVGResources) throws {
        guard bounds.validMVGRect else { throw MVGError.invalidGeometry }
        self.bounds = bounds
        self.resources = resources
    }

    private func writable() throws {
        if sealed || freezing { throw MVGError.invalidState }
    }

    private func validateOpacity(_ value: Float) throws {
        guard (0...1).contains(value) else { throw MVGError.invalidState }
    }

    public func save() throws {
        try writable()
        stack.append((state, false))
    }

    private func pop(layer: Bool) throws {
        try writable()
        guard let entry = stack.last, entry.layer == layer else { throw MVGError.invalidState }
        for _ in entry.saved.clips..<state.clips { commands.append(.end) }
        state = entry.saved
        stack.removeLast()
    }

    public func restore() throws { try pop(layer: false) }
    public func endLayer() throws { try pop(layer: true) }

    public func concat(_ matrix: Matrix64) throws {
        try writable()
        state.transform = try transform.compose(matrix.checked()).checked()
    }

    public func setFillOpacity(_ value: Float) throws {
        try writable()
        try validateOpacity(value)
        state.fill = value
    }

    public func setStrokeOpacity(_ value: Float) throws {
        try writable()
        try validateOpacity(value)
        state.stroke = value
    }

    public func setBlend(_ mode: Blend) throws {
        try writable()
        guard mode != .clip else { throw MVGError.invalidState }
        state.blend = mode
    }

    public func clip(_ path: [PathElement2D], rule: FillRule) throws {
        try writable()
        commands.append(.clip(try RecordedPath(path), transform, rule, 1, .clip))
        state.clips += 1
    }

    public func beginLayer(_ options: LayerOptions) throws {
        try writable()
        try validateOpacity(options.opacity)
        guard options.blend != .clip else { throw MVGError.invalidState }
        guard options.bounds?.validMVGRect ?? true else { throw MVGError.invalidGeometry }
        guard options.isolated, !options.knockout, options.mask == nil, options.space == .sRGB
        else { throw MVGError.unsupportedFeature }
        let shape = try RecordedPath((options.bounds ?? bounds).mvgPath)
        stack.append((state, true))
        commands.append(.clip(shape, options.bounds == nil ? .identity : transform, .nonZero,
                              options.opacity * state.fill, options.blend))
        state.clips += 1
        state.fill = 1
        state.stroke = 1
        state.blend = .normal
    }

    public func fill(_ path: [PathElement2D], paint: Brush, rule: FillRule) throws {
        try writable()
        try paint.validate()
        commands.append(.shape(try RecordedPath(path), paint, rule, nil, state))
    }

    public func stroke(_ path: [PathElement2D], paint: Brush, style: Stroke64) throws {
        try writable()
        try style.validate()
        try paint.validate()
        let geometry = try RecordedPath(path)
        if style.dash.isEmpty {
            commands.append(.shape(geometry, paint, .nonZero, style, state))
        } else {
            var fill = state
            fill.fill = state.stroke
            commands.append(.shape(try geometry.stroked(style), paint, .nonZero, nil, fill))
        }
    }

    func fillPattern(_ path: [PathElement2D], image: ImageID, tile: CGRect) throws {
        let unitToUser = Matrix64(translationX: tile.minX, y: tile.minY).scaledBy(x: tile.width, y: tile.height)
        try fill(path, paint: .image(image, imageToUser: unitToUser, extend: .repeatPattern), rule: .nonZero)
        normalizedPatterns.append(commands.count - 1)
    }

    public func drawImage(_ image: ImageID, in rect: CGRect) throws {
        try writable()
        guard rect.validMVGRect else { throw MVGError.invalidGeometry }
        commands.append(.image(image, rect, state))
    }

    public func drawGlyphs(_ run: GlyphRun, paint: Brush) throws {
        try writable()
        try paint.validate()
        guard run.fontSize.isFinite, run.fontSize > 0, run.glyphs.count == run.positions.count,
              run.glyphs.count == run.advances.count, run.positions.allSatisfy(\.finitePoint),
              run.advances.allSatisfy(\.finitePoint),
              run.glyphTransforms.map({ $0.count == run.glyphs.count }) ?? true
        else { throw MVGError.invalidGeometry }
        _ = try run.runToUser.checked()
        for matrix in run.glyphTransforms ?? [] { _ = try matrix.checked() }
        switch run.drawingMode {
        case .fill: break
        case .stroke(let style): try style.validate()
        case .fillAndStroke(let brush, let style): try brush.validate(); try style.validate()
        }
        commands.append(.text(run, paint, state))
    }

    public func draw(_ child: DisplayList, transform matrix: Matrix64, opacity: Float) throws {
        try writable()
        try validateOpacity(opacity)
        guard let recording = child.storage as? Recording else { throw MVGError.invalidResource }
        guard recording.depth < 64 else { throw MVGError.capacityExceeded }
        let placement = try transform.compose(matrix.checked()).checked()
        commands.append(.child(child, placement, opacity * state.fill, state.blend))
        depth = max(depth, recording.depth + 1)
    }

    package func composite(_ content: DisplayList, filters: [LayerFilter], clip: DisplayList?,
                           mask: DisplayList?, mode: MaskMode, opacity: Float) throws {
        try writable()
        try validateOpacity(opacity)
        let effect = EffectLayer(content: content, filters: filters, clip: clip, mask: mask,
                                 mode: mode, opacity: opacity, placement: transform)
        var level = depth
        for list in effect.lists {
            guard let recording = list.storage as? Recording, list.bounds == content.bounds else {
                throw MVGError.invalidResource
            }
            level = max(level, recording.depth + 1)
        }
        guard level <= 64 else { throw MVGError.capacityExceeded }
        depth = level
        commands.append(.effect(effect))
    }

    public func finish() throws -> DisplayList {
        try writable()
        guard stack.isEmpty else { throw MVGError.invalidState }
        try Task.checkCancellation()
        freezing = true
        defer { freezing = false }
        var images = Set<ImageID>()
        var fonts = Set<FontID>()
        func collect(_ brush: Brush) {
            if case .image(let id, _, _) = brush { images.insert(id) }
        }
        for command in commands {
            try Task.checkCancellation()
            switch command {
            case .image(let id, _, _): images.insert(id)
            case .shape(_, let paint, _, _, _): collect(paint)
            case .text(let run, let paint, _):
                fonts.insert(run.font)
                collect(paint)
                if case .fillAndStroke(let stroke, _) = run.drawingMode { collect(stroke) }
            default: break
            }
        }
        let use = MVGResourceUse(images: images, fonts: fonts)
        let snapshot: any MVGResources
        var legacyOutlines: [GlyphKey: RecordedPath]?
        if let provider = resources as? any MVGResourceFreezing {
            snapshot = try provider.checkedSnapshot(for: use)
        } else {
            // The original protocol requires an immutable, self-contained provider.
            snapshot = resources
            // Without a manifest, resolve each glyph now to validate its font ID.
            // A nil outline may still be a valid bitmap-only glyph.
            legacyOutlines = try resolveOutlines(commands, resources: resources)
        }
        var resolved = [ImageID: CGImage]()
        for id in images {
            try Task.checkCancellation()
            resolved[id] = try snapshot.image(id)
        }
        var output = commands
        for index in normalizedPatterns {
            guard case .shape(let geometry, .image(let id, let unit, let mode), let rule, nil, let saved) = output[index],
                  let image = resolved[id] else { throw MVGError.invalidResource }
            let placement = try unit.scaledBy(x: 1 / CGFloat(image.width), y: 1 / CGFloat(image.height)).checked()
            output[index] = .shape(geometry, .image(id, imageToUser: placement, extend: mode), rule, nil, saved)
        }
        for _ in 0..<state.clips { output.append(.end) }
        let recording = Recording(commands: output, resources: snapshot, images: resolved,
                                  legacyOutlines: legacyOutlines, depth: depth)
        try Task.checkCancellation()
        sealed = true
        return DisplayList(id: UUID(), bounds: bounds, commandCount: commands.count, storage: recording)
    }
}

extension MVGRecorder {
    /// A compound drawing operation either records all its commands or none.
    func recordGroup(_ body: () throws -> Void) throws {
        try writable()
        try Task.checkCancellation()
        let count = commands.count, level = stack.count, original = state, oldDepth = depth
        do {
            try save()
            try body()
            try restore()
            try Task.checkCancellation()
        } catch {
            commands.removeSubrange(count...)
            while let index = normalizedPatterns.last, index >= count { normalizedPatterns.removeLast() }
            stack.removeSubrange(level...)
            state = original
            depth = oldDepth
            throw error
        }
    }
}

extension MVGRecorder {
    /// The pen and the paint may have different axes. Expand in pen space,
    /// then move the outline into paint space without rescaling the pen.
    package func strokeOutline(_ path: [PathElement2D], style: Stroke64, penToUser: Matrix64,
                               paint: Brush, paintToUser: Matrix64) throws {
        try writable()
        try style.validate()
        try paint.validate()
        let placement = try paintToUser.checked()
        let local = try placement.inverted().compose(penToUser).checked()
        let shape = try RecordedPath(path).stroked(style).applying(local)
        var fill = state
        fill.fill = state.stroke
        fill.transform = try transform.compose(placement).checked()
        commands.append(.shape(shape, paint, .nonZero, nil, fill))
    }
}

extension MVGRecorder {
    package func strokeGlyphOutline(_ run: GlyphRun, at i: Int, style: Stroke64,
                                    paint: Brush, paintToUser: Matrix64) throws {
        guard let outline = try resources.outline(font: run.font, glyph: run.glyphs[i]) else {
            throw MVGError.unsupportedFeature
        }
        let shape = try RecordedPath(outline).applying(paintToUser.compose(run.placement(at: i)))
        try strokeOutline(shape.path, style: style, penToUser: paintToUser.inverted(),
                          paint: paint, paintToUser: .identity)
    }
}
