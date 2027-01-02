@_spi(Rendering) import enum GraphicsCore.GaussianKernel
import struct GraphicsCore.Rect2D
import Metal

enum RasterSource: Sendable {
    case bitmap(RasterImage, RGBA?)
    case text(Scene, [RasterSource])
    case atlas(AtlasPage)
    case effect(EffectRaster)
    case pattern(LayerRaster, PixelRect)
}

struct BitmapUpload: Sendable {
    let image: RasterImage
    let tint: RGBA?
    var floatingSRGB = false

    func canCopy(wide: Bool) -> Bool {
        !wide && tint == nil && !image.half && !image.straight && image.space == .sRGB
    }

    func upload(to texture: any MTLTexture) throws {
        let w = image.width, h = image.height
        let floating = texture.pixelFormat == .rgba32Float
        let wide = floating && !floatingSRGB
        let stride = w * (floating ? 16 : 4)
        let area = MTLRegionMake2D(0, 0, w, h)
        if canCopy(wide: floating) {
            image.bytes.withUnsafeBytes {
                texture.replace(region: area, mipmapLevel: 0, withBytes: $0.baseAddress!, bytesPerRow: image.bytesPerRow)
            }
            return
        }
        let conversion = try InputConversion(from: image.space, to: wide ? .linearSRGB : .sRGB)
        let ink = try tint.map { wide ? try InputConversion.linear($0.value) : $0.value }
        let target = UnsafeMutableRawPointer.allocate(byteCount: stride * h, alignment: 16)
        defer { target.deallocate() }
        try image.bytes.withUnsafeBytes { raw in
            for y in 0..<h {
                try Task.checkCancellation()
                for x in 0..<w {
                    var pixel = SIMD4<Float>.zero
                    let offset = y * image.bytesPerRow + x * (image.half ? 8 : 4)
                    for c in 0..<4 {
                        if image.half {
                            let bits = raw.loadUnaligned(fromByteOffset: offset + 2 * c, as: UInt16.self)
                            pixel[c] = Float(Float16(bitPattern: UInt16(littleEndian: bits)))
                        } else { pixel[c] = Float(raw[offset + c]) / 255 }
                    }
                    if let ink {
                        pixel = .init(ink.x, ink.y, ink.z, ink.w * pixel.w)
                    } else if pixel.w > 0 {
                        if !image.straight { for c in 0..<3 { pixel[c] /= pixel.w } }
                        pixel = try conversion.apply(pixel)
                    }
                    for c in 0..<3 { pixel[c] *= pixel.w }
                    if floating {
                        target.storeBytes(of: pixel, toByteOffset: y * stride + 16 * x, as: SIMD4<Float>.self)
                    } else {
                        for c in 0..<4 {
                            let byte = UInt8((min(1, max(0, pixel[c])) * 255).rounded())
                            target.storeBytes(of: byte, toByteOffset: y * stride + 4 * x + c, as: UInt8.self)
                        }
                    }
                }
            }
        }
        texture.replace(region: area, mipmapLevel: 0, withBytes: target, bytesPerRow: stride)
    }
}

struct Surface: Sendable {
    let width, height: Int
    var upload: BitmapUpload?
    var floating = false
    var renderTarget = false
    var halfPrecision = false
    var coverageOnly = false
    var maskIntermediate = false

    var pixelFormat: MTLPixelFormat {
        if coverageOnly { return .r8Unorm }
        if floating { return renderTarget || halfPrecision ? .rgba16Float : .rgba32Float }
        return .rgba8Unorm
    }

    var descriptor: MTLTextureDescriptor {
        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: pixelFormat,
                                                        width: width, height: height, mipmapped: false)
        d.usage = upload == nil ? [.shaderRead, .shaderWrite] : .shaderRead
        if coverageOnly { d.usage = [.shaderRead, .shaderWrite] }
        if renderTarget { d.usage = [.shaderRead, .renderTarget] }
        d.storageMode = .shared
        if maskIntermediate { d.hazardTrackingMode = .tracked }
        return d
    }
}

struct RasterBatch: Sendable {
    let encoding: Encoding
    let background: RGBA
    let aa: CoverageSampling
    let inputs: [Int]
    let previous: Int?
    let target: Int
    let rect: PixelRect
    var gridOffset: SIMD2<Int> = .zero

    func arena(growth: Int, capacityHint: ScratchCapacity = .init(), compactPDF: Bool = false,
               stages: UInt32 = .max, commandWords: Int = 0) throws -> Arena {
        try Arena(encoding, width: rect.width, height: rect.height, background: background,
                  growth: growth, capacityHint: capacityHint, compactPDF: compactPDF, stages: stages, commandWords: commandWords, antialiasing: aa, continuation: previous != nil, x: rect.x, y: rect.y,
                  gridOffset: gridOffset)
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
                     operation: .paint(.image(slot, opacity: opacity, extend: mode)),
                     nearestImage: nearestImage, periodicImage: periodicImage, stableImage: stableImage,
                     fixedImageSampling: fixedImageSampling)
    }
}

/// Device-independent streams. A target of -1 denotes the caller's output.
/// All other indices are local to this plan, never actual GPU resources.
struct RasterPlan: Sendable {
    var effects: [Int: [EffectPass]] = [:]
    private(set) var surfaces = [Surface]()
    private(set) var batches = [RasterBatch]()
    private(set) var atlases = [(page: AtlasPage, target: Int, source: Int)]()
    private(set) var textPass: DirectText?
    private(set) var maskTextureAliases: [Int: Int] = [:]
    // Validate immutable destinations once. Budget and target eligibility
    // still belong to each submission, as do the bound atlas coordinates.
    #if os(macOS)
    private(set) var pdfGrid: PDFGlyphGrid?
    private(set) var monoTileEligible = false
    // Keep the small tile scan bounded. Larger pages use the spatial grid.
    private static func canResolveMono(_ plan: RasterPlan) -> Bool {
        guard let text = plan.textPass, text.paper.value == SIMD4<Float>(repeating: 1),
              plan.atlases.count == 1, let page = plan.atlases.first?.page,
              !page.color, page.bounds == page.bounds.integral,
              plan.output.width <= 512, plan.output.height <= 512,
              page.instances.count <= 128 else { return false }
        return page.instances.allSatisfy {
            $0.tint == SIMD4<Float>(0, 0, 0, 1)
                && $0.destination.x.rounded() == $0.destination.x
                && $0.destination.y.rounded() == $0.destination.y
        }
    }
    #else
    var monoTileEligible: Bool { false }
    #endif
    let output: Surface
    var wide: Bool { output.floating }
    var glyphFormat: MTLPixelFormat {
        textPass != nil ? .bgra8Unorm : (wide ? .rgba16Float : .rgba8Unorm)
    }

    private var remainingStreamBytes: Int

    private mutating func encode(_ scene: Scene, images: [SIMD2<UInt32>], precise: Encoding.PaintPrecision) throws -> Encoding {
        let encoding = try Encoding(scene, images: images, wide: wide,
                                    precision: wide ? .standard : precise, byteLimit: remainingStreamBytes)
        remainingStreamBytes -= encoding.storageBytes
        return encoding
    }

    init(_ page: PagePlan, options: RenderOptions, indexed: Bool?, atlas: GlyphAtlasCache,
         wide: Bool = false, cpuLimit: Int = .max, directText: Bool = false) throws {
        remainingStreamBytes = cpuLimit - MemoryLayout<Self>.stride
        let sample = options.sample
        output = Surface(width: sample.width, height: sample.height, floating: wide)
        // Large samples are subdivided before building any command streams.
        // Count leading partial tiles in the bin limit. A whole-tile band
        // stride preserves the phase on every subsequent strip.
        let phase = (options.gridOffset &+ SIMD2(sample.x, sample.y)) & 15
        let columns = (sample.width + phase.x + 255) / 256
        let rows = 256 / columns
        guard rows > 0 else { throw MVGError.capacityExceeded }
        let step = rows * 256 - (phase.y == 0 ? 0 : 16)
        // Partition output pixels rather than splitting the draw stream: two
        // contours may cancel, and joins and translucent clips must be applied once.
        let chart = options.textRasterization == .pageLocalAtlas && page.chartWeight > 8192
        let across = sample.width >= sample.height
        let extent = max(sample.width, sample.height)
        let parts = min(8, max(2, (page.chartWeight + 32767) / 32768))
        let span = max(256, ((extent + parts - 1) / parts + 15) / 16 * 16)
        let dx = chart && across ? span : sample.width
        let dy = chart && !across ? min(step, span) : step
        let patternFallbackBudget = PatternFallbackBudget()
        for y in stride(from: 0, to: sample.height, by: dy) {
            for x in stride(from: 0, to: sample.width, by: dx) {
                try Task.checkCancellation()
                let part = PixelRect(x: sample.x + x, y: sample.y + y, width: min(dx, sample.width - x),
                                     height: min(dy, sample.height - y))
                var local = RenderOptions(canvas: options.canvas, pageToPixels: options.pageToPixels,
                                          region: part, background: options.background,
                                          antialiasing: options.antialiasing, textRasterization: options.textRasterization,
                                          textAntialiasing: options.textAntialiasing, priority: options.priority)
                local.gridOffset = options.gridOffset
                let replay = PageReplay(options: local, indexed: indexed ?? (part != options.canvas),
                                        wide: wide, atlas: atlas,
                                        patternFallbackBudget: patternFallbackBudget)
                try replay.record(page)
                if directText, !wide, part == sample,
                   let pass = DirectText(replay.scene, sources: replay.textures, width: part.width, height: part.height) {
                    textPass = pass
                    for source in replay.textures {
                        guard case .atlas(let page) = source else { throw MVGError.invalidState }
                        atlases.append((page, -1, surfaces.count))
                        surfaces.append(.init(width: page.width, height: page.height, coverageOnly: !page.color))
                    }
                    #if os(macOS)
                    if options.textRasterization == .pageLocalAtlas {
                        monoTileEligible = Self.canResolveMono(self)
                        if !monoTileEligible { pdfGrid = PDFGlyphGrid(self) }
                    }
                    #endif
                    MVGFrameTrace.current?.directDraws(atlases.count)
                    return
                }
                if options.textRasterization == .pageLocalAtlas && !wide {
                    DirectText.foldPaper(&replay.scene, width: part.width, height: part.height)
                }
                try append(replay.scene, sources: replay.textures, aa: options.antialiasing,
                           target: -1, rect: .init(x: x, y: y, width: part.width, height: part.height))
            }
        }
        try planMaskTextureReuse()
    }

    private mutating func append(_ scene: Scene, sources: [RasterSource], aa: CoverageSampling,
                                 target: Int, rect: PixelRect, preciseInput: Encoding.PaintPrecision = .standard) throws {
        let local = PixelRect(x: 0, y: 0, width: rect.width, height: rect.height)
        var ids = [Int]()
        // Both sides of source-over need unrounded coverage, even for plain
        // fills with no group commands. A nested offset must also preserve the
        // precision requested by its parent surface.
        let preserveCoverage: Bool
        if scene.draws.count == 1, scene.background == .clear,
           case .paint(.image(_, 1, _)) = scene.draws[0].operation {
            preserveCoverage = target >= 0 && surfaces[target].floating
        } else {
            preserveCoverage = true
        }
        for source in sources {
            try Task.checkCancellation()
            let id = surfaces.count
            ids.append(id)
            switch source {
            case .effect(let layer):
                ids[ids.count - 1] = try appendEffect(layer, aa: aa, preserveCoverage: preserveCoverage)
                if layer.pdfSoftMask {
                    for index in id..<surfaces.count where surfaces[index].upload == nil && !surfaces[index].renderTarget {
                        surfaces[index].maskIntermediate = true
                    }
                }
            case .pattern(let tile, let size):
                // A periodic texture is part of the vector input. Do not round
                // its opacity to bytes before a precision-sensitive filter reads it.
                surfaces.append(.init(width: size.width, height: size.height,
                                      floating: wide || preciseInput != .standard))
                try append(tile.scene, sources: tile.inputs, aa: aa == .singleSample ? aa : .area, target: id, rect: size, preciseInput: preciseInput)
            case .bitmap(let image, let tint):
                // Keep the requested working space. Rounding linear map samples
                // through sRGB8 before the filter decodes them shifts coordinates.
                let floatingSRGB = !wide && preciseInput != .standard && image.space == .linearSRGB
                let upload = BitmapUpload(image: image, tint: tint, floatingSRGB: floatingSRGB)
                surfaces.append(.init(width: image.width, height: image.height,
                                      upload: upload, floating: wide || floatingSRGB))
            case .atlas(let page):
                surfaces.append(.init(width: Int(page.bounds.width), height: Int(page.bounds.height), floating: wide, renderTarget: true))
                atlases.append((page, id, surfaces.count))
                surfaces.append(.init(width: page.width, height: page.height, coverageOnly: !page.color))
            case .text(let text, let inputs):
                surfaces.append(.init(width: rect.width, height: rect.height, floating: wide))
                try append(text, sources: inputs, aa: .area, target: id, rect: local)
            }
        }

        try emit(scene, ids: ids, aa: aa, target: target, rect: rect, depth: 0, precise: preciseInput)
    }

    private mutating func emit(_ scene: Scene, ids: [Int], aa: CoverageSampling,
                               target: Int, rect: PixelRect, depth: Int, precise: Encoding.PaintPrecision) throws {
        guard depth < 255 else { throw MVGError.capacityExceeded }
        let local = PixelRect(x: 0, y: 0, width: rect.width, height: rect.height)
        // No texture indices to remap or batches to split. Encoding already
        // checks balanced clips and nesting, so consume the scene directly.
        if ids.isEmpty, scene.draws.count <= 65536 {
            let encoding = try encode(scene, images: [], precise: precise)
            batches.append(.init(encoding: encoding, background: scene.background, aa: aa,
                                 inputs: [], previous: nil, target: target, rect: rect, gridOffset: scene.gridOffset))
            return
        }
        var sources = ids
        var stream = Scene(background: scene.background)
        var mapping = [Int: Int]()
        var inputs = [Int]()
        var previous: Int?
        var pingPong = [Int]()
        func flush(_ destination: Int, into plan: inout RasterPlan) throws {
            let sizes = inputs.map { SIMD2(UInt32(plan.surfaces[$0].width), UInt32(plan.surfaces[$0].height)) }
            let encoding = try plan.encode(stream, images: sizes, precise: precise)
            plan.batches.append(.init(encoding: encoding, background: scene.background, aa: aa, inputs: inputs,
                                      previous: previous, target: destination, rect: destination == target ? rect : local,
                                      gridOffset: scene.gridOffset))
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
                // A normal layer also starts transparent. Keep its opacity on
                // the outer draw so overlapping batches fade as one group.
                switch first.operation {
                case .clip(.clip, 1), .clip(.normal, _): break
                default: throw MVGError.capacityExceeded
                }
                var inner = Scene()
                inner.gridOffset = scene.gridOffset
                inner.draws = Array(unit.dropFirst().dropLast())
                let id = surfaces.count
                surfaces.append(.init(width: rect.width, height: rect.height, floating: true))
                try emit(inner, ids: ids, aa: aa, target: id, rect: local, depth: depth + 1, precise: precise)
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

    private struct MaskTextureShape: Hashable {
        let width, height: Int
        let format: MTLPixelFormat

        init(_ surface: Surface) {
            width = surface.width
            height = surface.height
            format = surface.pixelFormat
        }
    }

    /// Match the GPU's encoding order: effects before each vector batch.
    /// A texture can be overwritten only after the last pass that reads or
    /// writes it. Uploaded images and cached glyph textures have other owners.
    private mutating func planMaskTextureReuse() throws {
        guard surfaces.contains(where: \.maskIntermediate) else { return }
        let glyphSources = Set(atlases.map(\.source))
        var firstWrites = [Int]()
        var first = Array(repeating: -1, count: surfaces.count)
        var last = first
        var pass = 0
        func access(_ index: Int, writing: Bool = false) {
            guard index >= 0, surfaces[index].maskIntermediate, !glyphSources.contains(index) else { return }
            if first[index] == -1 {
                first[index] = pass
                if writing { firstWrites.append(index) }
            }
            last[index] = pass
        }
        for (index, batch) in batches.enumerated() {
            try Task.checkCancellation()
            for effect in effects[index] ?? [] {
                access(effect.input)
                access(effect.other)
                access(effect.target, writing: true)
                pass += 1
            }
            for input in batch.inputs { access(input) }
            if let previous = batch.previous { access(previous) }
            access(batch.target, writing: true)
            pass += 1
        }

        let byLastUse = firstWrites.sorted { last[$0] < last[$1] }
        var available: [MaskTextureShape: [Int]] = [:]
        var next = 0
        for index in firstWrites {
            try Task.checkCancellation()
            while next < byLastUse.count, last[byLastUse[next]] < first[index] {
                let finished = byLastUse[next]
                let owner = maskTextureAliases[finished] ?? finished
                available[MaskTextureShape(surfaces[owner]), default: []].append(owner)
                next += 1
            }
            let shape = MaskTextureShape(surfaces[index])
            if let owner = available[shape]?.popLast() { maskTextureAliases[index] = owner }
        }
    }
}

extension RasterPlan {
    private mutating func appendEffect(_ layer: EffectRaster, aa: CoverageSampling, preserveCoverage: Bool) throws -> Int {
        // Storage precision is independent of the color space. Keep the
        // encoded sRGB values and use the float offset sampler.
        let floatOffset = preserveCoverage && layer.clip == nil && layer.mask == nil &&
            layer.filters.isOffsetChain
        let rect = PixelRect(x: 0, y: 0, width: layer.width, height: layer.height)
        func raster(_ input: LayerRaster, _ plan: inout RasterPlan, precise: Encoding.PaintPrecision = .standard) throws -> Int {
            let id = plan.surfaces.count
            plan.surfaces.append(Surface(width: rect.width, height: rect.height,
                                         floating: plan.wide || floatOffset || precise != .standard))
            try plan.append(input.scene, sources: input.inputs, aa: aa, target: id, rect: rect, preciseInput: precise)
            return id
        }
        // Both negative bias and attenuation expose premature coverage rounding.
        // Charge the floating input without changing the working color space.
        // Walk aliases backwards so unrelated branches keep their original
        // storage. Index -1 is the initial content before primitive zero.
        var preciseInputs = Set<Int>()
        var straightInputs = Set<Int>()
        // Flood colors cover their region continuously. Follow aliases once
        // in recording order, excluding placeholders backed by raster input.
        var floodInputs = Set<Int>()
        for (index, filter) in layer.filters.enumerated() where layer.filterInputs[index] == nil {
            switch filter {
            case .flood: floodInputs.insert(index)
            case .reference(let source) where floodInputs.contains(source): floodInputs.insert(index)
            case .offset(0, 0, _, _) where floodInputs.contains(index - 1): floodInputs.insert(index)
            default: break
            }
        }
        func precision(_ index: Int) -> Encoding.PaintPrecision {
            if straightInputs.contains(index) { return .straightRGB }
            return preciseInputs.contains(index) ? .gradients : .standard
        }
        for index in layer.filters.indices.reversed() where layer.filterInputs[index] == nil {
            // Keep unrounded solids for filters sensitive to straight color.
            // Other precise inputs keep their established packed paint values.
            func requireInput(_ source: Int) {
                preciseInputs.insert(source)
                if straightInputs.contains(index) { straightInputs.insert(source) }
            }
            switch layer.filters[index] {
            case .blend(let saved, _, let linear, let savedIsFront):
                // Even normal source-over can expose tiny uncovered fractions as dark
                // sRGB colors. Rounding either input alpha to 1 erases them.
                let needsColor = linear &&
                    (floodInputs.contains(saved) || floodInputs.contains(index - 1))
                guard needsColor || savedIsFront || preciseInputs.contains(index) else { continue }
                if needsColor {
                    straightInputs.insert(saved)
                    straightInputs.insert(index - 1)
                }
                requireInput(saved)
                requireInput(index - 1)
            case .displace(let pass, _):
                // Map values are coordinates. Even a half-LSB rounding error
                // is magnified by scale before the source is sampled.
                requireInput(pass.map)
                // A reduced source texel can contain fractional coverage.
                // Preserve it until the displacement's four taps are mixed.
                requireInput(pass.source)
            case .componentTransfer(let channels, _):
                // Byte rounding before a lookup can change its interval. Gamma
                // and steep linear ramps also amplify input rounding.
                let sensitive = channels.contains { function in
                    switch function {
                    case .identity: return false
                    case .linear(let slope, _): return abs(slope) > 1
                    case .table, .gamma: return true
                    }
                }
                if sensitive || preciseInputs.contains(index) { requireInput(index - 1) }
            case .matrix(let values, _, _):
                guard values.count == 20 else { throw MVGError.invalidGeometry }
                // The row's absolute coefficient sum bounds amplification of
                // input rounding. The fifth column is a constant bias.
                let amplifies = stride(from: 0, to: 20, by: 5).contains { row in
                    values[row..<(row + 4)].reduce(0.0) { $0 + abs($1) } > 1
                }
                // RGB in the alpha row is read after unpremultiplication.
                // At low coverage even a unit coefficient can amplify byte
                // rounding, since the new alpha need not scale with the input.
                let alphaReadsRGB = values[15...17].contains { $0 != 0 }
                if alphaReadsRGB { straightInputs.insert(index - 1) }
                if amplifies || alphaReadsRGB || preciseInputs.contains(index) {
                    requireInput(index - 1)
                }
            case .morphology(_, _, dilate: true, linear: true) where !wide:
                // Dilation can take RGB from a faint edge and alpha from an
                // opaque neighbor. Rounding the edge to a byte before linear
                // conversion loses color amplified by the final sRGB transfer.
                straightInputs.insert(index - 1)
                requireInput(index - 1)
            // A specular gain above unity amplifies input coverage rounding
            // in the Sobel slopes. Preserve alpha before computing normals.
            case .lighting(let light, _) where light.exponent != nil && light.constant > 1:
                requireInput(index - 1)
            case .gaussian, .morphology, .lighting:
                if preciseInputs.contains(index) { requireInput(index - 1) }
            case .convolve(let info, _) where info.bias < 0 && !info.preserveAlpha:
                requireInput(index - 1)
            case .composite(let pass, _) where pass.operation == .arithmetic:
                // For k1*a*b + k2*a + k3*b + k4, each partial derivative
                // is affine in the other channel. Bound it at 0 and 1.
                let k = pass.coefficients
                let sourceGain = max(abs(k.y), abs(k.x + k.y))
                let backdropGain = max(abs(k.z), abs(k.x + k.z))
                if preciseInputs.contains(index) || sourceGain + backdropGain > 1 {
                    if sourceGain > 0 { requireInput(pass.source) }
                    if backdropGain > 0 { requireInput(pass.backdrop) }
                } else if let input = pass.scaledInput, input.weight < 1 {
                    requireInput(input.index)
                }
            case .composite(let pass, _) where preciseInputs.contains(index):
                // Porter-Duff factors depend on both coverages, even when
                // only the source contributes color (in/out).
                requireInput(pass.source)
                requireInput(pass.backdrop)
            case .reference(let source) where preciseInputs.contains(index):
                requireInput(source)
            // Translating a precise intermediate must not quantize either side.
            case .offset where preciseInputs.contains(index):
                requireInput(index - 1)
            default: break
            }
        }
        var output = try raster(layer.content, &self, precise: precision(-1))
        var results: [Int] = []
        // Compute jobs execute immediately before the next vector batch. Every
        // intermediate is an ordinary budgeted surface retained by MetalWork.
        func step(_ plan: inout RasterPlan, _ values: [Float], other: Int? = nil,
                  preciseOutput: Bool = false,
                  intermediate: Bool = false, turbulence: LayerTurbulence? = nil, scanAxis: Int? = nil,
                  compensatedScan: Bool = false, reusing target: Int? = nil) throws {
            try Task.checkCancellation()
            guard values.allSatisfy(\.isFinite) else { throw MVGError.invalidGeometry }
            let id = target ?? plan.surfaces.count
            if target == nil {
                plan.surfaces.append(Surface(width: rect.width, height: rect.height,
                                             floating: plan.wide || floatOffset || preciseOutput || intermediate || scanAxis != nil,
                                             halfPrecision: intermediate && !preciseOutput && !plan.wide && scanAxis == nil))
            }
            plan.effects[plan.batches.count, default: []].append(
                EffectPass(input: output, other: other ?? output, target: id, values: values,
                           turbulence: turbulence, scanAxis: scanAxis, compensatedScan: compensatedScan))
            output = id
        }
        // The working color space follows the request, not the surface precision.
        func transfer(_ linear: Bool) -> Float { linear == wide ? 0 : (linear ? 1 : -1) }
        func pixelBounds(_ area: Rect2D) -> SIMD4<Float> {
            let minX = (area.origin.x - layer.origin.x) * layer.scale.x
            let minY = (area.origin.y - layer.origin.y) * layer.scale.y
            let maxX = minX + area.size.width * layer.scale.x
            let maxY = minY + area.size.height * layer.scale.y
            return SIMD4(Float(minX), Float(minY), Float(maxX), Float(maxY))
        }
        for (index, filter) in layer.filters.enumerated() {
            if let input = layer.filterInputs[index] {
                output = try raster(input, &self, precise: precision(index))
                results.append(output)
                continue
            }
            switch filter {
            case .reference(let source):
                guard results.indices.contains(source) else { throw MVGError.invalidResource }
                output = results[source]
            case .offset(0, 0, _, _):
                // Named source snapshot. The existing surface stays immutable.
                break
            case .offset(let x, let y, let pixelAligned, _):
                let dx = x * layer.scale.x, dy = y * layer.scale.y
                // A shared source may be floating even when this branch ends here.
                let manual = surfaces[output].floating
                try step(&self, [manual ? 8 : 1, Float(pixelAligned ? dx.rounded() : dx),
                                 Float(pixelAligned ? dy.rounded() : dy)],
                         preciseOutput: preciseInputs.contains(index))
            case .tile(let input, let output):
                let source = (SIMD2(input.origin.x, input.origin.y) - layer.origin) * layer.scale
                let period = SIMD2(input.size.width, input.size.height) * layer.scale
                let box = pixelBounds(output)
                try step(&self, [17, Float(source.x), Float(source.y), Float(period.x), Float(period.y),
                                 box.x, box.y, box.z, box.w])
            case .turbulence(let info, let linear):
                guard info.table.count == 256, info.gradientX.count == 256, info.gradientY.count == 256,
                      (0...9).contains(info.octaves),
                      rect.width * rect.height <= 64_000_000 / max(1, info.octaves)
                else { throw MVGError.capacityExceeded }
                let start = (SIMD2(info.area.origin.x, info.area.origin.y) - info.origin) * info.frequency
                let distance = SIMD2(info.area.size.width, info.area.size.height) * info.frequency
                let box = pixelBounds(info.area)
                var values: [Float] = [
                    -transfer(linear), Float(start.x), Float(start.y), Float(distance.x), Float(distance.y),
                    Float(info.stitchOrigin.x), Float(info.stitchOrigin.y), Float(info.period.x), Float(info.period.y),
                    Float(info.octaves), info.fractal ? 1 : 0, box.x, box.y, box.z, box.w
                ]
                // Keep lattice phase separate from large integer coordinates.
                // Encode the center of pixel zero and the step in signed Q40.
                // A clipped pixel samples the midpoint of its covered interval.
                // Each cut shifts that midpoint by half the removed width, even
                // when both edges fall in the same pixel. Apply each axis alone.
                let increment = info.frequency / layer.scale
                let center = (layer.origin - info.origin) * info.frequency + increment * 0.5
                let lower = (SIMD2(info.area.origin.x, info.area.origin.y) - layer.origin) * layer.scale
                let upper = lower + SIMD2(info.area.size.width, info.area.size.height) * layer.scale
                let nearShift = (lower - lower.rounded(.down)) * increment * 0.5
                let farShift = (upper - upper.rounded(.up)) * increment * 0.5
                // The effect buffer accepts only finite floats. Four 16-bit
                // limbs per coordinate preserve every bit, including the sign.
                values.append(1)
                for value in [center.x, center.y, increment.x, increment.y,
                              nearShift.x, nearShift.y, farShift.x, farShift.y] {
                    let word = Int64(exactly: (value * Double(1 << 40)).rounded())
                    if word == nil { values[15] = 0 }
                    for shift in stride(from: 0, to: 64, by: 16) {
                        values.append(Float(UInt16(truncatingIfNeeded: (word ?? 0) >> shift)))
                    }
                }
                try step(&self, values, preciseOutput: preciseInputs.contains(index), turbulence: info)
            case .convolve(let info, let linear):
                let distance = info.unitLength.map { SIMD2($0.width, $0.height) * layer.scale } ?? .init(1, 1)
                guard distance.x > 0, distance.y > 0, distance.max() <= 1_048_576,
                      info.order.x > 0, info.order.y > 0, info.order.x <= 256, info.order.y <= 256,
                      info.weights.count == info.order.x * info.order.y, info.weights.count <= 256,
                      (0..<info.order.x).contains(info.target.x), (0..<info.order.y).contains(info.target.y)
                else { throw MVGError.capacityExceeded }
                let integral = SIMD2(floor(distance.x), floor(distance.y))
                let fraction = distance - integral
                let fractional = fraction.x != 0 || fraction.y != 0
                let samples = info.weights.count * (fractional ? 4 : 1)
                guard rect.width * rect.height <= 256_000_000 / samples else { throw MVGError.capacityExceeded }
                let direction = transfer(linear)
                if direction != 0 {
                    // Signed kernels can amplify half-float rounding when large
                    // neighboring terms cancel, especially near linear black.
                    let signed = info.weights.contains { $0 < 0 }
                    try step(&self, [11, direction], preciseOutput: signed, intermediate: true)
                }
                let box = info.area.map(pixelBounds) ?? SIMD4<Float>(0, 0, Float(rect.width), Float(rect.height))
                let values: [Float] = [
                    16, -direction, Float(info.order.x), Float(info.order.y), Float(info.target.x), Float(info.target.y),
                    info.preserveAlpha ? 1 : 0, Float(info.edge.rawValue), Float(info.bias),
                    Float(integral.x), Float(integral.y), box.x, box.y, box.z, box.w,
                    Float(fraction.x), Float(fraction.y)
                ]
                try step(&self, values + info.weights.map(Float.init))
            case .lighting(let info, let linear):
                let unitsPerPixel = SIMD2(1.0, 1.0) / layer.scale
                let origin = layer.origin
                let onePixel = SIMD2(1.0, 1.0)
                // Use the pitch of an equal-area square for raster-relative slopes.
                let aspect = (unitsPerPixel.x / unitsPerPixel.y).squareRoot()
                let rasterUnits = SIMD2(aspect, 1 / aspect)
                let units = info.kernel.map { SIMD2($0.width, $0.height) }
                    ?? (info.usesUserSpaceNormalByDefault ? unitsPerPixel : rasterUnits)
                let spacing = info.kernel == nil ? onePixel : units / unitsPerPixel
                let converted = try InputConversion(from: info.color.space, to: linear ? .linearSRGB : .sRGB)
                    .apply(SIMD4<Float>(info.color.channels))
                let box = info.area.map(pixelBounds) ?? SIMD4<Float>(0, 0, Float(rect.width), Float(rect.height))
                let kind: Float
                let position: SIMD3<Double>, direction: SIMD3<Double>
                let spotExponent: Double, cone: Double
                switch info.light {
                case .distant(let vector):
                    (kind, position, direction, spotExponent, cone) = (0, vector, .zero, 0, 0)
                case .point(let point):
                    (kind, position, direction, spotExponent, cone) = (1, point, .zero, 0, 0)
                case .spot(let point, let toward, let exponent, let limit):
                    (kind, position, direction, spotExponent, cone) = (2, point, toward, exponent, limit)
                }
                let params: [Float] = [
                    15, transfer(linear), converted.x, converted.y, converted.z,
                    Float(info.exponent ?? 0), Float(info.constant), Float(info.surfaceScale),
                    kind, Float(position.x), Float(position.y), Float(position.z),
                    Float(direction.x), Float(direction.y), Float(direction.z), Float(spotExponent), Float(cone),
                    Float(origin.x), Float(origin.y), Float(unitsPerPixel.x), Float(unitsPerPixel.y),
                    Float(spacing.x), Float(spacing.y), Float(1 / units.x), Float(1 / units.y),
                    box.x, box.y, box.z, box.w
                ]
                try step(&self, params, preciseOutput: preciseInputs.contains(index))
            case .componentTransfer(let channels, let linear):
                guard channels.count == 4 else { throw MVGError.invalidResource }
                // Four fixed descriptors followed by table data. Keep setBytes below 4 KiB.
                var params = [Float](repeating: 0, count: 18)
                params[0] = 13
                params[1] = transfer(linear)
                for (index, function) in channels.enumerated() {
                    let base = 2 + index * 4
                    switch function {
                    case .identity: break
                    case .linear(let m, let b):
                        params[base] = 1
                        params[base + 1] = m
                        params[base + 2] = b
                    case .gamma(let a, let e, let b):
                        params[base] = 2
                        params[base + 1] = a
                        params[base + 2] = e
                        params[base + 3] = b
                    case .table(let values, let discrete):
                        guard !values.isEmpty, values.count <= 1018 - params.count else {
                            throw MVGError.capacityExceeded
                        }
                        params[base] = discrete ? 4 : 3
                        params[base + 1] = Float(params.count)
                        params[base + 2] = Float(values.count)
                        params.append(contentsOf: values)
                    }
                }
                try step(&self, params, preciseOutput: preciseInputs.contains(index))
            case .matrix(let values, let linear, let clamp):
                guard values.count == 20 else { throw MVGError.invalidGeometry }
                try step(&self, [wide && !clamp ? 7 : 2, transfer(linear)] + values.map(Float.init),
                         preciseOutput: preciseInputs.contains(index))
            case .flood(let area, let color):
                let box = pixelBounds(area)
                let c = wide ? try InputConversion.linear(color) : color
                try step(&self, [10, box.x, box.y, box.z, box.w, c.x, c.y, c.z, c.w],
                         preciseOutput: preciseInputs.contains(index))
            case .composite(let pass, let linear):
                guard results.indices.contains(pass.source), results.indices.contains(pass.backdrop) else {
                    throw MVGError.invalidResource
                }
                let box = pass.area.map(pixelBounds) ?? SIMD4<Float>(0, 0, Float(rect.width), Float(rect.height))
                let k = pass.coefficients
                output = results[pass.source]
                // Scaling premultiplied RGBA preserves straight RGB. A transfer
                // round trip can move exact half-byte ties across the boundary.
                let input = pass.scaledInput
                let preciseOutput = preciseInputs.contains(index)
                let scaleOnly = input.map { preciseOutput || $0.weight < 1 } ?? false
                var values: [Float] = [12, Float(pass.operation.rawValue), scaleOnly ? 0 : transfer(linear),
                    pass.sourceAlpha ? 1 : 0, pass.backdropAlpha ? 1 : 0,
                    k.x, k.y, k.z, k.w, box.x, box.y, box.z, box.w, pass.inputCrop == nil ? 0 : 1]
                if let inputCrop = pass.inputCrop {
                    let prior = pixelBounds(inputCrop)
                    values.append(contentsOf: [prior.x, prior.y, prior.z, prior.w])
                }
                try step(&self, values, other: results[pass.backdrop], preciseOutput: preciseOutput)
            case .displace(let pass, let linear):
                guard results.indices.contains(pass.source), results.indices.contains(pass.map),
                      (0...3).contains(pass.channels.x), (0...3).contains(pass.channels.y) else {
                    throw MVGError.invalidResource
                }
                guard rect.width * rect.height <= 64_000_000 else { throw MVGError.capacityExceeded }
                let distance = pass.scale * layer.scale
                let box = pixelBounds(pass.area)
                output = results[pass.source]
                try step(&self, [21, Float(distance.x), Float(distance.y), Float(pass.channels.x), Float(pass.channels.y),
                                 transfer(linear), pass.sourceAlpha ? 1 : 0, pass.mapAlpha ? 1 : 0,
                                 box.x, box.y, box.z, box.w], other: results[pass.map],
                         preciseOutput: preciseInputs.contains(index))
            case .blend(let i, let blend, let linear, let savedIsFront):
                guard results.indices.contains(i), blend != .clip else { throw MVGError.unsupportedFeature }
                let backdrop = savedIsFront ? output : results[i]
                if savedIsFront { output = results[i] }
                try step(&self, [3, Float(blend.rawValue), transfer(linear)], other: backdrop,
                         preciseOutput: preciseInputs.contains(index))
            case .morphology(let x, let y, let dilate, let linear):
                let radii = [floor(x * layer.scale.x), floor(y * layer.scale.y)]
                let sizes = [rect.width, rect.height]
                guard radii.allSatisfy({ $0.isFinite && $0 >= 0 }) else { throw MVGError.invalidGeometry }
                if !dilate && radii.indices.contains(where: { radii[$0] >= Double((sizes[$0] + 1) / 2) }) {
                    // Every window touches transparent black. Emit a clear surface.
                    try step(&self, [10, 0, 0, 0, 0, 0, 0, 0, 0])
                    break
                }
                let axes = radii.indices.filter { radii[$0] > 0 }
                let direction = transfer(linear)
                // Each extremum can pass an input channel through unchanged.
                // Keep its precision through conversion and both axes.
                let precise = preciseInputs.contains(index)
                // A half-float conversion between axes can round a coverage
                // just across a byte midpoint even on a solid-color stroke.
                let preciseIntermediate = precise || (dilate && direction > 0)
                for axis in axes {
                    let radius = Int(min(radii[axis], Double(sizes[axis] - 1)))
                    guard rect.width * rect.height <= 256_000_000 / (radius * 2 + 1) else {
                        throw MVGError.capacityExceeded
                    }
                    if axis == axes.first, direction != 0 {
                        try step(&self, [11, direction], preciseOutput: preciseIntermediate, intermediate: true)
                    }
                    let last = axis == axes.last
                    try step(&self, [14, Float(axis), Float(radius), dilate ? 1 : 0, last ? -direction : 0],
                             preciseOutput: last ? precise : preciseIntermediate, intermediate: !last)
                }
            case .gaussian(let x, let y, let linear):
                let axes = [x * layer.scale.x, y * layer.scale.y].enumerated().filter { $0.element != 0 }
                let sizes = layer.gaussianReferenceSize ?? .init(rect.width, rect.height)
                let direction = transfer(linear)
                var prefix: Int?
                var residual: Int?
                // The next axis reads the first axis's alpha. Rounding it
                // to half before compositing a shadow can flip the final byte.
                let precise = preciseInputs.contains(index)
                var directIntermediate: Int?
                for (axis, sigma) in axes {
                    guard let kernel = GaussianKernel(sigma: sigma, length: sizes[axis],
                            referencePixels: sizes.x * sizes.y, workPixels: rect.width * rect.height) else {
                        throw MVGError.capacityExceeded
                    }
                    // Convert once per pixel, never once per convolution sample.
                    if axis == axes.first?.offset, direction != 0 {
                        try step(&self, [11, direction], preciseOutput: precise, intermediate: true)
                    }
                    let last = axis == axes.last?.offset
                    let restoreColor = last ? -direction : 0
                    switch kernel {
                    case .direct(let weights):
                        let params: [Float] = [4, Float(axis), Float(weights.count - 1), restoreColor]
                        // The preceding box pass consumed its RGBA32Float
                        // residual. This axis only reads the box output.
                        try step(&self, params + weights, preciseOutput: precise,
                                 intermediate: !last,
                                 reusing: last ? residual : nil)
                        if !last { directIntermediate = output }
                    case .summedBoxes(let boxes):
                        // Each box pass consumes the prefix and optional residual
                        // before the next scan overwrites them. The next axis
                        // reads the separate box output.
                        if wide && layer.stableSampling && residual == nil {
                            residual = surfaces.count
                            surfaces.append(Surface(width: rect.width, height: rect.height, floating: true))
                        }
                        try step(&self, [18, Float(axis)], other: residual, scanAxis: axis,
                                 compensatedScan: residual != nil, reusing: prefix)
                        prefix = output
                        let params: [Float] = [residual == nil ? 19 : 20, Float(axis), Float(boxes.count), restoreColor]
                        // The scan consumed the first axis's RGBA32Float
                        // intermediate. The box pass reads only the prefixes,
                        // and this temporary was never saved as a filter result.
                        try step(&self, params + boxes.flatMap { [Float($0.radius), $0.weight] },
                                 other: residual, preciseOutput: precise,
                                 intermediate: !last,
                                 reusing: residual == nil ? nil : directIntermediate)
                    }
                }
            }
            results.append(output)
        }
        if let clip = layer.clip {
            let id = try raster(clip, &self)
            try step(&self, [5], other: id)
        }
        if let mask = layer.mask {
            let id = try raster(mask, &self)
            let pass: Float = switch layer.mode {
            case .alpha: 5
            case .luminosity: 6
            case .linearLuminosity: wide ? 6 : 9
            case .pdfLuminosity: 22
            }
            try step(&self, [pass], other: id)
        }
        return output
    }
}

extension RasterPlan {
    var storageBytes: Int {
        var bytes = MemoryLayout<Self>.stride + batches.storageBytes + surfaces.storageBytes + atlases.storageBytes
        for batch in batches {
            bytes += batch.encoding.storageBytes + batch.inputs.storageBytes
        }
        bytes += textPass?.scissors.storageBytes ?? 0
        bytes += maskTextureAliases.capacity * MemoryLayout<(Int, Int)>.stride
        for atlas in atlases { bytes += atlas.page.storageBytes }
        for passes in effects.values {
            bytes += passes.storageBytes
            for pass in passes { bytes += pass.values.storageBytes }
        }
        return bytes
    }

    // Uploads run serially. One converted bitmap is live at a time.
    var uploadBytes: Int {
        surfaces.reduce(0) { peak, surface in
            guard let upload = surface.upload, !upload.canCopy(wide: surface.floating) else { return peak }
            return max(peak, surface.width * surface.height * (surface.floating ? 16 : 4))
        }
    }
}
