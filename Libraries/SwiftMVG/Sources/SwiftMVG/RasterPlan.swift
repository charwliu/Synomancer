import CoreGraphics
import Metal

enum RasterSource: Sendable {
    case bitmap(CGImage, RGBA?)
    case text(Scene, [RasterSource])
    case atlas(AtlasPage)
}

struct BitmapUpload: Sendable {
    let image: CGImage
    let tint: RGBA?

    func upload(to texture: any MTLTexture) throws {
        let w = image.width, h = image.height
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
        texture.replace(region: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0,
                        withBytes: data, bytesPerRow: w * 4)
    }
}

struct Surface: Sendable {
    let width, height: Int
    var upload: BitmapUpload?
    var floating = false
    var renderTarget = false

    var descriptor: MTLTextureDescriptor {
        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: floating ? .rgba32Float : .rgba8Unorm,
                                                        width: width, height: height, mipmapped: false)
        d.usage = upload == nil ? [.shaderRead, .shaderWrite] : .shaderRead
        if renderTarget { d.usage = [.shaderRead, .renderTarget] }
        d.storageMode = .shared
        return d
    }
}

struct RasterBatch: Sendable {
    let encoding: Encoding
    let background: RGBA
    let aa: Antialiasing
    let inputs: [Int]
    let previous: Int?
    let target: Int
    let rect: PixelRect

    func arena(growth: Int) throws -> Arena {
        try Arena(encoding, width: rect.width, height: rect.height, background: background,
                  growth: growth, antialiasing: aa, continuation: previous != nil, x: rect.x, y: rect.y)
    }
}

private extension Scene.Draw {
    var image: Int? {
        if case .paint(.image(let id, _, _)) = operation { return id }
        return nil
    }

    func remap(_ slot: Int) -> Self {
        guard case .paint(.image(_, let opacity, let mode)) = operation else { return self }
        return .init(path: path, transform: transform, rule: rule, stroke: stroke,
                     operation: .paint(.image(slot, opacity: opacity, extend: mode)))
    }
}

/// Device-independent streams. A target of -1 denotes the caller's output.
/// All other indices are local to this plan, never actual GPU resources.
struct RasterPlan: Sendable {
    private(set) var surfaces = [Surface]()
    private(set) var batches = [RasterBatch]()
    var atlases = [(page: AtlasPage, target: Int, source: Int)]()
    let output: Surface

    init(_ page: PagePlan, options: RenderOptions, indexed: Bool?, atlas: GlyphAtlasCache) throws {
        let sample = options.sample
        output = Surface(width: sample.width, height: sample.height)
        // Large samples are subdivided before building any command streams.
        let columns = (sample.width + 255) / 256
        let step = (256 / columns) * 256
        for y in stride(from: 0, to: sample.height, by: step) {
            try Task.checkCancellation()
            let part = PixelRect(x: sample.x, y: sample.y + y, width: sample.width,
                                 height: min(step, sample.height - y))
            let local = RenderOptions(canvas: options.canvas, pageToPixels: options.pageToPixels,
                                      region: part, background: options.background,
                                      antialiasing: options.antialiasing, textRasterization: options.textRasterization,
                                      textAntialiasing: options.textAntialiasing, priority: options.priority)
            let replay = PageReplay(options: local, indexed: indexed ?? (part != options.canvas), atlas: atlas)
            try replay.record(page)
            try append(replay.scene, sources: replay.textures, aa: options.antialiasing,
                       target: -1, rect: .init(x: 0, y: y, width: part.width, height: part.height))
        }
    }

    private mutating func append(_ scene: Scene, sources: [RasterSource], aa: Antialiasing,
                                 target: Int, rect: PixelRect) throws {
        let local = PixelRect(x: 0, y: 0, width: rect.width, height: rect.height)
        var ids = [Int]()
        for source in sources {
            try Task.checkCancellation()
            let id = surfaces.count
            ids.append(id)
            switch source {
            case .bitmap(let image, let tint):
                surfaces.append(.init(width: image.width, height: image.height,
                                      upload: .init(image: image, tint: tint)))
            case .atlas(let page):
                surfaces.append(.init(width: Int(page.bounds.width), height: Int(page.bounds.height), renderTarget: true))
                atlases.append((page, id, surfaces.count))
                surfaces.append(.init(width: page.width, height: page.height))
            case .text(let text, let inputs):
                surfaces.append(.init(width: rect.width, height: rect.height))
                try append(text, sources: inputs, aa: .area, target: id, rect: local)
            }
        }

        try emit(scene, ids: ids, aa: aa, target: target, rect: rect, depth: 0)
    }

    private mutating func emit(_ scene: Scene, ids: [Int], aa: Antialiasing,
                               target: Int, rect: PixelRect, depth: Int) throws {
        guard depth < 255 else { throw MVGError.capacityExceeded }
        let local = PixelRect(x: 0, y: 0, width: rect.width, height: rect.height)
        var sources = ids
        var stream = Scene(background: scene.background)
        var mapping = [Int: Int]()
        var inputs = [Int]()
        var previous: Int?
        var pingPong = [Int]()
        func flush(_ destination: Int, into plan: inout RasterPlan) throws {
            let sizes = inputs.map { SIMD2(UInt32(plan.surfaces[$0].width), UInt32(plan.surfaces[$0].height)) }
            // A generated layer already uses the destination pixel grid.
            let aligned = Set(inputs.indices.filter { plan.surfaces[inputs[$0]].upload == nil })
            let encoding = try Encoding(stream, images: sizes, pixelAligned: aligned)
            plan.batches.append(.init(encoding: encoding, background: scene.background, aa: aa, inputs: inputs,
                                      previous: previous, target: destination, rect: destination == target ? rect : local))
            previous = destination
            stream.draws.removeAll(keepingCapacity: true)
            inputs.removeAll(keepingCapacity: true)
            mapping.removeAll(keepingCapacity: true)
        }
        var i = 0
        while i < scene.draws.count {
            try Task.checkCancellation()
            let first = scene.draws[i]
            var end = i + 1
            switch first.operation {
            case .end: throw MVGError.invalidState
            case .clip:
                var depth = 1
                while depth > 0 && end < scene.draws.count {
                    switch scene.draws[end].operation {
                    case .clip: depth += 1
                    case .end: depth -= 1
                    default: break
                    }
                    end += 1
                }
                guard depth == 0 else { throw MVGError.invalidState }
            default: break
            }
            var unit = scene.draws[i..<end]
            var images = Set(unit.compactMap(\.image))
            if images.count > 64 || unit.count > 65536 {
                // Reapplying a fractional clip per batch compounds its edge alpha.
                // Keep the clip in the parent and composite its contents once.
                guard case .clip(.clip, 1) = first.operation else { throw MVGError.capacityExceeded }
                var inner = Scene()
                inner.draws = Array(unit.dropFirst().dropLast())
                let id = surfaces.count
                surfaces.append(.init(width: rect.width, height: rect.height, floating: true))
                try emit(inner, ids: ids, aa: aa, target: id, rect: local, depth: depth + 1)
                var replacement = Scene()
                replacement.draws.append(first)
                replacement.fill(.rect(0, 0, Float(rect.width), Float(rect.height)), with: .image(sources.count))
                replacement.endClip()
                images = [sources.count]
                sources.append(id)
                unit = replacement.draws[...]
            }
            if inputs.count + images.filter({ mapping[$0] == nil }).count > 64 ||
                stream.draws.count + unit.count > 65536 {
                if pingPong.count < 2 {
                    pingPong.append(surfaces.count)
                    surfaces.append(.init(width: rect.width, height: rect.height, floating: true))
                }
                let next = pingPong[0] == previous ? pingPong[1] : pingPong[0]
                try flush(next, into: &self)
            }
            for draw in unit {
                if let id = draw.image {
                    guard sources.indices.contains(id) else { throw MVGError.invalidResource }
                    let slot = mapping[id] ?? inputs.count
                    if slot == inputs.count { mapping[id] = slot; inputs.append(sources[id]) }
                    stream.draws.append(draw.remap(slot))
                } else { stream.draws.append(draw) }
            }
            i = end
        }
        try flush(target, into: &self)
    }
}
