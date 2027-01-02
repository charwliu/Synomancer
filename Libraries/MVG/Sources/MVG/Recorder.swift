import protocol GraphicsCore.FontResources
import struct GraphicsCore.GlyphRun
import struct GraphicsCore.TextBlob
import struct GraphicsCore.PositionedGlyph
import struct GraphicsCore.FontID
import struct GraphicsCore.ResourceTable
import enum GraphicsCore.Brush
import struct GraphicsCore.Paint
import struct GraphicsCore.ImageID
@_spi(Rendering) import struct GraphicsCore.StrokeStyle
import struct GraphicsCore.Affine2D
import struct GraphicsCore.Rect2D
import enum GraphicsCore.FillRule
import enum GraphicsCore.PathElement2D
import Foundation

struct GraphicsState: Sendable {
    var transform = Affine2D.identity
    var fill: Float = 1
    var stroke: Float = 1
    var blend = Blend.normal
    var clips = 0
    var nearestImage = false
    var outlinedStroke = false
}

/// The positioned glyph array is shared with the text blob. Only paint-space
/// placement and stroke parameters vary between passes.
struct RecordedRun: Sendable {
    let lease: any FontResources
    let font: FontID
    let fontSize: Double
    let glyphs: [PositionedGlyph]
    let runToUser: Affine2D
    let stroke: StrokeStyle?
    let penToPaint: Affine2D

    init(_ run: GlyphRun, lease: any FontResources, placement: Affine2D, stroke: StrokeStyle?,
         single: PositionedGlyph? = nil, penToPaint: Affine2D = .identity) {
        self.penToPaint = penToPaint
        self.lease = lease
        font = run.font
        fontSize = run.fontSize
        glyphs = single.map { [$0] } ?? run.glyphs
        runToUser = placement
        self.stroke = stroke
    }
}

enum Command: Sendable {
    case shape(RecordedPath, RasterBrush, FillRule, StrokeStyle?, GraphicsState)
    case image(ImageID, Rect2D, GraphicsState)
    case text(RecordedRun, RasterBrush, GraphicsState)
    case effect(EffectLayer)
    case pattern(RecordedPattern)
    case child(DisplayList, Affine2D, Float, Blend)
    case clip(RecordedPath, Affine2D, FillRule, Float, Blend)
    case end
}

struct Recording: Sendable {
    let commands: [Command]
    let resources: ResourceTable
    let images: [ImageID: RasterImage]
    let depth: Int
    var sourceRanges: [Range<Int>]?
}

/// A task-local builder. No mutable recording state escapes finish().
public final class MVGRecorder: MVGContext {
    private let bounds: Rect2D
    private let resources: ResourceTable
    private var state = GraphicsState()
    private var stack: [(saved: GraphicsState, layer: Int?)] = []
    private var masks = [Int: ImageMaskGroup]()
    private var commands: [Command] = []
    private var sealed = false
    private var freezing = false
    private var depth = 1
    public var transform: Affine2D { state.transform }

    public init(bounds: Rect2D, resources: ResourceTable) throws {
        guard bounds.validMVGRect else { throw MVGError.invalidGeometry }
        self.bounds = bounds
        self.resources = resources
    }

    private var gradientAlpha: Gradient.AlphaInterpolation = .premultiplied

    package convenience init(bounds: Rect2D, resources: ResourceTable,
                             gradientAlpha: Gradient.AlphaInterpolation) throws {
        try self.init(bounds: bounds, resources: resources)
        self.gradientAlpha = gradientAlpha
    }

    private func writable() throws {
        if sealed || freezing { throw MVGError.invalidState }
    }

    private func validateOpacity(_ value: Float) throws {
        guard (0...1).contains(value) else { throw MVGError.invalidState }
    }

    public func save() throws {
        try writable()
        stack.append((state, nil))
    }

    private func pop(layer: Bool) throws {
        try writable()
        guard let entry = stack.last, (entry.layer != nil) == layer else { throw MVGError.invalidState }
        for _ in entry.saved.clips..<state.clips { commands.append(.end) }
        if let start = entry.layer { masks[start]?.end = commands.count - 1 }
        state = entry.saved
        stack.removeLast()
    }

    public func restore() throws { try pop(layer: false) }
    public func endLayer() throws { try pop(layer: true) }

    public func concat(_ matrix: Affine2D) throws {
        try writable()
        state.transform = try transform.compose(matrix.checked()).checked()
    }

    func setFillOpacity(_ value: Float) throws {
        try writable()
        try validateOpacity(value)
        state.fill = value
    }

    func setStrokeOpacity(_ value: Float) throws {
        try writable()
        try validateOpacity(value)
        state.stroke = value
    }

    func setBlend(_ mode: Blend) throws {
        try writable()
        guard mode != .clip else { throw MVGError.invalidState }
        state.blend = mode
    }

    public func clip(_ path: [PathElement2D], rule: FillRule) throws {
        try writable()
        commands.append(.clip(try RecordedPath(path), transform, rule, 1, .clip))
        state.clips += 1
    }

    public func beginLayer(_ layer: MVGLayer) throws {
        try beginLayer(layer, blend: layer.blend.raster)
    }

    package func beginLayer(_ layer: MVGLayer, blend: Blend) throws {
        try writable()
        let shape = try RecordedPath(layer.bounds.mvgPath)
        let index = commands.count
        if let mask = layer.mask {
            let box = layer.bounds.applying(transform)
            guard box.validMVGRect else { throw MVGError.invalidGeometry }
            masks[index] = ImageMaskGroup(mask: mask, frame: layer.bounds, transform: transform, bounds: box)
        }
        stack.append((state, index))
        commands.append(.clip(shape, transform, .nonZero, Float(layer.opacity) * state.fill, blend))
        state.clips += 1
        state.fill = 1
        state.stroke = 1
        state.blend = .normal
    }

    public func draw(path: [PathElement2D], paint: GraphicsCore.Paint) throws {
        try draw(path: path, paint: paint, userToPen: .identity)
    }

    // SVG non-scaling strokes supply the full user-to-device transform.
    // Commit fill and stroke together, including deferred pattern resolution.
    package func draw(path: [PathElement2D], paint: GraphicsCore.Paint, userToPen: Affine2D,
                      outlineRectangle: Bool = false) throws {
        try writable()
        let saved = state
        let start = commands.count
        defer { state = saved }
        do {
            if let source = paint.fill {
                let ink = try Ink(source, alpha: gradientAlpha)
                if ink.placement.isIdentity {
                    try fill(path, paint: ink.brush, rule: paint.rule)
                } else {
                    try concat(ink.placement)
                    try fill(path.transformed(by: ink.placement.inverted()), paint: ink.brush, rule: paint.rule)
                }
                state = saved
            }
            if let source = paint.stroke, let style = paint.style {
                let ink = try Ink(source, alpha: gradientAlpha)
                if userToPen.isIdentity && ink.placement.isIdentity && !ink.brush.isImage {
                    try stroke(path, paint: ink.brush, style: style, outlineRectangle: outlineRectangle)
                } else {
                    try strokeOutline(path.transformed(by: userToPen), style: style,
                                      penToUser: userToPen.inverted(), paint: ink.brush, paintToUser: ink.placement)
                }
            }
        } catch {
            commands.removeSubrange(start...)
            throw error
        }
    }

    func fill(_ path: [PathElement2D], paint: RasterBrush, rule: FillRule) throws {
        try writable()
        try paint.validate()
        commands.append(.shape(try RecordedPath(path), paint, rule, nil, state))
    }

    func stroke(_ path: [PathElement2D], paint: RasterBrush, style: StrokeStyle, outlineRectangle: Bool = false) throws {
        try writable()
        try style.validate()
        try paint.validate()
        let geometry = try RecordedPath(path)
        // Preserve the two joined stroke contours of an affine rectangle across tile replays.
        let requiresOutline = outlineRectangle && geometry.path == geometry.bounds.mvgPath
        let pointOutline = try geometry.squarePointOutline(style)
        if style.dash.isEmpty && style.outlineJoin == nil && !requiresOutline && pointOutline == nil {
            commands.append(.shape(geometry, paint, .nonZero, style, state))
        } else {
            var fill = state
            fill.fill = state.stroke
            fill.outlinedStroke = true
            commands.append(.shape(try pointOutline ?? geometry.stroked(style), paint, .nonZero, nil, fill))
        }
    }

    func fillPattern(_ path: [PathElement2D], image: ImageID, tile: Rect2D) throws {
        let unitToUser = Affine2D(translationX: tile.minX, y: tile.minY).scaledBy(x: tile.width, y: tile.height)
        try fill(path, paint: .image(image, imageToUser: unitToUser, extend: .repeatPattern), rule: .nonZero)
    }

    public func draw(image: ImageID, in rect: Rect2D) throws {
        try draw(image: image, in: rect, nearest: false)
    }

    package func draw(image: ImageID, in rect: Rect2D, nearest: Bool) throws {
        try writable()
        guard rect.validMVGRect else { throw MVGError.invalidGeometry }
        var placement = state
        placement.nearestImage = nearest
        commands.append(.image(image, rect, placement))
    }

    public func draw(text: TextBlob, paint: GraphicsCore.Paint) throws {
        try writable()
        try Task.checkCancellation()
        let fonts = Set(text.runs.map(\.font))
        try resources.validateFonts(fonts)
        // Shared layout permits degenerate transforms. Replay requires invertible placements.
        for run in text.runs {
            try Task.checkCancellation()
            _ = try run.runToUser.checked()
            for glyph in run.glyphs {
                if let transform = glyph.transform { _ = try transform.checked() }
            }
        }
        let start = commands.count
        let saved = state
        defer { state = saved }
        do {
            if let fill = paint.fill { try recordText(text, ink: Ink(fill, alpha: gradientAlpha), stroke: nil) }
            state = saved
            if let brush = paint.stroke, let stroke = paint.style {
                try stroke.validate()
                try recordText(text, ink: Ink(brush, alpha: gradientAlpha), stroke: stroke)
            }
        } catch {
            commands.removeSubrange(start...)
            throw error
        }
    }

    private func recordText(_ text: TextBlob, ink: Ink, stroke: StrokeStyle?) throws {
        try ink.brush.validate()
        let inverse = ink.placement.isIdentity ? .identity : try ink.placement.inverted()
        if !ink.placement.isIdentity { try concat(ink.placement) }
        for run in text.runs {
            try Task.checkCancellation()
            let placement = ink.placement.isIdentity ? run.runToUser : try inverse.compose(run.runToUser).checked()
            let local = RecordedRun(run, lease: text.fonts, placement: placement, stroke: stroke)
            if let stroke, !ink.placement.isIdentity {
                for i in local.glyphs.indices {
                    try Task.checkCancellation()
                    let glyph = local.glyphs[i]
                    if let outline = try local.lease.outline(glyph.id, in: local.font) {
                        let shape = try RecordedPath(outline).applying(ink.placement.compose(local.placement(at: i)))
                        try strokeOutline(shape.path, style: stroke, penToUser: inverse,
                                          paint: ink.brush, paintToUser: .identity)
                    } else {
                        // Bitmap bearings and coverage depend on the requested scale.
                        let deferred = RecordedRun(run, lease: text.fonts, placement: placement, stroke: stroke,
                                                   single: glyph, penToPaint: inverse)
                        commands.append(.text(deferred, ink.brush, state))
                    }
                }
            } else {
                commands.append(.text(local, ink.brush, state))
            }
        }
    }

    public func draw(list child: DisplayList, transform matrix: Affine2D, opacity: Double) throws {
        try writable()
        guard (0...1).contains(opacity) else { throw MVGError.invalidState }
        guard let recording = child.storage as? Recording else { throw MVGError.invalidResource }
        guard recording.depth < 64 else { throw MVGError.capacityExceeded }
        let placement = try transform.compose(matrix.checked()).checked()
        commands.append(.child(child, placement, Float(opacity) * state.fill, state.blend))
        depth = max(depth, recording.depth + 1)
    }

    package func fillPattern(_ path: [PathElement2D], rule: FillRule, tile: DisplayList,
                             tileToUser: Affine2D, replayCost: Int) throws {
        try writable()
        guard let recording = tile.storage as? Recording else { throw MVGError.invalidResource }
        guard recording.depth < 64, replayCost > 0 else { throw MVGError.capacityExceeded }
        let shape = try RecordedPath(path)
        commands.append(.pattern(.init(tile: tile, shape: shape, rule: rule,
                                       tileToUser: try tileToUser.checked(), state: state, replayCost: replayCost)))
        depth = max(depth, recording.depth + 1)
    }

    package func composite(_ content: DisplayList, filters: [LayerFilter], clip: DisplayList?,
                           mask: DisplayList?, inputs: [Int: DisplayList] = [:],
                           inputClips: LayerInputClips? = nil, outputIsCropped: Bool = false,
                           samplePaintedContent: Bool = false,
                           blend: Blend = .normal, mode: MaskMode, opacity: Float) throws {
        try writable()
        try validateOpacity(opacity)
        let effect = EffectLayer(content: content, filters: filters, clip: clip, mask: mask, inputs: inputs,
                                 inputClips: inputClips, outputIsCropped: outputIsCropped,
                                 samplePaintedContent: samplePaintedContent,
                                 blend: blend, mode: mode, opacity: opacity, placement: transform)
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
        var images = Set(masks.values.map { $0.mask.image })
        var fonts = Set<FontID>()
        var patterns = [Int]()
        func collect(_ brush: RasterBrush, at index: Int) {
            if case .image(let id, _, let mode) = brush {
                images.insert(id)
                if mode == .repeatPattern { patterns.append(index) }
            }
        }
        for (index, command) in commands.enumerated() {
            try Task.checkCancellation()
            switch command {
            case .image(let id, _, _): images.insert(id)
            case .shape(_, let paint, _, _, _): collect(paint, at: index)
            case .text(let run, let paint, _):
                fonts.insert(run.font)
                collect(paint, at: index)
            default: break
            }
        }
        let selectedResources = try resources.selecting(images: images, fonts: fonts)
        var resolved = [ImageID: RasterImage]()
        for (id, image) in selectedResources.images {
            try Task.checkCancellation()
            resolved[id] = try image.mvgImage()
        }
        // Resolve the same unit tile for shapes and runs, after orientation
        // and resource validation. Rolled-back commands leave no side indices.
        func texels(_ brush: RasterBrush) throws -> RasterBrush {
            guard case .image(let id, let unit, let mode) = brush,
                  let image = resolved[id] else { throw MVGError.invalidResource }
            let placement = try unit.scaledBy(x: 1 / Double(image.width), y: 1 / Double(image.height)).checked()
            return .image(id, imageToUser: placement, extend: mode)
        }
        var output = commands
        for index in patterns {
            try Task.checkCancellation()
            switch commands[index] {
            case .shape(let geometry, let paint, let rule, let style, let saved):
                output[index] = .shape(geometry, try texels(paint), rule, style, saved)
            case .text(let run, let paint, let saved):
                output[index] = .text(run, try texels(paint), saved)
            default: throw MVGError.invalidState
            }
        }
        for _ in 0..<state.clips { output.append(.end) }
        let recording = try Recording.seal(output, masks: masks, resources: selectedResources,
                                           images: resolved, depth: depth)
        try Task.checkCancellation()
        sealed = true
        return DisplayList(id: UUID(), bounds: bounds, resources: selectedResources, commandCount: commands.count, storage: recording)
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
            if !masks.isEmpty { masks = masks.filter { $0.key < count } }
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
        fill.outlinedStroke = true
        fill.transform = try transform.compose(placement).checked()
        commands.append(.shape(shape, paint, .nonZero, nil, fill))
    }
}

extension MVGRecorder {
    @_spi(PDFImage) public func draw(image: ImageID, in rect: Rect2D, interpolate: Bool) throws {
        try draw(image: image, in: rect, nearest: !interpolate)
    }
}
