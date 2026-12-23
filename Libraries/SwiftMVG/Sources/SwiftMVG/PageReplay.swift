import CoreGraphics
import Metal

private extension RGBA {
    func faded(_ opacity: Float) -> RGBA {
        RGBA(value.x, value.y, value.z, value.w * opacity)
    }
}

private extension Gradient {
    func faded(_ opacity: Float) -> Gradient {
        if opacity == 1 { return self }
        return Gradient(stops.map { .init($0.offset, $0.color.faded(opacity)) }, extend: extend)
    }
}

extension Geometry64 {
    func vectorPath(_ matrix: Matrix64, canvas: CGRect, placement: Matrix64 = .identity,
                    stroke: Stroke64? = nil) throws -> VectorPath {
        let shape = try localized(to: canvas, transform: placement.compose(matrix).checked(), stroke: stroke)
        var result = VectorPath()
        func point(_ p: Point64) throws -> Point {
            let exact = matrix.mapPoint(p)
            let value = Point(exact)
            let error = Point64(value) - exact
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

private extension Matrix64 {
    var localTransform: Transform {
        Transform(Float(a), Float(b), Float(c), Float(d), Float(tx), Float(ty))
    }
}

/// One instance per output. All transforms and visibility decisions precede Float conversion.
final class PageReplay {
    let engine: VectorRenderer
    let options: RenderOptions
    let canvas: CGRect
    let indexed: Bool
    var scene: Scene
    var textures: [any MTLTexture] = []
    private struct TextureKey: Hashable {
        let image: ObjectIdentifier
        let tint: RGBA?
    }
    private struct BitmapKey: Hashable {
        let plan: ObjectIdentifier
        let image: ImageID
    }
    private var slots: [TextureKey: (CGImage, Int)] = [:]
    private var bitmaps: [BitmapKey: CGImage] = [:]
    private var remaining = 65536

    init(engine: VectorRenderer, options: RenderOptions, indexed: Bool = false) {
        self.indexed = indexed
        self.engine = engine
        self.options = options
        canvas = CGRect(x: 0, y: 0, width: options.sample.width, height: options.sample.height)
        scene = Scene(background: options.background)
    }

    func render(_ plan: PagePlan) throws -> any MTLTexture {
        let sample = options.sample
        let shift = Matrix64(translationX: -CGFloat(sample.x), y: -CGFloat(sample.y))
        let local = try shift.compose(options.pageToPixels).checked()
        try replay(plan, transform: local, opacity: 1, blend: .clip)
        try Task.checkCancellation()
        return try engine.render(scene, width: options.sample.width, height: options.sample.height,
                                 images: textures, antialiasing: options.antialiasing)
    }

    private func replay(_ plan: PagePlan, transform: Matrix64, opacity: Float, blend: Blend) throws {
        guard opacity > 0, plan.bounds.applying(transform).intersects(canvas) else { return }
        let boundary = try Geometry64(plan.bounds.mvgPath)
        scene.beginClip(try boundary.vectorPath(transform, canvas: canvas), blend: blend, opacity: opacity)
        defer { scene.endClip() }
        var suppressed = 0
        // Only adjacent text with identical enclosing clips may share coverage.
        // Flush before any state boundary or non-text draw to preserve order.
        var textLayer: PageReplay?
        let commands = plan.recording.commands
        let selection: ReplaySelection?
        if indexed {
            let query = canvas.insetBy(dx: -2, dy: -2).applying(transform.inverted())
            selection = try plan.spatial.query(query.validMVGRect ? query : plan.bounds,
                                               nativeBitmap: options.textRasterization == .nativeBitmap)
        } else {
            selection = nil
        }
        var previousGroup: Int?
        for offset in 0..<(selection?.commands.count ?? commands.count) {
            let index = selection?.commands[offset] ?? offset
            let command = commands[index]
            let indices = selection?.glyphs[index]
            try Task.checkCancellation()
            guard remaining > 0 else { throw MVGError.capacityExceeded }
            remaining -= 1
            if suppressed > 0 {
                switch command {
                case .clip: suppressed += 1
                case .end: suppressed -= 1
                default: break
                }
                continue
            }
            if options.antialiasing != .area,
               case .text(let run, let brush, let state) = command {
                guard state.blend == .normal else { throw MVGError.unsupportedFeature }
                let group = plan.spatial.textGroups[index]
                if let layer = textLayer, group != previousGroup {
                    try compositeText(layer)
                    textLayer = nil
                }
                previousGroup = group
                if !run.glyphs.isEmpty {
                    let layer = textLayer ?? PageReplay(engine: engine, options: options)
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
                guard alpha > 0, !path.bounds.isEmpty, path.bounds.applying(placement).intersects(canvas)
                else { suppressed = 1; continue }
                scene.beginClip(try path.vectorPath(placement, canvas: canvas), rule: rule, blend: mode, opacity: alpha)
            case .end: scene.endClip()
            case .child(let child, let matrix, let alpha, let mode):
                guard let next = plan.children[child.id] else { throw MVGError.invalidResource }
                try replay(next, transform: transform.compose(matrix).checked(), opacity: alpha, blend: mode)
            case .shape(let shape, let brush, let rule, let stroke, let state):
                try paint(shape, brush: brush, rule: rule, stroke: stroke, state: state,
                          matrix: transform.compose(state.transform).checked(), plan: plan)
            case .image(let id, let rect, let state):
                let matrix = try transform.compose(state.transform).checked()
                guard rect.applying(matrix).intersects(canvas) else { continue }
                guard let image = plan.recording.images[id] else { throw MVGError.invalidResource }
                try drawImage(image, rect: rect, matrix: matrix, opacity: state.fill, blend: state.blend)
            case .text(let run, let brush, let state):
                try glyphs(run, brush: brush, state: state, matrix: transform.compose(state.transform).checked(),
                             plan: plan, indices: indices)
            }
        }
        if let layer = textLayer { try compositeText(layer) }
    }

    func withBlend(_ mode: Blend, draw: () throws -> Void) rethrows {
        if mode != .normal { scene.beginClip(.rect(0, 0, Float(canvas.width), Float(canvas.height)), blend: mode) }
        defer { if mode != .normal { scene.endClip() } }
        try draw()
    }

    func paint(_ shape: Geometry64, brush: Brush, rule: FillRule, stroke: Stroke64?,
               state: GraphicsState, matrix: Matrix64, plan: PagePlan) throws {
        let opacity = stroke == nil ? state.fill : state.stroke
        guard opacity > 0, !shape.path.isEmpty else { return }
        if stroke == nil && !shape.bounds.applying(matrix).intersects(canvas) { return }

        // Move the origin near the viewport in user space. Preserve the linear part
        // for non-uniform strokes and for gradients that share the path's coordinates.
        let origin = matrix.inverted().mapPoint(.zero)
        let offset = Matrix64(translationX: -origin.x, y: -origin.y)
        var placement = matrix.compose(.init(translationX: origin.x, y: origin.y))
        var local = offset
        let paint: Paint
        switch brush {
        case .solid(let color):
            paint = .solid(color.faded(opacity))
            if stroke == nil { local = matrix; placement = .identity }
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
            local = imageToUser.inverted()
            placement = try matrix.compose(imageToUser).checked()
            paint = .image(try slot(image), opacity: opacity, extend: mode)
        }
        let path = try shape.vectorPath(local, canvas: canvas, placement: placement, stroke: stroke)
        withBlend(state.blend) {
            if let stroke {
                var style = Stroke(width: Float(stroke.width), join: stroke.join,
                                   cap: stroke.startCap, miterLimit: Float(stroke.miterLimit))
                style.endCap = stroke.endCap
                scene.stroke(path, with: paint, style: style, transform: placement.localTransform)
            } else {
                scene.fill(path, with: paint, rule: rule, transform: placement.localTransform)
            }
        }
    }

    func drawImage(_ image: CGImage, rect: CGRect, matrix: Matrix64, opacity: Float, blend: Blend,
                   tint: RGBA? = nil) throws {
        let w = image.width, h = image.height
        let pixels = Matrix64(a: rect.width / CGFloat(w), b: 0, c: 0, d: rect.height / CGFloat(h),
                              tx: rect.minX, ty: rect.minY)
        let placement = try matrix.compose(pixels).checked()
        let index = try slot(image, tint: tint)
        withBlend(blend) {
            scene.fill(.rect(0, 0, Float(w), Float(h)), with: .image(index, opacity: opacity),
                       transform: placement.localTransform)
        }
    }

    func bitmapImage(_ id: ImageID, plan: PagePlan) throws -> CGImage {
        if let image = plan.recording.images[id] { return image }
        let key = BitmapKey(plan: ObjectIdentifier(plan), image: id)
        if let image = bitmaps[key] { return image }
        let image = try plan.recording.resources.image(id)
        bitmaps[key] = image
        return image
    }

    private func slot(_ image: CGImage, tint: RGBA? = nil) throws -> Int {
        let key = TextureKey(image: ObjectIdentifier(image), tint: tint)
        if let entry = slots[key] { return entry.1 }
        let w = image.width, h = image.height
        guard textures.count < 64, w <= 16384, h <= 16384, w * h <= 1 << 26 else {
            throw MVGError.capacityExceeded
        }
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8,
                                      bytesPerRow: w * 4, space: space,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
              let data = context.data else { throw MVGError.capacityExceeded }
        let bounds = CGRect(x: 0, y: 0, width: w, height: h)
        if let tint {
            context.clip(to: bounds, mask: image)
            context.setFillColor(red: CGFloat(tint.value.x), green: CGFloat(tint.value.y),
                                 blue: CGFloat(tint.value.z), alpha: CGFloat(tint.value.w))
            context.fill(bounds)
        } else {
            context.draw(image, in: bounds)
        }
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba8Unorm,
                                                                 width: w, height: h, mipmapped: false)
        descriptor.usage = .shaderRead
        descriptor.storageMode = .shared
        guard let texture = engine.device.makeTexture(descriptor: descriptor) else { throw MVGError.capacityExceeded }
        texture.replace(region: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0, withBytes: data, bytesPerRow: w * 4)
        let index = textures.count
        textures.append(texture)
        slots[key] = (image, index)
        return index
    }
}
