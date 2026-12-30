import protocol GraphicsCore.FontResources
import enum GraphicsCore.LineCap
import struct GraphicsCore.GlyphID
import struct GraphicsCore.StrokeStyle
import struct GraphicsCore.Affine2D
import struct GraphicsCore.Rect2D
import enum GraphicsCore.FillRule
import struct GraphicsCore.Point2D
import Metal

private extension RGBA {
    func faded(_ opacity: Float) -> RGBA {
        RGBA(value.x, value.y, value.z, value.w * opacity)
    }
}

private extension Gradient {
    func faded(_ opacity: Float) -> Gradient {
        if opacity == 1 { return self }
        var result = Gradient(stops.map { .init(position: $0.offset, $0.color.faded(opacity)) }, extend: extend)
        result.interpolation = interpolation
        result.alphaInterpolation = alphaInterpolation
        result.focalOffset = focalOffset
        result.innerRatio = innerRatio
        return result
    }
}

private extension SIMD2 where Scalar == Float {
    init(_ point: Point2D) { self.init(Float(point.x), Float(point.y)) }
}

extension RecordedPath {
    func vectorPath(_ matrix: Affine2D, canvas: Rect2D, placement: Affine2D = .identity,
                    stroke: StrokeStyle? = nil) throws -> VectorPath {
        let shape = try localized(to: canvas, transform: placement.compose(matrix).checked(), stroke: stroke)
        var result = VectorPath()
        result.circularDash = circularDash
        result.reserveCapacity(shape.path.count)
        func point(_ p: Point2D) throws -> Point {
            let exact = matrix.mapPoint(p)
            // Align radial vertices before narrowing to Float so integer
            // tile translations do not change the fractional endpoint.
            let value: Point
            if circularDash && placement.a == 1 && placement.b == 0 && placement.c == 0 && placement.d == 1 {
                value = Point(Point2D((exact.x * 4096).rounded(.toNearestOrEven) / 4096,
                              (exact.y * 4096).rounded(.toNearestOrEven) / 4096))
            } else {
                value = Point(exact)
            }
            let error = Point2D(Double(value.x), Double(value.y)) - exact
            guard abs(placement.a * error.x + placement.c * error.y) <= 1.0 / 256,
                  abs(placement.b * error.x + placement.d * error.y) <= 1.0 / 256
            else { throw MVGError.invalidGeometry }
            guard value.x.isFinite, value.y.isFinite else { throw MVGError.invalidGeometry }
            return value
        }
        for element in shape.path {
            switch element {
            case .move(let p): result.move(to: try point(p))
            case .line(let p): result.line(to: try point(p))
            case .quad(let p, let q): result.quad(to: try point(q), control: try point(p))
            case .cubic(let p, let q, let r):
                result.cubic(to: try point(r), control1: try point(p), control2: try point(q))
            case .close: result.close()
            }
        }
        return result
    }
}

private extension Affine2D {
    var localTransform: Transform {
        Transform(Float(a), Float(b), Float(c), Float(d), Float(tx), Float(ty))
    }
}

/// One instance per output. All transforms and visibility decisions precede Float conversion.
final class PageReplay {
    let options: RenderOptions
    let canvas: Rect2D
    let indexed: Bool
    let wide: Bool
    let atlasCache: GlyphAtlasCache
    var atlasBuilder: AtlasBuilder?
    var groupHasBitmap = false
    var scene: Scene
    var textures: [RasterSource] = []
    var patternSlots: [PatternRasterKey: Int] = [:]
    let patternFallbackBudget: PatternFallbackBudget
    private struct TextureKey: Hashable {
        let image: ObjectIdentifier
        let tint: RGBA?
    }
    private struct BitmapKey: Hashable {
        let plan: ObjectIdentifier
        let glyph: GlyphKey
        let size: Int
    }
    private var slots: [TextureKey: (RasterImage, Int)] = [:]
    private var bitmaps: [BitmapKey: GlyphBitmap] = [:]
    // Bound retained outline memory even for a page of distinct color glyphs.
    private var lastContour: (RasterImage, RecordedPath)?

    func contour(for bitmap: GlyphBitmap) throws -> RecordedPath {
        if let (image, path) = lastContour, image === bitmap.image { return path }
        let path = try bitmap.contour()
        lastContour = (bitmap.image, path)
        return path
    }

    init(options: RenderOptions, indexed: Bool = false, wide: Bool = false, atlas: GlyphAtlasCache,
         patternFallbackBudget: PatternFallbackBudget = PatternFallbackBudget()) {
        atlasCache = atlas
        self.patternFallbackBudget = patternFallbackBudget
        self.indexed = indexed
        self.wide = wide
        self.options = options
        canvas = Rect2D(x: 0, y: 0, width: Double(options.sample.width), height: Double(options.sample.height))
        scene = Scene(background: options.background)
        let start = options.gridOffset &+ SIMD2(options.sample.x, options.sample.y)
        scene.gridOffset = SIMD2(RenderOptions.gridCoordinate(start.x), RenderOptions.gridCoordinate(start.y))
    }

    private var gridPlacement: Affine2D {
        Affine2D(translationX: -Double(scene.gridOffset.x), y: -Double(scene.gridOffset.y))
    }

    private func beginClip(_ path: RecordedPath, matrix: Affine2D, rule: FillRule = .nonZero,
                           blend: Blend, opacity: Float) throws {
        let placement = gridPlacement
        let local = try placement.inverted().compose(matrix)
        scene.beginClip(try path.vectorPath(local, canvas: canvas, placement: placement),
                        rule: rule, transform: placement.localTransform, blend: blend, opacity: opacity)
    }

    func record(_ plan: PagePlan, clipToBounds: Bool = true) throws {
        let sample = options.sample
        let shift = Affine2D(translationX: -Double(sample.x), y: -Double(sample.y))
        let local = try shift.compose(options.pageToPixels).checked()
        try replay(plan, transform: local, opacity: 1, blend: .clip, clipToBounds: clipToBounds)
        try Task.checkCancellation()
    }

    func replay(_ plan: PagePlan, transform: Affine2D, opacity: Float, blend: Blend,
                clipToBounds: Bool = true, visibility: Rect2D? = nil) throws {
        let bounds = plan.bounds.applying(transform)
        guard opacity > 0, bounds.intersects(canvas) else { return }
        var visible = visibility ?? canvas
        var clipBounds = [Rect2D]()
        if clipToBounds {
            visible = visible.intersection(bounds.integral)
            let boundary = try RecordedPath(plan.bounds.mvgPath)
            try beginClip(boundary, matrix: transform, blend: blend, opacity: opacity)
        }
        defer { if clipToBounds { scene.endClip() } }
        var suppressed = 0
        // Only adjacent text with identical enclosing clips may share coverage.
        // Flush before any state boundary or non-text draw to preserve order.
        var textLayer: PageReplay?
        let commands = plan.recording.commands
        let selection: ReplaySelection?
        if indexed {
            let query = try canvas.insetBy(dx: -2, dy: -2).applying(transform.inverted())
            selection = try plan.spatial.query(query.validMVGRect ? query : plan.bounds)
        } else {
            selection = nil
        }
        var previousGroup: Int?
        var pending: InstanceKey?
        var start = 0
        var replayed = false
        func finishInstances() throws {
            guard let key = pending else { return }
            if !replayed {
                try flushAtlas()
                let pages = textures[start...].compactMap { source -> AtlasPage? in
                    if case .atlas(let page) = source { return page }
                    return nil
                }
                // A group with embedded strikes also contains image draws.
                if !groupHasBitmap && options.textRasterization != .pageLocalAtlas { atlasCache.store(pages, for: key) }
                groupHasBitmap = false
            }
            pending = nil
            replayed = false
        }
        for offset in 0..<(selection?.commands.count ?? commands.count) {
            let index = selection?.commands[offset] ?? offset
            let command = commands[index]
            let indices = selection?.glyphs[index]
            try Task.checkCancellation()
            if suppressed > 0 {
                switch command {
                case .clip: suppressed += 1
                case .end: suppressed -= 1
                default: break
                }
                continue
            }
            if options.textRasterization.usesOutlineAtlas {
                if case .text(let run, let brush, let state) = command {
                    let group = plan.spatial.textGroups[index]
                    try MVGFrameTrace.measure(.glyphs) {
                        if pending == nil || group != previousGroup {
                            try finishInstances()
                            previousGroup = group
                            let key = InstanceKey(list: plan.id, first: index, transform: transform,
                                canvas: canvas, indexed: indexed, raster: options.textRasterization,
                                aa: options.textAntialiasing)
                            pending = key
                            start = textures.count
                            if let pages = atlasCache.pages(for: key) {
                                for page in pages { appendAtlas(page) }
                                replayed = true
                                MVGFrameTrace.current?.reuse(groups: 1)
                            } else {
                                MVGFrameTrace.current?.reuse(prepared: 1)
                            }
                        }
                        if replayed { return }
                        try atlasGlyphs(run, brush: brush, state: state,
                                        matrix: transform.compose(state.transform).checked(), plan: plan, indices: indices)
                    }
                    continue
                }
                if pending != nil { try MVGFrameTrace.measure(.glyphs) { try finishInstances() } }
            }
            // The single-sample path must cover glyph outlines in the same
            // pass as shapes. The separate text layer always smooths edges.
            if options.antialiasing != .area, options.antialiasing != .singleSample,
               case .text(let run, let brush, let state) = command {
                guard state.blend == .normal else { throw MVGError.unsupportedFeature }
                let group = plan.spatial.textGroups[index]
                if let layer = textLayer, group != previousGroup {
                    try compositeText(layer)
                    textLayer = nil
                }
                previousGroup = group
                if !run.glyphs.isEmpty {
                    let layer = textLayer ?? PageReplay(options: options, wide: wide, atlas: atlasCache)
                    layer.scene.background = .clear
                    try layer.glyphs(run, brush: brush, state: state,
                                     matrix: transform.compose(state.transform).checked(), plan: plan, indices: indices)
                    textLayer = layer
                }
                continue
            }
            if let layer = textLayer {
                try compositeText(layer)
                textLayer = nil
            }
            switch command {
            case .clip(let path, let matrix, let rule, let alpha, let mode):
                let placement = try transform.compose(matrix).checked()
                let box = path.bounds.applying(placement)
                guard alpha > 0, !path.bounds.isEmpty, box.intersects(canvas)
                else { suppressed = 1; continue }
                clipBounds.append(visible)
                // Clip coverage can occupy any sample pixel touching the path's bounds.
                visible = visible.intersection(box.integral)
                try beginClip(path, matrix: placement, rule: rule, blend: mode, opacity: alpha)
            case .end:
                guard let previous = clipBounds.popLast() else { throw MVGError.invalidState }
                visible = previous
                scene.endClip()
            case .effect(let layer):
                try composite(layer, in: plan, transform: transform, visible: visible)
            case .pattern(let pattern):
                try drawPattern(pattern, in: plan, transform: transform, visible: visible)
            case .child(let child, let matrix, let alpha, let mode):
                guard let next = plan.children[child.id] else { throw MVGError.invalidResource }
                try replay(next, transform: transform.compose(matrix).checked(), opacity: alpha, blend: mode,
                           visibility: visible)
            case .shape(let shape, let brush, let rule, let stroke, let state):
                let matrix = try transform.compose(state.transform).checked()
                let visibleShape = options.textRasterization == .pageLocalAtlas && shape.path.count > 8192
                    ? try shape.chartSlice(in: canvas, matrix: matrix, stroke: stroke) : shape
                guard !visibleShape.path.isEmpty else { continue }
                try paint(visibleShape, brush: brush, rule: rule, stroke: stroke, state: state,
                          matrix: matrix, plan: plan)
            case .image(let id, let rect, let state):
                let matrix = try transform.compose(state.transform).checked()
                guard rect.applying(matrix).intersects(canvas) else { continue }
                guard let image = plan.recording.images[id] else { throw MVGError.invalidResource }
                try drawImage(image, rect: rect, matrix: matrix, opacity: state.fill, blend: state.blend, nearest: state.nearestImage)
            case .text(let run, let brush, let state):
                try glyphs(run, brush: brush, state: state, matrix: transform.compose(state.transform).checked(),
                             plan: plan, indices: indices)
            }
        }
        try MVGFrameTrace.measure(.glyphs) { try finishInstances() }
        if let layer = textLayer { try compositeText(layer) }
    }

    func withBlend(_ mode: Blend, draw: () throws -> Void) rethrows {
        if mode != .normal { scene.beginClip(.rect(0, 0, Float(canvas.width), Float(canvas.height)), blend: mode) }
        defer { if mode != .normal { scene.endClip() } }
        try draw()
    }

    func paint(_ shape: RecordedPath, brush: RasterBrush, rule: FillRule, stroke: StrokeStyle?,
               state: GraphicsState, matrix: Affine2D, plan: PagePlan,
               glyphOutline: Bool = false) throws {
        let opacity = stroke == nil ? state.fill : state.stroke
        guard opacity > 0, !shape.path.isEmpty else { return }
        if stroke == nil && !shape.bounds.applying(matrix).intersects(canvas) { return }

        // Move the origin near the viewport in user space. Preserve the linear part
        // for non-uniform strokes and for gradients that share the path's coordinates.
        let anchor = Point2D(-Double(scene.gridOffset.x), -Double(scene.gridOffset.y))
        let origin = try matrix.inverted().mapPoint(anchor)
        let offset = Affine2D(translationX: -origin.x, y: -origin.y)
        var placement = try matrix.compose(.init(translationX: origin.x, y: origin.y))
        var local = offset
        let paint: Paint
        switch brush {
        case .solid(let color):
            paint = .solid(color.faded(opacity))
            // A quarter turn preserves the pen. Rotate the glyph in Double
            // before narrowing its outline, just as for a glyph-local rotation.
            // Keep scaled or sheared strokes in their original pen space.
            let quarterTurn = glyphOutline && abs(matrix.a) <= Double.ulpOfOne &&
                abs(matrix.d) <= Double.ulpOfOne && abs(matrix.b) == 1 && matrix.c == -matrix.b
            if stroke == nil || quarterTurn {
                // Apply the crop in the shader after subdivision. Narrow the
                // same device point to Float for both the page and its crops.
                placement = gridPlacement
                local = try Affine2D(translationX: -anchor.x, y: -anchor.y).compose(matrix)
            }
            else if let stroke, stroke.join == .round || (
                matrix.b == 0 && matrix.c == 0 &&
                (max(abs(matrix.a), abs(matrix.d)) * max(1, stroke.width) < 1 ||
                    (matrix.a == 1 && matrix.d == 1 && stroke.width == 1 &&
                     matrix.tx == matrix.tx.rounded() && matrix.ty == matrix.ty.rounded() &&
                     shape.path.contains {
                         if case .line = $0 { return true }
                         return false
                     })) &&
                shape.path.contains { element in
                    switch element {
                    case .quad, .cubic: true
                    default: false
                    }
                }
            ) {
                // A minified hairline needs its offset normals evaluated before
                // translation. Rebasing into the page first loses pen precision.
                // Keep the same pen coordinates for every crop. Large page
                // coordinates still need the viewport-relative Float origin.
                let x = max(abs(shape.bounds.minX), abs(shape.bounds.maxX))
                let y = max(abs(shape.bounds.minY), abs(shape.bounds.maxY))
                if abs(matrix.a) * x + abs(matrix.c) * y + abs(matrix.tx) <= 16384,
                   abs(matrix.b) * x + abs(matrix.d) * y + abs(matrix.ty) <= 16384 {
                    local = .identity
                    placement = matrix
                }
            }
        case .linear(let gradient, let start, let end):
            paint = .linear(gradient.faded(opacity), from: Point(start - origin), to: Point(end - origin))
        case .radial(let gradient, let center, let radius):
            paint = .radial(gradient.faded(opacity), center: Point(center - origin), radius: Float(radius))
        case .sweep(let gradient, let center, let start, let end):
            paint = .sweep(gradient.faded(opacity), center: Point(center - origin),
                           startRadians: Float(start), endRadians: Float(end))
        case .image(let id, let imageToUser, let mode):
            guard stroke == nil else { throw MVGError.unsupportedFeature }
            guard let image = plan.recording.images[id] else { throw MVGError.invalidResource }
            local = try imageToUser.inverted()
            placement = try matrix.compose(imageToUser).checked()
            paint = .image(try slot(image), opacity: opacity, extend: mode)
        }
        var path = try shape.vectorPath(local, canvas: canvas, placement: placement, stroke: stroke)
        path.expandedOutline = glyphOutline || state.outlinedStroke
        // Both filled contours and strokes can straddle a half-byte coverage
        // tie when the tile origin changes under a rotation.
        if !wide, !shape.flattenedCurve, case .solid = paint,
           matrix.a != 0, matrix.b != 0, matrix.c != 0, matrix.d != 0 {
            let isStroke = stroke != nil || state.outlinedStroke
            path.stableCoverage = path.commands.allSatisfy {
                switch $0 {
                case .move(let p), .line(let p):
                    // Solid fills are already in device coordinates. Preserve
                    // subpixel geometry (including transformed glyph outlines).
                    isStroke || (p.x == p.x.rounded() && p.y == p.y.rounded())
                case .close: true
                case .quad, .cubic: false
                }
            }
        }
        withBlend(state.blend) {
            if let stroke {
                func cap(_ cap: LineCap) -> Stroke.Cap {
                    switch cap {
                    case .butt: .butt
                    case .round: .round
                    case .square: .square
                    }
                }
                let join: Stroke.Join = switch stroke.join {
                case .miter: .miter
                case .bevel: .bevel
                case .round: .round
                }
                var style = Stroke(width: Float(stroke.width), join: join, cap: cap(stroke.startCap),
                                   miterLimit: Float(stroke.miterLimit))
                style.endCap = cap(stroke.endCap)
                scene.stroke(path, with: paint, style: style, transform: placement.localTransform)
            } else {
                scene.fill(path, with: paint, rule: rule, transform: placement.localTransform)
            }
        }
    }

    func drawImage(_ image: RasterImage, rect: Rect2D, matrix: Affine2D, opacity: Float, blend: Blend,
                   tint: RGBA? = nil, nearest: Bool = false) throws {
        let w = image.width, h = image.height
        let pixels = Affine2D(a: rect.width / Double(w), b: 0, c: 0, d: rect.height / Double(h),
                              tx: rect.minX, ty: rect.minY)
        let placement = try matrix.compose(pixels).checked()
        let index = try slot(image, tint: tint)
        withBlend(blend) {
            scene.draws.append(.init(path: .rect(0, 0, Float(w), Float(h)), transform: placement.localTransform,
                                     rule: .nonZero, stroke: nil, operation: .paint(.image(index, opacity: opacity)),
                                     nearestImage: nearest))
        }
    }

    // A glyph is local to the immutable plan, face instance and requested raster scale.
    func bitmap(_ glyph: GlyphKey, size: Int, plan: PagePlan, fonts: any FontResources) throws -> GlyphBitmap {
        let key = BitmapKey(plan: ObjectIdentifier(plan), glyph: glyph, size: size)
        if let cached = bitmaps[key] { return cached }
        let value = try GlyphBitmap(fonts.bitmap(GlyphID(glyph.glyph), in: glyph.font, pixelsPerEm: Double(size)))
        bitmaps[key] = value
        return value
    }

    private func slot(_ image: RasterImage, tint: RGBA? = nil) throws -> Int {
        let key = TextureKey(image: ObjectIdentifier(image), tint: tint)
        if let entry = slots[key] { return entry.1 }
        let w = image.width, h = image.height
        guard w <= 16384, h <= 16384, w * h <= 1 << 26 else {
            throw MVGError.capacityExceeded
        }
        let index = textures.count
        textures.append(.bitmap(image, tint))
        slots[key] = (image, index)
        return index
    }
}
