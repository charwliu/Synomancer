import enum GraphicsCore.Brush
import struct GraphicsCore.Paint
import struct GraphicsCore.ImageID
import struct GraphicsCore.StrokeStyle
import struct GraphicsCore.Affine2D
import struct GraphicsCore.Rect2D
import enum GraphicsCore.FillRule
import enum GraphicsCore.PathElement2D
import CoreGraphics
import Foundation

struct GraphicsState: Sendable {
    var transform = Affine2D.identity
    var fill: Float = 1
    var stroke: Float = 1
    var blend = Blend.normal
    var clips = 0
}

enum Command: Sendable {
    case shape(RecordedPath, RasterBrush, FillRule, StrokeStyle?, GraphicsState)
    case image(ImageID, Rect2D, GraphicsState)
    case text(GlyphRun, RasterBrush, GraphicsState)
    case effect(EffectLayer)
    case child(DisplayList, Affine2D, Float, Blend)
    case clip(RecordedPath, Affine2D, FillRule, Float, Blend)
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
    private let bounds: Rect2D
    private let resources: any MVGResources
    private var state = GraphicsState()
    private var stack: [(saved: GraphicsState, layer: Bool)] = []
    private var commands: [Command] = []
    // Tile coordinates are resolved to texels only after image resources freeze.
    private var normalizedPatterns = [Int]()
    private var sealed = false
    private var freezing = false
    private var depth = 1
    public var transform: Affine2D { state.transform }

    public init(bounds: Rect2D, resources: any MVGResources) throws {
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

    public func concat(_ matrix: Affine2D) throws {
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

    public func draw(path: [PathElement2D], paint: Paint) throws {
        try draw(path: path, paint: paint, userToPen: .identity)
    }

    // SVG non-scaling strokes supply the full user-to-device transform.
    // Commit fill and stroke together, including deferred pattern resolution.
    package func draw(path: [PathElement2D], paint: Paint, userToPen: Affine2D) throws {
        try writable()
        let saved = state
        let start = commands.count
        let patternStart = normalizedPatterns.count
        defer { state = saved }
        do {
            if let source = paint.fill {
                let ink = try Ink(source)
                if ink.placement.isIdentity {
                    try fill(path, paint: ink.brush, rule: paint.rule)
                } else {
                    try concat(ink.placement)
                    try fill(path.transformed(by: ink.placement.inverted()), paint: ink.brush, rule: paint.rule)
                }
                if case .pattern = source { normalizedPatterns.append(commands.count - 1) }
                state = saved
            }
            if let source = paint.stroke, let style = paint.style {
                let ink = try Ink(source)
                if userToPen.isIdentity && ink.placement.isIdentity && !ink.brush.isImage {
                    try stroke(path, paint: ink.brush, style: style)
                } else {
                    try strokeOutline(path.transformed(by: userToPen), style: style,
                                      penToUser: userToPen.inverted(), paint: ink.brush, paintToUser: ink.placement)
                }
                if case .pattern = source { normalizedPatterns.append(commands.count - 1) }
            }
        } catch {
            commands.removeSubrange(start...)
            normalizedPatterns.removeSubrange(patternStart...)
            throw error
        }
    }

    func fill(_ path: [PathElement2D], paint: RasterBrush, rule: FillRule) throws {
        try writable()
        try paint.validate()
        commands.append(.shape(try RecordedPath(path), paint, rule, nil, state))
    }

    func stroke(_ path: [PathElement2D], paint: RasterBrush, style: StrokeStyle) throws {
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

    func fillPattern(_ path: [PathElement2D], image: ImageID, tile: Rect2D) throws {
        let unitToUser = Affine2D(translationX: tile.minX, y: tile.minY).scaledBy(x: tile.width, y: tile.height)
        try fill(path, paint: .image(image, imageToUser: unitToUser, extend: .repeatPattern), rule: .nonZero)
        normalizedPatterns.append(commands.count - 1)
    }

    public func drawImage(_ image: ImageID, in rect: Rect2D) throws {
        try writable()
        guard rect.validMVGRect else { throw MVGError.invalidGeometry }
        commands.append(.image(image, rect, state))
    }

    public func drawGlyphs(_ run: GlyphRun, brush: GraphicsCore.Brush) throws {
        try writable()
        if case .pattern = brush { throw MVGError.unsupportedFeature }
        let ink = try Ink(brush)
        if ink.placement.isIdentity {
            try drawGlyphs(run, paint: ink.brush)
            return
        }
        if case .fillAndStroke = run.drawingMode { throw MVGError.unsupportedFeature }
        let local = GlyphRun(id: run.id, font: run.font, fontSize: run.fontSize, glyphs: run.glyphs,
                             positions: run.positions, advances: run.advances, orientation: run.orientation,
                             glyphTransforms: run.glyphTransforms,
                             runToUser: try ink.placement.inverted().compose(run.runToUser),
                             drawingMode: run.drawingMode)
        let saved = state
        defer { state = saved }
        try concat(ink.placement)
        if case .stroke(let style) = local.drawingMode {
            try validateGlyphs(local, paint: ink.brush)
            let start = commands.count
            do {
                for i in local.glyphs.indices {
                    try Task.checkCancellation()
                    try strokeGlyphOutline(local, at: i, style: style, paint: ink.brush, paintToUser: ink.placement)
                }
            } catch {
                commands.removeSubrange(start...)
                throw error
            }
        } else {
            try drawGlyphs(local, paint: ink.brush)
        }
    }

    func drawGlyphs(_ run: GlyphRun, paint: RasterBrush) throws {
        try writable()
        try validateGlyphs(run, paint: paint)
        commands.append(.text(run, paint, state))
    }

    private func validateGlyphs(_ run: GlyphRun, paint: RasterBrush) throws {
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
        case .fillAndStroke(let brush, let style):
            let ink = try Ink(brush)
            guard ink.placement.isIdentity else { throw MVGError.unsupportedFeature }
            if case .pattern = brush { throw MVGError.unsupportedFeature }
            try ink.brush.validate()
            try style.validate()
        }
    }

    public func draw(_ child: DisplayList, transform matrix: Affine2D, opacity: Float) throws {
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
        func collect(_ brush: RasterBrush) {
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
                if case .fillAndStroke(let stroke, _) = run.drawingMode { collect(try Ink(stroke).brush) }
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
            guard case .shape(let geometry, .image(let id, let unit, let mode), let rule, let style, let saved) = output[index],
                  let image = resolved[id] else { throw MVGError.invalidResource }
            let placement = try unit.scaledBy(x: 1 / CGFloat(image.width), y: 1 / CGFloat(image.height)).checked()
            output[index] = .shape(geometry, .image(id, imageToUser: placement, extend: mode), rule, style, saved)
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
    private func strokeOutline(_ path: [PathElement2D], style: StrokeStyle, penToUser: Affine2D,
                               paint: RasterBrush, paintToUser: Affine2D) throws {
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
    private func strokeGlyphOutline(_ run: GlyphRun, at i: Int, style: StrokeStyle,
                                    paint: RasterBrush, paintToUser: Affine2D) throws {
        guard let outline = try resources.outline(font: run.font, glyph: run.glyphs[i]) else {
            throw MVGError.unsupportedFeature
        }
        let shape = try RecordedPath(outline).applying(paintToUser.compose(run.placement(at: i)))
        try strokeOutline(shape.path, style: style, penToUser: paintToUser.inverted(),
                          paint: paint, paintToUser: .identity)
    }
}
