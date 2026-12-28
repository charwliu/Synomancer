@_spi(Rendering) import enum GraphicsCore.GaussianKernel
import struct GraphicsCore.ResourceTable
import struct GraphicsCore.ImageID
import struct GraphicsCore.Rect2D
import struct GraphicsCore.Affine2D
import struct GraphicsCore.Point2D
import struct GraphicsCore.ColorValue
import struct GraphicsCore.Size2D
import Foundation
import Metal

package struct LayerComposite: Sendable {
    // Values are shared with layer_effect.metal, pass 12.
    package enum Operation: UInt32, Sendable {
        case over = 0, inside = 1, out = 2, atop = 3, xor = 4, arithmetic = 5
    }
    let source, backdrop: Int
    let sourceAlpha, backdropAlpha: Bool
    let area: Rect2D?
    let operation: Operation
    let coefficients: SIMD4<Float>
    let inputCrop: Rect2D?

    // A single attenuated input scales premultiplied color and alpha together.
    var scaledInput: (index: Int, weight: Float)? {
        guard operation == .arithmetic, area == nil, inputCrop == nil,
              coefficients.x == 0, coefficients.w == 0 else { return nil }
        let k2 = coefficients.y, k3 = coefficients.z
        if k3 == 0, k2 > 0, k2 <= 1 { return (source, k2) }
        if k2 == 0, k3 > 0, k3 <= 1 { return (backdrop, k3) }
        return nil
    }

    package init(source: Int, backdrop: Int, sourceAlpha: Bool, backdropAlpha: Bool,
                 area: Rect2D?, operation: Operation, coefficients: SIMD4<Float>, inputCrop: Rect2D? = nil) {
        self.source = source
        self.backdrop = backdrop
        self.sourceAlpha = sourceAlpha
        self.backdropAlpha = backdropAlpha
        self.area = area
        self.operation = operation
        self.coefficients = coefficients
        self.inputCrop = inputCrop
    }
}

package enum LayerChannelFunction: Sendable {
    case identity
    case table([Float], discrete: Bool)
    case linear(Float, Float)
    case gamma(Float, Float, Float)
}

package struct LayerLighting: Sendable {
    package enum Light: Sendable {
        case distant(SIMD3<Double>)
        case point(SIMD3<Double>)
        case spot(position: SIMD3<Double>, direction: SIMD3<Double>, exponent: Double, cone: Double)
    }

    let light: Light
    let color: ColorValue
    let surfaceScale, constant: Double
    let exponent: Double?
    let kernel: Size2D?
    let usesUserSpaceNormalByDefault: Bool
    let area: Rect2D?

    package init(light: Light, color: ColorValue, surfaceScale: Double, constant: Double, exponent: Double?,
                 kernel: Size2D?, usesUserSpaceNormalByDefault: Bool, area: Rect2D?) {
        self.light = light
        self.color = color
        self.surfaceScale = surfaceScale
        self.constant = constant
        self.exponent = exponent
        self.kernel = kernel
        self.usesUserSpaceNormalByDefault = usesUserSpaceNormalByDefault
        self.area = area
    }
}

package struct LayerConvolution: Sendable {
    // Values are shared with layer_effect.metal, pass 16.
    package enum Edge: UInt32, Sendable {
        case duplicate = 0, wrap = 1, none = 2
    }

    let order, target: SIMD2<Int>
    let weights: [Double]
    let bias: Double
    let edge: Edge
    let preserveAlpha: Bool
    let unitLength: Size2D?
    let area: Rect2D?

    package init(order: SIMD2<Int>, target: SIMD2<Int>, weights: [Double], bias: Double, edge: Edge,
                 preserveAlpha: Bool, unitLength: Size2D?, area: Rect2D?) {
        self.order = order
        self.target = target
        self.weights = weights
        self.bias = bias
        self.edge = edge
        self.preserveAlpha = preserveAlpha
        self.unitLength = unitLength
        self.area = area
    }
}

package struct LayerTurbulence: Sendable {
    let table: [UInt32]
    let gradientX, gradientY: [SIMD4<Float>]
    let frequency, origin: SIMD2<Double>
    let stitchOrigin, period: SIMD2<Int32>
    let octaves: Int
    let fractal: Bool
    let area: Rect2D

    package init(table: [UInt32], gradientX: [SIMD4<Float>], gradientY: [SIMD4<Float>],
                 frequency: SIMD2<Double>, origin: SIMD2<Double>, stitchOrigin: SIMD2<Int32>,
                 period: SIMD2<Int32>, octaves: Int, fractal: Bool, area: Rect2D) {
        self.table = table
        self.gradientX = gradientX
        self.gradientY = gradientY
        self.frequency = frequency
        self.origin = origin
        self.stitchOrigin = stitchOrigin
        self.period = period
        self.octaves = octaves
        self.fractal = fractal
        self.area = area
    }
}

package struct LayerDisplacement: Sendable {
    let source, map: Int
    let sourceAlpha, mapAlpha: Bool
    let scale: SIMD2<Double>
    let channels: SIMD2<Int>
    let area: Rect2D

    package init(source: Int, map: Int, sourceAlpha: Bool, mapAlpha: Bool,
                 scale: SIMD2<Double>, channels: SIMD2<Int>, area: Rect2D) {
        self.source = source
        self.map = map
        self.sourceAlpha = sourceAlpha
        self.mapAlpha = mapAlpha
        self.scale = scale
        self.channels = channels
        self.area = area
    }
}

package enum LayerFilter: Sendable {
    case tile(input: Rect2D, output: Rect2D)
    case turbulence(LayerTurbulence, linear: Bool)
    case convolve(LayerConvolution, linear: Bool)
    case displace(LayerDisplacement, linear: Bool)
    case lighting(LayerLighting, linear: Bool)
    case componentTransfer([LayerChannelFunction], linear: Bool)
    case composite(LayerComposite, linear: Bool)
    case reference(Int)
    case morphology(Double, Double, dilate: Bool, linear: Bool)
    case gaussian(Double, Double, linear: Bool)
    case offset(Double, Double, pixelAligned: Bool = false, passthrough: Bool = false)
    case matrix([Double], linear: Bool, clamp: Bool = false)
    case flood(Rect2D, SIMD4<Float>)
    case blend(Int, Blend, linear: Bool, savedIsFront: Bool)

    // Blend modes change color at a sample, not the positions of the samples.
    fileprivate var combinesInputsPointwise: Bool {
        switch self {
        case .blend: return true
        case .composite(let pass, _):
            guard pass.area == nil, pass.inputCrop == nil else { return false }
            guard pass.operation == .arithmetic else { return true }
            // A constant term can paint outside both inputs. Single-input
            // attenuation is handled separately by scaledInput.
            let k = pass.coefficients
            return k.w == 0 && (k.x != 0 || (k.y != 0 && k.z != 0))
        default: return false
        }
    }
}

extension Collection where Element == LayerFilter {
    fileprivate var usesPageInputPrecision: Bool {
        guard !isEmpty else { return false }
        if isOffsetChain {
            return contains {
                guard case .offset(let dx, let dy, _, let passthrough) = $0 else { return false }
                return passthrough || dx != 0 || dy != 0
            }
        }
        return allSatisfy {
            switch $0 {
            case .matrix, .componentTransfer, .reference: return true
            // Min/max selects existing sample values. A coarse source edge
            // can propagate to an entire row or column of the output.
            case .morphology: return true
            // Convolution weights the same source samples. Keep their edge coverage
            // independent of the convolution radius and offscreen padding.
            case .gaussian, .convolve: return true
            // Flood and turbulence generate pixels without sampling the source.
            // Later primitives can still read SourceGraphic alongside their result.
            case .flood, .turbulence: return true
            // Displacement resamples the source. Its sampling border must
            // not change the curve coverage of the pixels it reads.
            case .displace: return true
            // Lighting differentiates source alpha, amplifying edge errors.
            case .lighting: return true
            // Tiling repeats the input edge coverage across the output.
            case .tile: return true
            case .composite(let pass, _):
                // A primitive subregion is encoded as a cropped identity copy.
                // Retain source precision without bypassing the crop itself.
                if pass.operation == .arithmetic, pass.area != nil, pass.source == pass.backdrop,
                   !pass.sourceAlpha, pass.coefficients == SIMD4<Float>(0, 1, 0, 0) { return true }
                return pass.scaledInput != nil || $0.combinesInputsPointwise
            case .offset(let dx, let dy, _, let passthrough): return passthrough || dx != 0 || dy != 0
            case .blend: return true
            }
        }
    }

    var isOffsetChain: Bool {
        !isEmpty && allSatisfy {
            switch $0 {
            case .offset, .reference: return true
            default: return false
            }
        }
    }
}

package struct LayerInputClips: Sendable {
    let source: Rect2D?
    let inputs: [Int: Rect2D]

    package init(source: Rect2D?, inputs: [Int: Rect2D]) {
        self.source = source
        self.inputs = inputs
    }
}

struct EffectLayer: Sendable {
    let content: DisplayList
    let filters: [LayerFilter]
    let clip, mask: DisplayList?
    var inputs: [Int: DisplayList] = [:]
    var inputClips: LayerInputClips?
    var outputIsCropped = false
    var blend: Blend = .normal
    let mode: MaskMode
    let opacity: Float
    let placement: Affine2D

    var lists: [DisplayList] { [content, clip, mask].compactMap { $0 } + inputs.sorted { $0.key < $1.key }.map(\.value) }

    func samplingBorder(width: Double, height: Double, scale: SIMD2<Double>)
        -> (padding: SIMD2<Double>, referenceSize: SIMD2<Int>?, usesSummedBoxes: Bool, twoAxisWithBoxes: Bool)? {
        if filters.isEmpty { return (.init(repeating: 1), nil, false, false) }
        guard let w = Int(exactly: width), let h = Int(exactly: height) else { return nil }
        let (pixels, overflow) = w.multipliedReportingOverflow(by: h)
        guard !overflow else { return nil }
        // One texel for the final image interpolation. Add the reach of every
        // spatial pass so reads from intermediate results also stay in bounds.
        var border = SIMD2<Double>(repeating: 1)
        var usesSummedBoxes = false
        var twoAxisWithBoxes = false
        for (slot, filter) in filters.enumerated() where inputs[slot] == nil {
            switch filter {
            case .offset(let x, let y, let aligned, _):
                let dx = x * scale.x, dy = y * scale.y
                border += .init(aligned ? abs(dx.rounded()) : ceil(abs(dx)),
                                aligned ? abs(dy.rounded()) : ceil(abs(dy)))
            case .displace(let pass, _):
                // The map is read at the output pixel. The source can move
                // by half the scale in either direction, plus interpolation.
                let reach = pass.scale * scale * 0.5
                border += .init(ceil(abs(reach.x)), ceil(abs(reach.y)))
            case .gaussian(let x, let y, _):
                let sigma = SIMD2(x, y) * scale
                for axis in 0..<2 where sigma[axis] != 0 {
                    guard let kernel = GaussianKernel(sigma: sigma[axis], length: axis == 0 ? w : h,
                                                      referencePixels: pixels, workPixels: nil) else { return nil }
                    switch kernel {
                    case .direct(let weights): border[axis] += Double(weights.count - 1)
                    case .summedBoxes(let boxes):
                        border[axis] += Double(boxes.map(\.radius).max() ?? 0)
                        usesSummedBoxes = true
                        twoAxisWithBoxes = twoAxisWithBoxes || (sigma.x != 0 && sigma.y != 0)
                    }
                }
            case .reference, .matrix, .flood, .componentTransfer, .composite, .blend:
                break
            default:
                return nil
            }
        }
        return border.x.isFinite && border.y.isFinite ? (border, .init(w, h), usesSummedBoxes, twoAxisWithBoxes) : nil
    }
}

struct LayerRaster: Sendable {
    let scene: Scene
    let inputs: [RasterSource]
}

struct EffectRaster: Sendable {
    let content: LayerRaster
    let clip, mask: LayerRaster?
    let mode: MaskMode
    let filters: [LayerFilter]
    var filterInputs: [Int: LayerRaster] = [:]
    let width, height: Int
    let scale: SIMD2<Double>
    var origin: SIMD2<Double> = .zero
    var gaussianReferenceSize: SIMD2<Int>?
    var stableSampling = false
}

/// An affine map on the uncropped texel grid, with an integer change of
/// origin for the current target and source. The shader evaluates it before
/// rounding the fractional sample weights.
struct FixedImageSampling: Sendable {
    // Keep the same scale as fixed_image_sample in fine.metal.
    private static let unit: UInt64 = 1 << 40
    let x, y, origin: SIMD2<UInt64>

    init?(map: Affine2D, anchor: Point2D, sample: Point2D, canvas: Rect2D) {
        func fixed(_ value: Double) -> UInt64? {
            Int64(exactly: (value * Double(Self.unit)).rounded()).map(UInt64.init(bitPattern:))
        }
        let center = map.mapPoint(.init(anchor.x + 0.5, anchor.y + 0.5))
        let extent = canvas.applying(map)
        // Leave a bit of headroom for multiplication and the half-texel shift.
        let coordinateLimit = Double(1 << 22)
        guard [extent.minX - sample.x, extent.maxX - sample.x,
               extent.minY - sample.y, extent.maxY - sample.y].allSatisfy({ abs($0) < coordinateLimit }),
              let ax = Int64(exactly: anchor.x), let ay = Int64(exactly: anchor.y),
              let sx = Int64(exactly: sample.x), let sy = Int64(exactly: sample.y),
              let a = fixed(map.a), let b = fixed(map.b), let c = fixed(map.c), let d = fixed(map.d),
              let ox = fixed(center.x), let oy = fixed(center.y) else { return nil }
        x = .init(a, b)
        y = .init(c, d)
        // Integer rebasing makes the two texture origins cancel exactly.
        // The shader uses the same wrapping arithmetic before the signed clamp.
        let dx = UInt64(bitPattern: ax), dy = UInt64(bitPattern: ay)
        origin = .init(ox &- a &* dx &- c &* dy &- UInt64(bitPattern: sx) &* Self.unit,
                       oy &- b &* dx &- d &* dy &- UInt64(bitPattern: sy) &* Self.unit)
    }
}

extension PageReplay {
    func composite(_ layer: EffectLayer, in plan: PagePlan, transform: Affine2D, visible: Rect2D) throws {
        let placement = try transform.compose(layer.placement).checked()
        let region = layer.content.bounds
        let deviceBounds = region.applying(placement)
        let aligned = deviceBounds.integral
        guard layer.opacity > 0, aligned.intersects(visible) else { return }
        // Work in the layer's axes so filters rotate with the content.
        var box = region
        var pixels: Size2D?
        let axisAligned = placement.b == 0 && placement.c == 0
        if axisAligned {
            box = try aligned.applying(placement.inverted())
            // Keep the integer device extent. Rounding again after the inverse can add a pixel.
            if !layer.filters.isEmpty || layer.clip != nil || layer.mask != nil { pixels = aligned.size }
        }
        let w = pixels?.width ?? ceil(box.width * hypot(placement.a, placement.b))
        let h = pixels?.height ?? ceil(box.height * hypot(placement.c, placement.d))
        guard w >= 1, h >= 1, w.isFinite, h.isFinite else { throw MVGError.capacityExceeded }
        let sx = w / box.width, sy = h / box.height
        var toPixels = Affine2D(scaleX: sx, y: sy).translatedBy(x: -box.minX, y: -box.minY)
        let referenceGrid = toPixels
        var sample = Rect2D(x: 0, y: 0, width: w, height: h)
        var referenceSize: SIMD2<Int>?
        func fitsSurface(_ rect: Rect2D) -> Bool {
            (1...16384).contains(rect.width) && (1...16384).contains(rect.height)
                && ceil(rect.width / 256) * ceil(rect.height / 256) <= 256
        }
        // Map the visible rectangle back onto the original texel grid. Keep
        // the inverse corners enclosed, along with all finite filter reads.
        let localMask = layer.mask != nil && (layer.filters.isEmpty || !axisAligned)
        let oversizedFilter = !layer.filters.isEmpty && !fitsSurface(sample)
        let border = localMask || oversizedFilter
            ? layer.samplingBorder(width: w, height: h, scale: .init(sx, sy)) : nil
        let stableSampling = border?.usesSummedBoxes == true && localMask && !axisAligned
        let sharedSamplingGrid = wide && stableSampling && border?.twoAxisWithBoxes == true
        if let border, !visible.contains(aligned) {
            let deviceToPixels = try toPixels.compose(placement.inverted()).checked()
            var region = visible.applying(deviceToPixels).integral.insetBy(dx: -border.padding.x, dy: -border.padding.y)
            if sharedSamplingGrid {
                // Anchor the analytic raster tiles to the original texel grid.
                // A partial final tile needs no extra texels beyond the read region.
                let tile = 16.0
                let x = floor(region.minX / tile) * tile, y = floor(region.minY / tile) * tile
                let anchored = Rect2D(x: x, y: y, width: region.maxX - x, height: region.maxY - y)
                if fitsSurface(sample.intersection(anchored)) { region = anchored }
            }
            sample = sample.intersection(region)
            guard !sample.isEmpty else { return }
            toPixels = try Affine2D(translationX: -sample.minX, y: -sample.minY).compose(toPixels).checked()
            referenceSize = border.referenceSize
        }
        guard fitsSurface(sample) else { throw MVGError.capacityExceeded }
        let size = PixelRect(x: 0, y: 0, width: Int(sample.width), height: Int(sample.height))
        let local = RenderOptions(canvas: size, pageToPixels: toPixels, region: size,
                                  antialiasing: options.antialiasing, textRasterization: options.textRasterization,
                                  textAntialiasing: options.textAntialiasing)
        // Select the source raster precision independently of the sampling border.
        // A leading feImage can leave a zero-offset placeholder, so keep the
        // distinction between replacement inputs and source aliases.
        // Output clipping happens after filtering. It must not reduce the
        // precision of the source or the named inputs sampled by the filter.
        let unmasked = layer.mask == nil
        func raster(_ list: DisplayList, crop: Rect2D?, isCoverage: Bool = false,
                    pagePrecision: Bool = false) throws -> LayerRaster {
            guard let child = plan.children[list.id] else { throw MVGError.invalidResource }
            let replay = PageReplay(options: local, wide: wide, atlas: atlasCache,
                                    patternFallbackBudget: patternFallbackBudget)
            replay.isCoverageInput = isCoverage
            replay.usesPageFillPrecision = pagePrecision
            if let crop, crop != list.bounds {
                let path = try RecordedPath(crop.mvgPath).vectorPath(toPixels, canvas: replay.canvas)
                replay.scene.beginClip(path)
                try replay.record(child, clipToBounds: false)
                replay.scene.endClip()
            } else {
                try replay.record(child, clipToBounds: crop != nil)
            }
            return LayerRaster(scene: replay.scene, inputs: replay.textures)
        }
        // A replacement installs a surface, not a zero-offset filter.
        // Skip later placeholders without renumbering saved operands.
        let operationsAfter = { (slot: Int) in
            layer.filters.indices.dropFirst(slot + 1).lazy
                .filter { layer.inputs[$0] == nil }
                .map { layer.filters[$0] }
        }
        // Displacement, blending and compositing can read retained content before
        // a later offset or tile consumes the combined result.
        let preciseContent: Bool
        if unmasked, let slot = layer.inputs.keys.min(), layer.filters.indices.contains(slot) {
            let remaining = operationsAfter(slot)
            let finalPair = layer.inputs.count == 1 && remaining.last?.combinesInputsPointwise == true
            let readsContent = finalPair || remaining.contains {
                switch $0 {
                // A blend reads its saved operand by index. The current
                // operand can also be restored by a preceding reference.
                case .blend(let saved, _, _, _), .reference(let saved):
                    return saved < slot
                case .displace(let pass, _):
                    return pass.source < slot || pass.map < slot
                case .composite(let pass, _) where $0.combinesInputsPointwise:
                    return pass.source < slot || pass.backdrop < slot
                default: return false
                }
            }
            preciseContent = readsContent && layer.filters.prefix(slot).usesPageInputPrecision
                && remaining.usesPageInputPrecision
        } else {
            preciseContent = unmasked && layer.inputs.isEmpty && layer.filters.usesPageInputPrecision
        }
        let content = try raster(layer.content, crop: layer.inputClips == nil ? region : layer.inputClips?.source,
                                 pagePrecision: preciseContent)
        let clip = try layer.clip.map { try raster($0, crop: $0.bounds, isCoverage: true) }
        let mask = try layer.mask.map { try raster($0, crop: $0.bounds, isCoverage: true) }
        var inputs: [Int: LayerRaster] = [:]
        for (slot, list) in layer.inputs {
            guard layer.filters.indices.contains(slot) else { throw MVGError.invalidResource }
            // The input slot replaces its placeholder. Only subsequent steps act on this surface.
            let precise = unmasked && operationsAfter(slot).usesPageInputPrecision
            inputs[slot] = try raster(list, crop: layer.inputClips == nil ? region : layer.inputClips?.inputs[slot],
                                      pagePrecision: precise)
        }
        var fixedImageSampling: FixedImageSampling?
        if sharedSamplingGrid {
            let deviceOrigin = placement.mapPoint(box.origin)
            let anchor = Point2D(floor(deviceOrigin.x), floor(deviceOrigin.y))
            let map = try referenceGrid.compose(placement.inverted()).checked()
            fixedImageSampling = FixedImageSampling(map: map, anchor: anchor, sample: sample.origin, canvas: canvas)
        }
        let source = EffectRaster(content: content, clip: clip, mask: mask, mode: layer.mode, filters: layer.filters,
                                  filterInputs: inputs, width: size.width, height: size.height,
                                  scale: .init(sx, sy),
                                  origin: .init(box.minX + sample.minX / sx, box.minY + sample.minY / sy),
                                  gaussianReferenceSize: referenceSize, stableSampling: stableSampling)
        let mapping = try placement.compose(toPixels.inverted()).checked()
        if !layer.outputIsCropped {
            scene.beginClip(try RecordedPath(region.mvgPath).vectorPath(placement, canvas: canvas))
        } else if layer.blend != .normal {
            // Isolate the blend without antialiasing the already-cropped pixels again.
            let bounds = box.applying(placement).integral.intersection(canvas)
            scene.beginClip(.rect(Float(bounds.minX), Float(bounds.minY), Float(bounds.width), Float(bounds.height)),
                            blend: layer.blend)
        }
        scene.draws.append(.init(path: .rect(0, 0, Float(size.width), Float(size.height)),
            transform: Transform(Float(mapping.a), Float(mapping.b), Float(mapping.c), Float(mapping.d),
                                 Float(mapping.tx), Float(mapping.ty)),
            rule: .nonZero, stroke: nil, operation: .paint(.image(textures.count, opacity: layer.opacity)),
            stableImage: stableSampling, fixedImageSampling: fixedImageSampling))
        if !layer.outputIsCropped || layer.blend != .normal { scene.endClip() }
        textures.append(.effect(source))
    }
}

struct EffectPass: Sendable {
    let input, other, target: Int
    let values: [Float]
    var turbulence: LayerTurbulence?
    var scanAxis: Int?
    var compensatedScan = false

    func encode(_ command: any MTLCommandBuffer, _ textures: [any MTLTexture],
                _ pipelines: inout Pipelines) throws {
        let kernel: String
        if compensatedScan { kernel = "compensated_prefix" }
        else if turbulence != nil { kernel = "turbulence_effect" }
        else { kernel = "layer_effect" }
        let state = try pipelines.state(for: kernel)
        guard let encoder = command.makeComputeCommandEncoder() else { throw MVGError.gpuFailure }
        defer { encoder.endEncoding() }
        encoder.setComputePipelineState(state)
        if let turbulence {
            encoder.setTexture(textures[target], index: 0)
            // Each gradient buffer fits Metal's 4 KiB inline binding limit.
            turbulence.table.withUnsafeBytes { encoder.setBytes($0.baseAddress!, length: $0.count, index: 1) }
            turbulence.gradientX.withUnsafeBytes { encoder.setBytes($0.baseAddress!, length: $0.count, index: 2) }
            turbulence.gradientY.withUnsafeBytes { encoder.setBytes($0.baseAddress!, length: $0.count, index: 3) }
        } else {
            encoder.setTexture(textures[input], index: 0)
            encoder.setTexture(textures[other], index: 1)
            encoder.setTexture(textures[target], index: 2)
        }
        values.withUnsafeBytes { encoder.setBytes($0.baseAddress!, length: $0.count, index: 0) }
        let target = textures[target]
        if let scanAxis {
            let lines = scanAxis == 0 ? target.height : target.width
            encoder.dispatchThreads(.init(width: lines, height: 1, depth: 1),
                                    threadsPerThreadgroup: .init(width: state.threadExecutionWidth, height: 1, depth: 1))
        } else {
            encoder.dispatchThreads(.init(width: target.width, height: target.height, depth: 1),
                                    threadsPerThreadgroup: .init(width: 8, height: 8, depth: 1))
        }
    }
}

/// Indices refer to the original stream until all pattern texels are resolved.
struct ImageMaskGroup {
    let mask: MVGMask
    let frame: Rect2D
    let transform: Affine2D
    let bounds: Rect2D
    var end = -1
}

extension Recording {
    static func seal(_ commands: [Command], masks: [Int: ImageMaskGroup], resources: ResourceTable,
                     images: [ImageID: RasterImage], depth: Int) throws -> Recording {
        guard !masks.isEmpty else {
            return Recording(commands: commands, resources: resources, images: images, depth: depth)
        }
        // Commands already include the layer CTM. Rasterize both inputs in page
        // space, and keep the outer clip, blend and opacity around the result.
        func lower(_ range: Range<Int>, level: Int) throws -> Recording {
            guard level <= 64 else { throw MVGError.capacityExceeded }
            var result = [Command]()
            var ranges = [Range<Int>]()
            var index = range.lowerBound
            var height = 1
            while index < range.upperBound {
                try Task.checkCancellation()
                let command = commands[index]
                result.append(command)
                ranges.append(index..<(index + 1))
                if let group = masks[index] {
                    guard group.end > index, group.end < range.upperBound else { throw MVGError.invalidState }
                    let body = try lower(index + 1..<group.end, level: level + 1)
                    let mask = Recording(commands: [.image(group.mask.image, group.frame,
                        GraphicsState(transform: group.transform))], resources: resources, images: images, depth: 1)
                    func list(_ recording: Recording) -> DisplayList {
                        DisplayList(id: UUID(), bounds: group.bounds, resources: resources,
                                    commandCount: recording.commands.count, storage: recording)
                    }
                    let mode: MaskMode = switch group.mask {
                    case .alpha: .alpha
                    case .luminance: .luminosity
                    }
                    ranges.append((index + 1)..<group.end)
                    result.append(.effect(EffectLayer(content: list(body), filters: [], clip: nil,
                        mask: list(mask), mode: mode, opacity: 1, placement: .identity)))
                    height = max(height, body.depth + 1)
                    index = group.end
                } else {
                    switch command {
                    case .child(let child, _, _, _):
                        height = max(height, try child.recordingDepth + 1)
                    case .effect(let layer):
                        for child in layer.lists { height = max(height, try child.recordingDepth + 1) }
                    case .pattern(let pattern):
                        height = max(height, try pattern.tile.recordingDepth + 1)
                    default: break
                    }
                    index += 1
                }
            }
            guard height <= 64 else { throw MVGError.capacityExceeded }
            return Recording(commands: result, resources: resources, images: images, depth: height, sourceRanges: ranges)
        }
        return try lower(commands.indices, level: 1)
    }
}

private extension DisplayList {
    var recordingDepth: Int {
        get throws {
            guard let recording = storage as? Recording else { throw MVGError.invalidResource }
            return recording.depth
        }
    }
}
