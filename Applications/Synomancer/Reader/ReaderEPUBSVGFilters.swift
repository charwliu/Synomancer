import Accelerate
import CoreGraphics
import CoreText
import Foundation
import simd

/// Filter chains use the element's own coordinates, before its clip, mask and opacity.
final class ReaderEPUBSVGFilters {
    typealias Element = ReaderEPUBChapter.Element

    private enum Units: String {
        case userSpaceOnUse, objectBoundingBox
    }

    fileprivate enum Input {
        case graphic, alpha, result(Int)
    }

    struct ImageReference {
        let href: String
        let origin: ReaderEPUBSVGResources.Scope
        let aspectRatio: String?
    }

    enum ImageArtwork {
        case resource(ReaderEPUBReference, CGRect)
        case fragment([ReaderEPUBFixedPage.Layer], CTFramesetter)

        func draw(in context: CGContext, scale: CGFloat, budget: Int, drawImage: ReaderEPUBFixedPage.DrawImage?) {
            switch self {
            case let .resource(reference, frame):
                drawImage?(reference, frame, context, max(frame.width, frame.height) * scale, true, .auto)
            case let .fragment(layers, setter):
                ReaderEPUBFixedPage.drawLayers(layers, in: context, scale: scale, maskPixels: budget,
                    drawText: { _, range, rect, mode, canvas in
                        ReaderEPUBFixedPage.drawTextFrame(range, in: rect, mode: mode, using: setter, context: canvas)
                    }, drawImage: drawImage)
            }
        }
    }

    typealias LoadImage = (ImageReference, CGRect, CGSize, CGAffineTransform) throws -> ImageArtwork?

    fileprivate enum Operation {
        case passthrough
        case blur(CGSize)
        case gaussianBlur(CGSize, RasterEdge)
        case convolution(Convolution)
        case lighting(Lighting)
        case morphology(radius: CGSize, dilates: Bool)
        case displacement(scale: CGSize, horizontal: Channel, vertical: Channel)
        case offset(CGSize)
        case flood(CGColor)
        case image(ImageReference?)
        case turbulence(Noise)
        case tile
        case composite(CGBlendMode)
        case arithmetic(SIMD4<Float>)
        case colorMatrix(simd_float4x4, bias: SIMD4<Float>)
        case transfer([Transfer])
        case merge
        case shadow(offset: CGSize, deviation: CGSize, color: CGColor)

        var pixelWork: Int {
            switch self {
            case .turbulence(let noise): return max(1, noise.octaves)
            case .gaussianBlur: return 8
            case .convolution(let kernel): return max(1, kernel.taps.count * (kernel.spacing == nil ? 1 : 4))
            case .lighting(let light): return light.spacing == nil ? 12 : 36
            case .image: return 2
            default: return 1
            }
        }
    }

    fileprivate enum RasterEdge: String {
        case duplicate, wrap, none
    }

    fileprivate struct Convolution {
        struct Tap {
            let column: Int
            let row: Int
            let weight: Float
        }

        struct Sample {
            let lower: Int
            let upper: Int
            let fraction: Float

            init(_ position: CGFloat, within range: Range<Int>, edge: RasterEdge) {
                let start = CGFloat(range.lowerBound)
                let end = CGFloat(range.upperBound)
                let local: CGFloat
                switch edge {
                case .duplicate:
                    local = min(end - 1, max(start, position))
                case .wrap:
                    let offset = (position - start).truncatingRemainder(dividingBy: end - start)
                    let wrapped = offset < 0 ? offset + (end - start) : offset
                    local = min(end.nextDown, start + wrapped)
                case .none:
                    local = min(end, max(start - 1, position))
                }
                let index = Int(floor(local))
                let next = index + 1
                lower = range.contains(index) ? index : (edge == .wrap ? range.lowerBound : -1)
                upper = range.contains(next) ? next : (edge == .wrap ? range.lowerBound : -1)
                fraction = Float(local - CGFloat(index))
            }
        }

        let columns: Int
        let rows: Int
        let targetX: Int
        let targetY: Int
        let taps: [Tap]
        let bias: Float
        let edge: RasterEdge
        let preserveAlpha: Bool
        var spacing: CGSize?
    }

    fileprivate struct Lighting {
        enum Source {
            case distant(SIMD3<Double>)
            case point(SIMD3<Double>)
            case spot(position: SIMD3<Double>, axis: SIMD3<Double>, exponent: Double, cutoff: Double)

            func ray(at position: SIMD3<Double>) -> (direction: SIMD3<Double>, strength: Double) {
                switch self {
                case .distant(let direction):
                    return (direction, 1)
                case .point(let light):
                    return (Lighting.normalized(light - position), 1)
                case let .spot(light, axis, exponent, cutoff):
                    let direction = Lighting.normalized(light - position)
                    let alignment = min(1, simd_dot(-direction, axis))
                    let strength = alignment > 0 && alignment >= cutoff ? pow(alignment, exponent) : 0
                    return (direction, strength)
                }
            }
        }

        let source: Source
        let color: CGColor
        let surfaceScale: Double
        let constant: Double
        let specularExponent: Double?
        let spacing: CGSize?
        var objectBounds: CGRect?

        static func normalized(_ vector: SIMD3<Double>) -> SIMD3<Double> {
            let length = simd_length(vector)
            return length > 0 && length.isFinite ? vector / length : .zero
        }
    }

    fileprivate struct Noise {
        struct AxisSample {
            let lower: Int
            let upper: Int
            let fraction: Float

            var blend: Float { fraction * fraction * (3 - 2 * fraction) }
        }

        private static let latticeSize = 256
        private static let randomModulus = Int64(2_147_483_647)
        private let permutation: [Int]
        private let gradients: [(x: SIMD4<Float>, y: SIMD4<Float>)]
        let octaves: Int
        let fractal: Bool
        let stitches: Bool
        var frequency: CGSize
        var origin = CGPoint.zero

        init(frequency: CGSize, seed: Int64, octaves: Int, fractal: Bool, stitches: Bool) {
            self.frequency = frequency
            // Beyond 12 octaves the remaining amplitude is below one step of the raster's 8-bit channels.
            self.octaves = min(12, octaves)
            self.fractal = fractal
            self.stitches = stitches
            let upper = Self.randomModulus - 1
            var state = seed <= 0 ? 1 - (seed % upper) : min(seed, upper)
            func nextRandom() -> Int64 {
                state = (state * 16_807) % Self.randomModulus
                return state
            }
            let range = Int64(2 * Self.latticeSize)
            var vectors = [(x: SIMD4<Float>, y: SIMD4<Float>)](
                repeating: (.zero, .zero), count: Self.latticeSize
            )
            // The sequence advances through all red gradients, then green, blue and alpha.
            for channel in 0..<4 {
                for index in vectors.indices {
                    var direction: SIMD2<Float>
                    var squaredLength: Float
                    repeat {
                        let x = Float(nextRandom() % range) / Float(Self.latticeSize) - 1
                        let y = Float(nextRandom() % range) / Float(Self.latticeSize) - 1
                        direction = SIMD2(x, y)
                        squaredLength = simd_length_squared(direction)
                    } while squaredLength <= 0 || squaredLength > 1
                    direction /= sqrt(squaredLength)
                    vectors[index].x[channel] = direction.x
                    vectors[index].y[channel] = direction.y
                }
            }
            var order = Array(vectors.indices)
            for index in order.indices.reversed() where index > 0 {
                order.swapAt(index, Int(nextRandom() % Int64(Self.latticeSize)))
            }
            permutation = order
            gradients = vectors
        }

        func samples(count: Int, first: CGFloat, spacing: CGFloat, start: CGFloat, size: CGFloat,
                     frequency: CGFloat) -> [[AxisSample]] {
            let cycles = frequency * size
            let lowCycles = floor(cycles)
            let highCycles = ceil(cycles)
            let period: CGFloat
            if stitches, cycles.isFinite, cycles > 0, size > 0 {
                period = lowCycles > 0 && cycles / lowCycles < highCycles / cycles ? lowCycles : highCycles
            } else {
                period = 0
            }
            let base = period > 0 ? period / size : frequency
            return (0..<octaves).map { octave in
                let multiplier = CGFloat(1 << octave)
                let density = base * multiplier
                let repeatLength = period * multiplier
                let endOfTile = floor(start * density + repeatLength)
                func index(_ coordinate: CGFloat) -> Int {
                    let wrapped = repeatLength > 0 && coordinate >= endOfTile ? coordinate - repeatLength : coordinate
                    let residue = wrapped.truncatingRemainder(dividingBy: CGFloat(Self.latticeSize))
                    guard residue.isFinite else { return 0 }
                    return Int(residue) & (Self.latticeSize - 1)
                }
                return (0..<count).map { offset in
                    let position = (first + CGFloat(offset) * spacing) * density
                    guard position.isFinite else { return AxisSample(lower: 0, upper: 0, fraction: 0) }
                    let lower = floor(position)
                    return AxisSample(lower: index(lower), upper: index(lower + 1), fraction: Float(position - lower))
                }
            }
        }

        func pixel(horizontal: [[AxisSample]], vertical: [[AxisSample]], x: Int, y: Int) -> SIMD4<Float> {
            var sum = SIMD4<Float>.zero
            var amplitude: Float = 1
            for octave in 0..<octaves {
                let x = horizontal[octave][x], y = vertical[octave][y]
                let left = permutation[x.lower], right = permutation[x.upper]
                let mask = Self.latticeSize - 1
                let topLeft = gradients[permutation[(left + y.lower) & mask]]
                let topRight = gradients[permutation[(right + y.lower) & mask]]
                let bottomLeft = gradients[permutation[(left + y.upper) & mask]]
                let bottomRight = gradients[permutation[(right + y.upper) & mask]]
                let dx = x.fraction, dy = y.fraction
                let topA = dx * topLeft.x + dy * topLeft.y
                let topB = (dx - 1) * topRight.x + dy * topRight.y
                let bottomA = dx * bottomLeft.x + (dy - 1) * bottomLeft.y
                let bottomB = (dx - 1) * bottomRight.x + (dy - 1) * bottomRight.y
                let top = topA + x.blend * (topB - topA)
                let bottom = bottomA + x.blend * (bottomB - bottomA)
                let sample = top + y.blend * (bottom - top)
                sum += (fractal ? sample : simd_abs(sample)) * amplitude
                amplitude *= 0.5
            }
            return fractal ? (sum + SIMD4(repeating: 1)) * 0.5 : sum
        }
    }

    fileprivate enum Channel: Int {
        case red, green, blue, alpha

        init?(_ value: String) {
            switch value {
            case "R": self = .red
            case "G": self = .green
            case "B": self = .blue
            case "A": self = .alpha
            default: return nil
            }
        }

        func value(in pixel: UnsafePointer<UInt8>?) -> Float {
            guard let pixel else { return 0 }
            let alpha = Float(pixel[Self.alpha.rawValue])
            if self == .alpha { return alpha / 255 }
            return alpha > 0 ? min(1, Float(pixel[rawValue]) / alpha) : 0
        }
    }

    fileprivate enum Transfer {
        case identity
        case table([Float])
        case discrete([Float])
        case linear(slope: Float, intercept: Float)
        case gamma(amplitude: Float, exponent: Float, offset: Float)

        func apply(_ value: Float) -> Float {
            switch self {
            case .identity:
                return value
            case .table(let values):
                let position = min(1, value) * Float(values.count - 1)
                let index = Int(position)
                let lower = values[index]
                let upper = values[min(index + 1, values.count - 1)]
                return lower + (position - Float(index)) * (upper - lower)
            case .discrete(let values):
                return values[min(Int(value * Float(values.count)), values.count - 1)]
            case let .linear(slope, intercept):
                return slope * value + intercept
            case let .gamma(amplitude, exponent, offset):
                return amplitude == 0 ? offset : amplitude * pow(value, exponent) + offset
            }
        }
    }

    private struct Region {
        let x: String?
        let y: String?
        let width: String?
        let height: String?

        init?(_ values: [String: String], units: Units) {
            x = values["x"]
            y = values["y"]
            width = values["width"]
            height = values["height"]
            for value in [x, y, width, height].compactMap({ $0 }) {
                guard Self.length(value, extent: 1, units: units) != nil else { return nil }
            }
        }

        func resolve(in extent: CGRect, units: Units, defaults: CGRect) -> CGRect {
            let left = x.flatMap { Self.length($0, extent: extent.width, units: units) }.map { $0 + extent.minX } ?? defaults.minX
            let top = y.flatMap { Self.length($0, extent: extent.height, units: units) }.map { $0 + extent.minY } ?? defaults.minY
            let width = width.flatMap { Self.length($0, extent: extent.width, units: units) } ?? defaults.width
            let height = height.flatMap { Self.length($0, extent: extent.height, units: units) } ?? defaults.height
            guard [left, top, width, height].allSatisfy(\.isFinite), width > 0, height > 0 else { return .null }
            return CGRect(x: left, y: top, width: width, height: height)
        }

        private static func length(_ source: String, extent: CGFloat, units: Units) -> CGFloat? {
            let value = source.trimmingCharacters(in: .whitespacesAndNewlines)
            if units == .objectBoundingBox, !value.hasSuffix("%") {
                return ReaderEPUBSVGFilters.number(value).map { $0 * extent }
            }
            // Validate the author value before applying the viewport scale.
            guard let length = ReaderEPUBFixedPage.length(value, relative: 100) else { return nil }
            return value.hasSuffix("%") ? length * extent / 100 : length
        }
    }

    private struct Primitive {
        let operation: Operation
        let inputs: [Input]
        let region: Region
        let linearRGB: Bool
    }

    private struct Definition {
        let units: Units
        let primitiveUnits: Units
        let region: Region
        let primitives: [Primitive]
        let linearRGB: Bool
    }

    private enum Lookup {
        case missing
        case unsupported
        case definition(Definition)
    }

    private enum Effect {
        case reference(Definition)
        case function(Operation)
    }

    struct Plan {
        fileprivate struct Step {
            let operation: Operation
            let inputs: [Input]
            let linearRGB: Bool
            let artwork: ImageArtwork?
            let region: (CGRect) -> CGRect
        }

        fileprivate struct Pass {
            let region: CGRect
            let steps: [Step]
            let linearRGB: Bool
        }

        fileprivate let region: CGRect
        fileprivate let transform: CGAffineTransform
        fileprivate let passes: [Pass]
        let bounds: CGRect

        func draw(in context: CGContext, limit: Int?, drawImage: ReaderEPUBFixedPage.DrawImage?,
                  source: (CGContext, CGFloat, Int) -> Void) {
            guard !bounds.isEmpty, bounds.intersects(context.boundingBoxOfClipPath), let first = passes.first else { return }
            let device = transform.concatenating(context.userSpaceToDeviceSpaceTransform)
            // Every pass uses the same pixel grid. Named results are local to each SVG filter reference.
            let work = passes.reduce(0) { total, pass in
                total + max(1, pass.steps.reduce(0) { $0 + $1.operation.pixelWork })
            }
            let budget = min(limit ?? 2_097_152, 12_582_912 / (work + 4))
            guard let raster = RasterGrid.bounded(region: region, device: device, budget: budget, linearRGB: first.linearRGB)
            else { return }
            let graphic = raster.render(in: first.region) { bitmap in
                bitmap.concatenate(transform.inverted())
                source(bitmap, max(raster.scaleX, raster.scaleY), budget / 2)
            }
            var output = Raster(image: graphic, region: first.region)
            for pass in passes {
                output = evaluate(pass, source: output, in: raster, budget: budget / 2, drawImage: drawImage)
            }
            guard let image = output.image else { return }
            context.saveGState()
            context.clip(to: bounds)
            context.concatenate(transform)
            raster.draw(image, in: context)
            context.restoreGState()
        }

        private func evaluate(_ pass: Pass, source: Raster, in raster: RasterGrid, budget: Int,
                              drawImage: ReaderEPUBFixedPage.DrawImage?) -> Raster {
            let sourceGrid = raster.workingSpace(linearRGB: pass.linearRGB)
            let input: CGImage?
            if pass.region.contains(source.region) || source.image == nil {
                input = source.image
            } else {
                input = sourceGrid.render(in: pass.region) { sourceGrid.draw(source.image, in: $0) }
            }
            let sourceGraphic = Raster(image: input, region: pass.region)
            var sourceAlpha: Raster?
            var results: [Raster] = []
            for step in pass.steps {
                let inputs = step.inputs.map { input -> Raster in
                    switch input {
                    case .graphic: return sourceGraphic
                    case .alpha:
                        if let sourceAlpha { return sourceAlpha }
                        let image = sourceGrid.silhouette(of: sourceGraphic, color: CGColor(gray: 0, alpha: 1))
                        let alpha = Raster(image: image, region: pass.region)
                        sourceAlpha = alpha
                        return alpha
                    case .result(let index): return results[index]
                    }
                }
                let defaultRegion: CGRect
                if case .tile = step.operation {
                    defaultRegion = pass.region
                } else {
                    let inputRegion = inputs.reduce(CGRect.null) { $0.union($1.region) }
                    defaultRegion = inputRegion.isNull ? pass.region : inputRegion
                }
                let primitive = step.region(defaultRegion)
                let output = primitive.intersection(pass.region)
                let image: CGImage?
                if let artwork = step.artwork {
                    // feImage imports color samples. Subsequent primitives choose their own processing space.
                    let grid = raster.workingSpace(linearRGB: false)
                    image = grid.render(in: output) { canvas in
                        artwork.draw(in: canvas, scale: max(grid.scaleX, grid.scaleY), budget: budget, drawImage: drawImage)
                    }
                } else {
                    let grid = raster.workingSpace(linearRGB: step.linearRGB)
                    image = grid.evaluate(step.operation, inputs: inputs, output: output, primitive: primitive)
                }
                results.append(Raster(image: image, region: output))
            }
            return results.last ?? Raster(image: nil, region: pass.region)
        }
    }

    private struct Raster {
        let image: CGImage?
        let region: CGRect
    }

    static func drawBlurredShape(_ path: CGPath, color: CGColor, deviation: CGFloat, in context: CGContext,
                                 region: CGRect, limit: Int?) {
        let budget = min(limit ?? 2_097_152, 2_097_152)
        guard let raster = RasterGrid.bounded(region: region, device: context.userSpaceToDeviceSpaceTransform,
                                              budget: budget, linearRGB: false) else { return }
        let source = raster.render(in: region) { bitmap in
            bitmap.setFillColor(color)
            bitmap.addPath(path)
            bitmap.fillPath()
        }
        let result = raster.blur(source, deviation: CGSize(width: deviation, height: deviation))
        raster.draw(result, in: context)
    }

    private struct RasterGrid {
        let region: CGRect
        let width: Int
        let height: Int
        let linearRGB: Bool
        var scaleX: CGFloat { CGFloat(width) / region.width }
        var scaleY: CGFloat { CGFloat(height) / region.height }
        private var pixels: CGRect { CGRect(x: 0, y: 0, width: width, height: height) }
        private var colorSpace: CGColorSpace {
            CGColorSpace(name: linearRGB ? CGColorSpace.linearSRGB : CGColorSpace.sRGB)!
        }

        static func bounded(region: CGRect, device: CGAffineTransform, budget: Int, linearRGB: Bool) -> Self? {
            let width = region.width * hypot(device.a, device.b)
            let height = region.height * hypot(device.c, device.d)
            guard width.isFinite, height.isFinite, width > 0, height > 0, budget > 0 else { return nil }
            let density = min(1, 4096 / width, 4096 / height, sqrt(CGFloat(budget) / width / height))
            return Self(region: region, width: max(1, Int(width * density)), height: max(1, Int(height * density)),
                        linearRGB: linearRGB)
        }

        func workingSpace(linearRGB: Bool) -> Self {
            RasterGrid(region: region, width: width, height: height, linearRGB: linearRGB)
        }

        private func bitmap() -> CGContext? {
            return CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                             space: colorSpace, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
                                 | CGBitmapInfo.byteOrder32Big.rawValue)
        }

        func render(in output: CGRect, _ content: (CGContext) -> Void) -> CGImage? {
            guard !output.isEmpty, let bitmap = bitmap() else { return nil }
            bitmap.translateBy(x: 0, y: CGFloat(height))
            bitmap.scaleBy(x: scaleX, y: -scaleY)
            bitmap.translateBy(x: -region.minX, y: -region.minY)
            bitmap.clip(to: output)
            content(bitmap)
            return bitmap.makeImage()
        }

        func draw(_ image: CGImage?, in context: CGContext, offset: CGSize = .zero) {
            guard let image else { return }
            context.saveGState()
            context.translateBy(x: region.minX + offset.width, y: region.maxY + offset.height)
            context.scaleBy(x: 1, y: -1)
            context.draw(image, in: CGRect(origin: .zero, size: region.size))
            context.restoreGState()
        }

        func silhouette(of input: Raster, color: CGColor) -> CGImage? {
            guard input.image != nil else { return nil }
            return render(in: input.region) { context in
                draw(input.image, in: context)
                context.setBlendMode(.sourceIn)
                context.setFillColor(color)
                context.fill(region)
            }
        }

        func evaluate(_ operation: Operation, inputs: [Raster], output: CGRect, primitive: CGRect) -> CGImage? {
            switch operation {
            case .passthrough:
                return render(in: output) { draw(inputs[0].image, in: $0) }
            case .blur(let deviation):
                return render(in: output) { draw(blur(inputs[0].image, deviation: deviation), in: $0) }
            case let .gaussianBlur(deviation, edge):
                return gaussianBlur(inputs[0], deviation: deviation, edge: edge, output: output)
            case .convolution(let kernel):
                return convolve(inputs[0], kernel: kernel, output: output)
            case .lighting(let light):
                return illuminate(inputs[0], light: light, output: output)
            case let .morphology(radius, dilates):
                return morphology(inputs[0].image, radius: radius, dilates: dilates, output: output)
            case let .displacement(scale, horizontal, vertical):
                return displace(inputs[0].image, using: inputs[1].image, scale: scale,
                                horizontal: horizontal, vertical: vertical, output: output)
            case .offset(let offset):
                return render(in: output) { draw(inputs[0].image, in: $0, offset: offset) }
            case .flood(let color):
                return render(in: output) {
                    $0.setFillColor(color)
                    $0.fill(output)
                }
            case .image: return nil
            case .turbulence(let noise):
                return texture(noise, output: output, tile: primitive)
            case .tile:
                return tile(inputs[0], output: output)
            case .composite(let mode):
                return render(in: output) {
                    draw(inputs[1].image, in: $0)
                    // A transparent source still affects some Porter-Duff operators.
                    guard let source = inputs[0].image else {
                        if [.sourceIn, .sourceOut].contains(mode) { $0.clear(output) }
                        return
                    }
                    $0.setBlendMode(mode)
                    draw(source, in: $0)
                }
            case .arithmetic(let k):
                return mapPixels(inputs[0].image, second: inputs[1].image, output: output) { a, b in
                    let rgba = a * b * k.x + a * k.y + b * k.z + SIMD4(repeating: k.w)
                    let alpha = Self.unit(rgba.w)
                    return SIMD4(min(alpha, Self.unit(rgba.x)), min(alpha, Self.unit(rgba.y)),
                                 min(alpha, Self.unit(rgba.z)), alpha)
                }
            case let .colorMatrix(matrix, bias):
                return adjustColor(inputs[0], output: output) { matrix * $0 + bias }
            case .transfer(let channels):
                return adjustColor(inputs[0], output: output) {
                    SIMD4(channels[0].apply($0.x), channels[1].apply($0.y),
                          channels[2].apply($0.z), channels[3].apply($0.w))
                }
            case .merge:
                return render(in: output) { context in
                    for input in inputs { draw(input.image, in: context) }
                }
            case let .shadow(offset, deviation, color):
                let shadow = blur(silhouette(of: inputs[0], color: color), deviation: deviation)
                return render(in: output) {
                    draw(shadow, in: $0, offset: offset)
                    draw(inputs[0].image, in: $0)
                }
            }
        }

        private static func unit(_ value: Float) -> Float {
            value.isNaN ? 0 : min(1, max(0, value))
        }

        private func adjustColor(_ input: Raster, output: CGRect, _ adjust: (SIMD4<Float>) -> SIMD4<Float>) -> CGImage? {
            mapPixels(input.image, output: output) { premultiplied, _ in
                // SVG color transforms take straight channel values. Transparent samples have no color.
                let alpha = premultiplied.w
                var straight = alpha > 0 ? premultiplied / alpha : .zero
                straight.w = alpha
                let channels = adjust(straight)
                let newAlpha = Self.unit(channels.w)
                return SIMD4(Self.unit(channels.x) * newAlpha, Self.unit(channels.y) * newAlpha,
                             Self.unit(channels.z) * newAlpha, newAlpha)
            }
        }

        private func mapPixels(_ first: CGImage?, second: CGImage? = nil, output: CGRect,
                               _ transform: (SIMD4<Float>, SIMD4<Float>) -> SIMD4<Float>) -> CGImage? {
            guard !output.isEmpty, let target = bitmap(), let data = target.data else { return nil }
            if let first { target.draw(first, in: pixels) }
            let other = second.flatMap { _ in bitmap() }
            if let second {
                guard let other else { return nil }
                other.draw(second, in: pixels)
            }
            let buffer = data.assumingMemoryBound(to: UInt8.self)
            let otherBuffer = other?.data?.assumingMemoryBound(to: UInt8.self)
            func read(_ bytes: UnsafePointer<UInt8>) -> SIMD4<Float> {
                SIMD4(Float(bytes[0]), Float(bytes[1]), Float(bytes[2]), Float(bytes[3])) * (1.0 / 255)
            }
            for row in 0..<height {
                let targetRow = buffer.advanced(by: row * target.bytesPerRow)
                let otherRow = otherBuffer?.advanced(by: row * (other?.bytesPerRow ?? 0))
                for column in 0..<width {
                    let offset = column * 4
                    let pixel = targetRow.advanced(by: offset)
                    let a = read(UnsafePointer(pixel))
                    let b = otherRow.map { read(UnsafePointer($0.advanced(by: offset))) } ?? .zero
                    let adjusted = transform(a, b) * Float(255)
                    pixel[0] = UInt8(adjusted.x.rounded())
                    pixel[1] = UInt8(adjusted.y.rounded())
                    pixel[2] = UInt8(adjusted.z.rounded())
                    pixel[3] = UInt8(adjusted.w.rounded())
                }
            }
            guard let image = target.makeImage() else { return nil }
            if output == region { return image }
            return render(in: output) { draw(image, in: $0) }
        }

        private func pixelBounds(_ rect: CGRect) -> CGRect {
            CGRect(x: (rect.minX - region.minX) * scaleX, y: (rect.minY - region.minY) * scaleY,
                   width: rect.width * scaleX, height: rect.height * scaleY)
        }

        private func pixelRect(_ rect: CGRect) -> CGRect {
            pixelBounds(rect).integral.intersection(pixels)
        }

        private func convolve(_ input: Raster, kernel: Convolution, output: CGRect) -> CGImage? {
            guard !output.isEmpty, let source = bitmap(), let target = bitmap(),
                  let sourceBytes = source.data?.assumingMemoryBound(to: UInt8.self),
                  let targetBytes = target.data?.assumingMemoryBound(to: UInt8.self) else { return nil }
            let extent = pixelRect(output)
            guard !extent.isEmpty else { return nil }
            let inputExtent = input.region.isEmpty ? .null : pixelRect(input.region)
            let stepX = kernel.spacing.map { $0.width * scaleX } ?? 1
            let stepY = kernel.spacing.map { $0.height * scaleY } ?? 1
            guard (stepX * CGFloat(kernel.columns)).isFinite, (stepY * CGFloat(kernel.rows)).isFinite else {
                return render(in: output) { draw(input.image, in: $0) }
            }
            if let image = input.image { source.draw(image, in: pixels) }
            let xRange = Int(extent.minX)..<Int(extent.maxX)
            let yRange = Int(extent.minY)..<Int(extent.maxY)
            func samples(_ range: Range<Int>, in inputRange: Range<Int>, offset: Int, spacing: CGFloat) -> [Convolution.Sample] {
                range.map { Convolution.Sample(CGFloat($0) + CGFloat(offset) * spacing, within: inputRange, edge: kernel.edge) }
            }
            let horizontal: [[Convolution.Sample]]
            let vertical: [[Convolution.Sample]]
            if inputExtent.isEmpty {
                horizontal = []
                vertical = []
            } else {
                let inputX = Int(inputExtent.minX)..<Int(inputExtent.maxX)
                let inputY = Int(inputExtent.minY)..<Int(inputExtent.maxY)
                horizontal = (0..<kernel.columns).map { samples(xRange, in: inputX, offset: $0 - kernel.targetX, spacing: stepX) }
                vertical = (0..<kernel.rows).map { samples(yRange, in: inputY, offset: $0 - kernel.targetY, spacing: stepY) }
            }
            func read(_ x: Int, _ y: Int) -> SIMD4<Float> {
                guard x >= 0, y >= 0 else { return .zero }
                let pixel = sourceBytes.advanced(by: y * source.bytesPerRow + 4 * x)
                let alpha = Float(pixel[3]) / 255
                if alpha == 0 { return .zero }
                let divisor: Float = kernel.preserveAlpha ? Float(pixel[3]) : 255
                return SIMD4(Float(pixel[0]) / divisor, Float(pixel[1]) / divisor, Float(pixel[2]) / divisor, alpha)
            }
            func sample(_ column: Convolution.Sample, _ row: Convolution.Sample) -> SIMD4<Float> {
                func scanline(_ y: Int) -> SIMD4<Float> {
                    let left = read(column.lower, y)
                    guard column.fraction > 0 else { return left }
                    return left + (read(column.upper, y) - left) * column.fraction
                }
                let top = scanline(row.lower)
                guard row.fraction > 0 else { return top }
                return top + (scanline(row.upper) - top) * row.fraction
            }
            for (sourceY, y) in yRange.enumerated() {
                let targetRow = targetBytes.advanced(by: y * target.bytesPerRow)
                for (sourceX, x) in xRange.enumerated() {
                    var sum = SIMD4<Float>.zero
                    if !horizontal.isEmpty {
                        for tap in kernel.taps {
                            sum += sample(horizontal[tap.column][sourceX], vertical[tap.row][sourceY]) * tap.weight
                        }
                    }
                    let alpha = kernel.preserveAlpha ? read(x, y).w : Self.unit(sum.w + kernel.bias)
                    let pixel = targetRow.advanced(by: 4 * x)
                    for channel in 0..<3 {
                        let value = kernel.preserveAlpha
                            ? Self.unit(sum[channel] + kernel.bias) * alpha
                            : min(alpha, Self.unit(sum[channel] + kernel.bias * alpha))
                        pixel[channel] = UInt8((value * 255).rounded())
                    }
                    pixel[3] = UInt8((alpha * 255).rounded())
                }
            }
            guard let filtered = target.makeImage() else { return nil }
            if output == region { return filtered }
            return render(in: output) { draw(filtered, in: $0) }
        }

        private struct LightingSamples {
            let before: Convolution.Sample
            let center: Convolution.Sample
            let after: Convolution.Sample
            let beforeWeight: Double
            let afterWeight: Double
            let derivative: Double

            init(_ index: Int, step: CGFloat, within range: Range<Int>) {
                let inside = range.contains(index)
                let edge: RasterEdge = inside ? .duplicate : .none
                center = Convolution.Sample(CGFloat(index), within: range, edge: edge)
                before = Convolution.Sample(CGFloat(index) - step, within: range, edge: edge)
                after = Convolution.Sample(CGFloat(index) + step, within: range, edge: edge)
                beforeWeight = inside && index == range.lowerBound ? 0 : 1
                afterWeight = inside && index == range.upperBound - 1 ? 0 : 1
                let sides = beforeWeight + afterWeight
                derivative = sides == 0 ? 0 : 2 / sides
            }

            var smoothingWeight: Double { 2 + beforeWeight + afterWeight }
            var lower: Convolution.Sample { beforeWeight == 0 ? center : before }
            var upper: Convolution.Sample { afterWeight == 0 ? center : after }
        }

        private func illuminate(_ input: Raster, light: Lighting, output: CGRect) -> CGImage? {
            guard !output.isEmpty, let source = bitmap(), let target = bitmap(),
                  let sourceBytes = source.data?.assumingMemoryBound(to: UInt8.self),
                  let targetBytes = target.data?.assumingMemoryBound(to: UInt8.self),
                  let components = light.color.converted(to: colorSpace, intent: .defaultIntent, options: nil)?.components
            else { return nil }
            let extent = pixelRect(output)
            guard !extent.isEmpty else { return nil }
            let basis = light.objectBounds ?? CGRect(x: 0, y: 0, width: 1, height: 1)
            guard !basis.isEmpty else { return render(in: output) { draw(input.image, in: $0) } }
            let densityX = basis.width * scaleX
            let densityY = basis.height * scaleY
            let spacing = light.spacing ?? CGSize(width: 1 / densityX, height: 1 / densityY)
            let stepX = spacing.width * densityX
            let stepY = spacing.height * densityY
            guard stepX.isFinite, stepY.isFinite else { return render(in: output) { draw(input.image, in: $0) } }
            let xRange = Int(extent.minX)..<Int(extent.maxX)
            let yRange = Int(extent.minY)..<Int(extent.maxY)
            let inputExtent = input.region.isEmpty ? .null : pixelRect(input.region)
            let horizontal: [LightingSamples]
            let vertical: [LightingSamples]
            if let image = input.image, !inputExtent.isEmpty {
                source.draw(image, in: pixels)
                let inputX = Int(inputExtent.minX)..<Int(inputExtent.maxX)
                let inputY = Int(inputExtent.minY)..<Int(inputExtent.maxY)
                horizontal = xRange.map { LightingSamples($0, step: stepX, within: inputX) }
                vertical = yRange.map { LightingSamples($0, step: stepY, within: inputY) }
            } else {
                horizontal = []
                vertical = []
            }
            func alpha(_ x: Int, _ y: Int) -> Double {
                guard x >= 0, y >= 0 else { return 0 }
                return Double(sourceBytes[y * source.bytesPerRow + 4 * x + 3]) / 255
            }
            func sample(_ x: Convolution.Sample, _ y: Convolution.Sample) -> Double {
                func scanline(_ row: Int) -> Double {
                    let left = alpha(x.lower, row)
                    return x.fraction == 0 ? left : left + (alpha(x.upper, row) - left) * Double(x.fraction)
                }
                let top = scanline(y.lower)
                return y.fraction == 0 ? top : top + (scanline(y.upper) - top) * Double(y.fraction)
            }
            let eye = SIMD3<Double>(0, 0, 1)
            let rgb = SIMD3<Double>(Double(components[0]), Double(components[1]), Double(components[2]))
            for (row, y) in yRange.enumerated() {
                let targetRow = targetBytes.advanced(by: y * target.bytesPerRow)
                let pointY = Double((region.minY - basis.minY) / basis.height + (CGFloat(y) + 0.5) / densityY)
                for (column, x) in xRange.enumerated() {
                    var normal = eye
                    var depth = 0.0
                    if !horizontal.isEmpty, light.surfaceScale != 0 {
                        let h = horizontal[column]
                        let v = vertical[row]
                        let topLeft = sample(h.lower, v.lower)
                        let topRight = sample(h.upper, v.lower)
                        let bottomLeft = sample(h.lower, v.upper)
                        let bottomRight = sample(h.upper, v.upper)
                        // The side and center weights give the SVG Sobel kernels at edges and corners.
                        let dx = (topRight - topLeft) * v.beforeWeight
                            + 2 * (sample(h.upper, v.center) - sample(h.lower, v.center))
                            + (bottomRight - bottomLeft) * v.afterWeight
                        let dy = (bottomLeft - topLeft) * h.beforeWeight
                            + 2 * (sample(h.center, v.upper) - sample(h.center, v.lower))
                            + (bottomRight - topRight) * h.afterWeight
                        normal = Lighting.normalized(SIMD3(
                            -light.surfaceScale * dx * h.derivative / v.smoothingWeight / Double(spacing.width),
                            -light.surfaceScale * dy * v.derivative / h.smoothingWeight / Double(spacing.height), 1))
                        depth = light.surfaceScale * alpha(x, y)
                    }
                    let pointX = Double((region.minX - basis.minX) / basis.width + (CGFloat(x) + 0.5) / densityX)
                    let ray = light.source.ray(at: SIMD3(pointX, pointY, depth))
                    let response: Double
                    if let exponent = light.specularExponent {
                        let halfway = Lighting.normalized(ray.direction + eye)
                        response = ray.direction == .zero ? 0 : pow(max(0, simd_dot(normal, halfway)), exponent)
                    } else {
                        response = max(0, simd_dot(normal, ray.direction))
                    }
                    let channels = rgb * (response * ray.strength * light.constant)
                    let pixel = targetRow.advanced(by: 4 * x)
                    for channel in 0..<3 {
                        pixel[channel] = UInt8((Self.unit(Float(channels[channel])) * 255).rounded())
                    }
                    // The specular RGB is already premultiplied by its maximum channel.
                    pixel[3] = light.specularExponent == nil ? 255 : max(pixel[0], pixel[1], pixel[2])
                }
            }
            guard let illuminated = target.makeImage() else { return nil }
            if output == region { return illuminated }
            return render(in: output) { draw(illuminated, in: $0) }
        }

        private func texture(_ noise: Noise, output: CGRect, tile: CGRect) -> CGImage? {
            guard !output.isEmpty, let bitmap = bitmap(),
                  let buffer = bitmap.data?.assumingMemoryBound(to: UInt8.self) else { return nil }
            let extent = pixelRect(output)
            guard !extent.isEmpty else { return nil }
            let xRange = Int(extent.minX)..<Int(extent.maxX), yRange = Int(extent.minY)..<Int(extent.maxY)
            let horizontal = noise.samples(count: xRange.count, first: region.minX + (extent.minX + 0.5) / scaleX - noise.origin.x,
                                           spacing: 1 / scaleX, start: tile.minX - noise.origin.x,
                                           size: tile.width, frequency: noise.frequency.width)
            let vertical = noise.samples(count: yRange.count, first: region.minY + (extent.minY + 0.5) / scaleY - noise.origin.y,
                                         spacing: 1 / scaleY, start: tile.minY - noise.origin.y,
                                         size: tile.height, frequency: noise.frequency.height)
            for (sourceY, row) in yRange.enumerated() {
                let base = buffer.advanced(by: row * bitmap.bytesPerRow)
                for (sourceX, column) in xRange.enumerated() {
                    let color = noise.pixel(horizontal: horizontal, vertical: vertical, x: sourceX, y: sourceY)
                    let alpha = Self.unit(color.w) * 255
                    let pixel = base.advanced(by: column * 4)
                    pixel[0] = UInt8((Self.unit(color.x) * alpha).rounded())
                    pixel[1] = UInt8((Self.unit(color.y) * alpha).rounded())
                    pixel[2] = UInt8((Self.unit(color.z) * alpha).rounded())
                    pixel[3] = UInt8(alpha.rounded())
                }
            }
            guard let image = bitmap.makeImage() else { return nil }
            if output == region { return image }
            return render(in: output) { draw(image, in: $0) }
        }

        private func tile(_ input: Raster, output: CGRect) -> CGImage? {
            guard !input.region.isEmpty, !output.isEmpty, let image = input.image,
                  let source = bitmap(), let target = bitmap(),
                  let sourcePixels = source.data?.assumingMemoryBound(to: UInt32.self),
                  let targetPixels = target.data?.assumingMemoryBound(to: UInt32.self) else { return nil }
            let extent = pixelRect(output)
            guard !extent.isEmpty else { return nil }
            source.draw(image, in: pixels)
            func sampleIndices(_ range: Range<Int>, tileStart: CGFloat, tileLength: CGFloat, limit: Int) -> [Int] {
                let tileEnd = tileStart + tileLength
                let firstFull = min(limit - 1, max(0, Int(ceil(tileStart))))
                let lastFull = min(limit - 1, max(0, Int(floor(tileEnd)) - 1))
                let center = min(limit - 1, max(0, Int(floor(tileStart + tileLength / 2))))
                guard tileLength > 0, firstFull <= lastFull else { return Array(repeating: center, count: range.count) }
                return range.map { index in
                    let distance = (CGFloat(index) + 0.5 - tileStart).truncatingRemainder(dividingBy: tileLength)
                    let local = distance < 0 ? distance + tileLength : distance
                    // Discard fractional edge coverage from the input primitive's raster clip.
                    // Repeating those partially covered boundary pixels creates seams at non-integral zoom.
                    return min(lastFull, max(firstFull, Int(floor(tileStart + local))))
                }
            }
            let xRange = Int(extent.minX)..<Int(extent.maxX), yRange = Int(extent.minY)..<Int(extent.maxY)
            let columns = sampleIndices(xRange, tileStart: (input.region.minX - region.minX) * scaleX,
                                        tileLength: input.region.width * scaleX, limit: width)
            let rows = sampleIndices(yRange, tileStart: (input.region.minY - region.minY) * scaleY,
                                     tileLength: input.region.height * scaleY, limit: height)
            let sourceStride = source.bytesPerRow / MemoryLayout<UInt32>.stride
            let targetStride = target.bytesPerRow / MemoryLayout<UInt32>.stride
            for (offset, row) in rows.enumerated() {
                let inputRow = sourcePixels.advanced(by: row * sourceStride)
                let outputRow = targetPixels.advanced(by: (yRange.lowerBound + offset) * targetStride + xRange.lowerBound)
                for (column, originalColumn) in columns.enumerated() {
                    outputRow[column] = inputRow[originalColumn]
                }
            }
            guard let tiled = target.makeImage() else { return nil }
            if output == region { return tiled }
            return render(in: output) { draw(tiled, in: $0) }
        }

        private func morphology(_ image: CGImage?, radius: CGSize, dilates: Bool, output: CGRect) -> CGImage? {
            guard let image, !output.isEmpty else { return nil }
            let horizontal = Int(min(CGFloat(width - 1), floor(max(0, radius.width) * scaleX)))
            let vertical = Int(min(CGFloat(height - 1), floor(max(0, radius.height) * scaleY)))
            // A disabled primitive still converts the input to its working space and clips it.
            guard radius.width > 0, radius.height > 0, horizontal > 0 || vertical > 0 else {
                return render(in: output) { draw(image, in: $0) }
            }
            // Samples beyond the finite source grid are transparent black. They only affect erosion.
            if !dilates, width <= 2 * horizontal || height <= 2 * vertical { return nil }
            let valid = dilates ? output : output.intersection(region.insetBy(dx: CGFloat(horizontal) / scaleX,
                                                                              dy: CGFloat(vertical) / scaleY))
            guard !valid.isEmpty, let first = bitmap(), let second = bitmap(),
                  let firstData = first.data, let secondData = second.data else { return nil }
            first.draw(image, in: pixels)
            var source = vImage_Buffer(data: firstData, height: vImagePixelCount(height), width: vImagePixelCount(width),
                                       rowBytes: first.bytesPerRow)
            var target = vImage_Buffer(data: secondData, height: vImagePixelCount(height), width: vImagePixelCount(width),
                                       rowBytes: second.bytesPerRow)
            let rows = vImagePixelCount(vertical * 2 + 1)
            let columns = vImagePixelCount(horizontal * 2 + 1)
            let result = dilates
                ? vImageMax_ARGB8888(&source, &target, nil, 0, 0, rows, columns, vImage_Flags(kvImageNoFlags))
                : vImageMin_ARGB8888(&source, &target, nil, 0, 0, rows, columns, vImage_Flags(kvImageNoFlags))
            guard result == kvImageNoError, let filtered = second.makeImage() else { return nil }
            return render(in: valid) { draw(filtered, in: $0) }
        }

        private func displace(_ image: CGImage?, using map: CGImage?, scale: CGSize,
                              horizontal: Channel, vertical: Channel, output: CGRect) -> CGImage? {
            guard let image, !output.isEmpty else { return nil }
            // Only the displacement map uses color-interpolation-filters. Preserve the artwork's samples.
            let sourceGrid = workingSpace(linearRGB: image.colorSpace?.name == CGColorSpace.linearSRGB)
            guard scale != .zero else { return sourceGrid.render(in: output) { sourceGrid.draw(image, in: $0) } }
            guard let source = sourceGrid.bitmap(), let target = sourceGrid.bitmap(),
                  let sourceBytes = source.data?.assumingMemoryBound(to: UInt8.self),
                  let targetBytes = target.data?.assumingMemoryBound(to: UInt8.self) else { return nil }
            source.draw(image, in: pixels)
            let displacement = map.flatMap { _ in bitmap() }
            if let map {
                guard let displacement else { return nil }
                displacement.draw(map, in: pixels)
            }
            let mapBytes = displacement?.data?.assumingMemoryBound(to: UInt8.self)
            let dx = Float(scale.width * scaleX), dy = Float(scale.height * scaleY)
            func read(_ x: Int, _ y: Int) -> SIMD4<Float> {
                guard (0..<width).contains(x), (0..<height).contains(y) else { return .zero }
                let value = sourceBytes.advanced(by: y * source.bytesPerRow + 4 * x)
                return SIMD4(Float(value[0]), Float(value[1]), Float(value[2]), Float(value[3]))
            }
            for y in 0..<height {
                let mapRow = mapBytes?.advanced(by: y * (displacement?.bytesPerRow ?? 0))
                let targetRow = targetBytes.advanced(by: y * target.bytesPerRow)
                for x in 0..<width {
                    let channels = mapRow.map { UnsafePointer($0.advanced(by: 4 * x)) }
                    let sampleX = Float(x) + dx * (horizontal.value(in: channels) - 0.5)
                    let sampleY = Float(y) + dy * (vertical.value(in: channels) - 0.5)
                    guard sampleX > -1, sampleX < Float(width), sampleY > -1, sampleY < Float(height) else { continue }
                    let left = Int(floor(sampleX)), top = Int(floor(sampleY))
                    let xFraction = sampleX - Float(left), yFraction = sampleY - Float(top)
                    let topRow = read(left, top) * (1 - xFraction) + read(left + 1, top) * xFraction
                    let bottomRow = read(left, top + 1) * (1 - xFraction) + read(left + 1, top + 1) * xFraction
                    let value = topRow * (1 - yFraction) + bottomRow * yFraction
                    let pixel = targetRow.advanced(by: 4 * x)
                    for channel in 0..<4 { pixel[channel] = UInt8(clamping: Int(value[channel].rounded())) }
                }
            }
            guard let filtered = target.makeImage() else { return nil }
            return sourceGrid.render(in: output) { sourceGrid.draw(filtered, in: $0) }
        }

        private static func blurBoxWidths(_ deviation: CGFloat) -> [Int] {
            let sigma = min(1024, max(0, deviation))
            let ideal = sqrt(4 * sigma * sigma + 1)
            let lower = max(1, Int(ideal) | 1)
            let low = CGFloat(lower > Int(ideal) ? lower - 2 : lower)
            let smallCount = Int(((12 * sigma * sigma - 3 * low * low - 12 * low - 9) / (-4 * low - 4)).rounded())
            return (0..<3).map { max(1, Int(low) + ($0 < smallCount ? 0 : 2)) }
        }

        private struct GaussianScanline {
            let samples: [Int]
            let weights: [Float]
            let boxes: [Int]
            var first: [SIMD4<Float>]
            var second: [SIMD4<Float>]

            init(deviation: CGFloat, input: Range<CGFloat>, output: Range<Int>, edge: RasterEdge) {
                let radius: Int
                if deviation < 2 {
                    radius = Int(ceil(deviation * 3))
                    let kernel: [Double] = if radius == 0 { [1] } else {
                        (-radius...radius).map { index in
                            let distance = Double(index) / Double(deviation)
                            return exp(-0.5 * distance * distance)
                        }
                    }
                    let sum = kernel.reduce(0, +)
                    weights = kernel.map { Float($0 / sum) }
                    boxes = []
                } else {
                    weights = []
                    boxes = RasterGrid.blurBoxWidths(deviation)
                    radius = boxes.reduce(0) { $0 + $1 / 2 }
                }
                let firstPixel = Int(floor(input.lowerBound))
                let lastPixel = Int(ceil(input.upperBound)) - 1
                // A fractional clip attenuates the boundary pixels when the previous
                // step is rasterized. Extend the nearest fully covered ink instead.
                let middle = Int(floor((input.lowerBound + input.upperBound) / 2))
                let solidStart = Int(ceil(input.lowerBound))
                let solidEnd = Int(floor(input.upperBound)) - 1
                let lower = solidStart <= solidEnd ? solidStart : middle
                let upper = solidStart <= solidEnd ? solidEnd : middle
                let period = input.upperBound - input.lowerBound
                samples = (output.lowerBound - radius..<output.upperBound + radius).map { index in
                    switch edge {
                    case .none:
                        return (firstPixel...lastPixel).contains(index) ? index : -1
                    case .duplicate:
                        return min(upper, max(lower, index))
                    case .wrap:
                        let phase = (CGFloat(index) + 0.5 - input.lowerBound).truncatingRemainder(dividingBy: period)
                        let wrapped = input.lowerBound + (phase < 0 ? period + phase : phase)
                        return min(upper, max(lower, Int(floor(wrapped))))
                    }
                }
                first = Array(repeating: .zero, count: samples.count)
                second = boxes.isEmpty ? [] : first
            }

            mutating func convolve(read: (Int) -> SIMD4<Float>, write: (Int, SIMD4<Float>) -> Void) {
                for (index, sample) in samples.enumerated() {
                    first[index] = sample < 0 ? .zero : read(sample)
                }
                if !weights.isEmpty {
                    for index in 0..<(samples.count - weights.count + 1) {
                        var sum = SIMD4<Float>.zero
                        for tap in weights.indices { sum += first[index + tap] * weights[tap] }
                        write(index, sum)
                    }
                    return
                }
                // Keep the extended input through the intermediate passes. Repeating or
                // clamping already blurred edge pixels would change the result.
                var count = samples.count
                for box in boxes where box > 1 {
                    let factor = 1 / Float(box)
                    var sum = SIMD4<Float>.zero
                    for index in 0..<box { sum += first[index] }
                    count -= box - 1
                    second[0] = sum * factor
                    for index in 1..<count {
                        sum += first[index + box - 1] - first[index - 1]
                        second[index] = sum * factor
                    }
                    swap(&first, &second)
                }
                for index in 0..<count { write(index, first[index]) }
            }
        }

        private func gaussianBlur(_ input: Raster, deviation: CGSize, edge: RasterEdge, output: CGRect) -> CGImage? {
            guard let image = input.image, !input.region.isEmpty, !output.isEmpty else { return nil }
            if deviation == .zero { return render(in: output) { draw(image, in: $0) } }
            let sourceBounds = pixelBounds(input.region).intersection(pixels)
            let sourceRect = sourceBounds.integral
            let targetRect = pixelRect(output)
            guard sourceBounds.minX < sourceBounds.maxX, sourceBounds.minY < sourceBounds.maxY,
                  !targetRect.isEmpty, let source = bitmap(), let target = bitmap(),
                  let sourceBytes = source.data?.assumingMemoryBound(to: UInt8.self),
                  let targetBytes = target.data?.assumingMemoryBound(to: UInt8.self) else { return nil }
            source.draw(image, in: pixels)
            let inputY = Int(sourceRect.minY)..<Int(sourceRect.maxY)
            let outputX = Int(targetRect.minX)..<Int(targetRect.maxX)
            let outputY = Int(targetRect.minY)..<Int(targetRect.maxY)
            var horizontal = GaussianScanline(deviation: deviation.width * scaleX,
                input: sourceBounds.minX..<sourceBounds.maxX, output: outputX, edge: edge)
            var vertical = GaussianScanline(deviation: deviation.height * scaleY,
                input: sourceBounds.minY..<sourceBounds.maxY, output: outputY, edge: edge)
            let rowWidth = outputX.count
            var intermediate = [SIMD4<Float>](repeating: .zero, count: rowWidth * inputY.count)
            // Only the real rows enter the horizontal pass. The vertical pass can
            // extend those rows after convolution, without allocating a padded image.
            for y in inputY {
                let row = sourceBytes.advanced(by: y * source.bytesPerRow)
                let start = (y - inputY.lowerBound) * rowWidth
                horizontal.convolve(read: { x in
                    let pixel = row.advanced(by: x * 4)
                    return SIMD4(Float(pixel[0]), Float(pixel[1]), Float(pixel[2]), Float(pixel[3]))
                }, write: { x, value in
                    intermediate[start + x] = value
                })
            }
            for x in outputX {
                let column = x - outputX.lowerBound
                let start = targetBytes.advanced(by: outputY.lowerBound * target.bytesPerRow + x * 4)
                vertical.convolve(read: { y in
                    intermediate[(y - inputY.lowerBound) * rowWidth + column]
                }, write: { y, value in
                    let pixel = start.advanced(by: y * target.bytesPerRow)
                    for channel in 0..<4 { pixel[channel] = UInt8(clamping: Int(value[channel].rounded())) }
                })
            }
            guard let filtered = target.makeImage() else { return nil }
            if output == region { return filtered }
            return render(in: output) { draw(filtered, in: $0) }
        }

        func blur(_ image: CGImage?, deviation: CGSize) -> CGImage? {
            guard let image else { return nil }
            // The drop shadow and CSS blur operate on the full filter canvas.
            let horizontal = Self.blurBoxWidths(deviation.width * scaleX)
            let vertical = Self.blurBoxWidths(deviation.height * scaleY)
            guard zip(horizontal, vertical).contains(where: { $0 > 1 || $1 > 1 }) else { return image }
            guard let first = bitmap(), let second = bitmap(), let firstData = first.data, let secondData = second.data else { return nil }
            first.draw(image, in: pixels)
            var input = vImage_Buffer(data: firstData, height: vImagePixelCount(height),
                                      width: vImagePixelCount(width), rowBytes: first.bytesPerRow)
            var output = vImage_Buffer(data: secondData, height: vImagePixelCount(height),
                                       width: vImagePixelCount(width), rowBytes: second.bytesPerRow)
            let transparent: [UInt8] = [0, 0, 0, 0]
            for (x, y) in zip(horizontal, vertical) {
                guard x > 1 || y > 1 else { continue }
                let error = vImageBoxConvolve_ARGB8888(&input, &output, nil, 0, 0, UInt32(y), UInt32(x),
                                                       transparent, vImage_Flags(kvImageBackgroundColorFill))
                guard error == kvImageNoError else { return nil }
                swap(&input, &output)
            }
            return (input.data == firstData ? first : second).makeImage()
        }
    }

    private let scope: ReaderEPUBSVGResources.Scope
    private let resources: ReaderEPUBSVGResources?
    private var definitions: [ReaderEPUBReference: Lookup] = [:]

    init(chapter: ReaderEPUBChapter, css: ReaderEPUBCSS, children: [[Int]: [Element]], resources: ReaderEPUBSVGResources? = nil) {
        scope = .init(chapter: chapter, css: css, children: children)
        self.resources = resources
    }

    static func usesFilter(_ value: String?) -> Bool {
        value.map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() != "none" } ?? false
    }

    func supports(_ value: String?) -> Bool {
        !Self.usesFilter(value) || effects(value, em: 16, color: nil) != nil
    }

    func applies(_ value: String?) -> Bool {
        effects(value, em: 16, color: nil)?.isEmpty == false
    }

    func plan(for value: String?, bounds: CGRect, ink: CGRect? = nil, viewport: CGSize,
              transform: CGAffineTransform, clip: CGRect, em: CGFloat = 16, color: CGColor? = nil,
              loadImage: LoadImage) throws -> Plan? {
        guard let effects = effects(value, em: em, color: color), !effects.isEmpty else { return nil }
        var previous = ink ?? bounds
        var passes: [Plan.Pass] = []
        for effect in effects {
            let pass: Plan.Pass
            switch effect {
            case .reference(let filter):
                pass = try Self.pass(for: filter, bounds: bounds, viewport: viewport, loadImage: loadImage)
            case .function(let operation):
                let region = Self.functionBounds(operation, input: previous)
                let step = Plan.Step(operation: operation, inputs: [.graphic], linearRGB: false, artwork: nil) { _ in region }
                pass = Plan.Pass(region: region, steps: [step], linearRGB: false)
            }
            previous = pass.region
            passes.append(pass)
        }
        let region = passes.reduce(CGRect.null) { $0.union($1.region) }
        let determinant = transform.a * transform.d - transform.b * transform.c
        let valid = !previous.isEmpty && determinant.isFinite && determinant != 0
        let output = valid ? previous.applying(transform).intersection(clip) : .null
        return Plan(region: region, transform: transform, passes: passes, bounds: output)
    }

    private static func pass(for filter: Definition, bounds: CGRect, viewport: CGSize,
                             loadImage: LoadImage) throws -> Plan.Pass {
        let sheet = CGRect(origin: .zero, size: viewport)
        let basis = filter.units == .objectBoundingBox ? bounds : sheet
        let defaultRegion = basis.insetBy(dx: -0.1 * basis.width, dy: -0.1 * basis.height)
        let region = basis.isEmpty ? .null : filter.region.resolve(in: basis, units: filter.units, defaults: defaultRegion)
        let primitiveBasis = filter.primitiveUnits == .objectBoundingBox ? bounds : sheet
        func dimensions(_ size: CGSize) -> CGSize {
            guard filter.primitiveUnits == .objectBoundingBox else { return size }
            guard !bounds.isNull else { return .zero }
            return CGSize(width: size.width * bounds.width, height: size.height * bounds.height)
        }
        let steps = try filter.primitives.map { item -> Plan.Step in
            let stepRegion: (CGRect) -> CGRect = {
                item.region.resolve(in: primitiveBasis.isNull ? .zero : primitiveBasis,
                                    units: filter.primitiveUnits, defaults: $0)
            }
            let operation: Operation
            switch item.operation {
            case .blur(let size): operation = .blur(dimensions(size))
            case let .gaussianBlur(size, edge): operation = .gaussianBlur(dimensions(size), edge)
            case .convolution(var kernel):
                kernel.spacing = kernel.spacing.map(dimensions)
                operation = .convolution(kernel)
            case .lighting(var light):
                if filter.primitiveUnits == .objectBoundingBox { light.objectBounds = bounds }
                operation = .lighting(light)
            case let .morphology(radius, dilates):
                operation = .morphology(radius: dimensions(radius), dilates: dilates)
            case let .displacement(scale, horizontal, vertical):
                operation = .displacement(scale: dimensions(scale), horizontal: horizontal, vertical: vertical)
            case .turbulence(var noise):
                if filter.primitiveUnits == .objectBoundingBox {
                    noise.frequency = bounds.isEmpty ? .zero
                        : CGSize(width: noise.frequency.width / bounds.width, height: noise.frequency.height / bounds.height)
                    noise.origin = bounds.isNull ? .zero : bounds.origin
                }
                operation = .turbulence(noise)
            case .offset(let size): operation = .offset(dimensions(size))
            case let .shadow(offset, deviation, color):
                operation = .shadow(offset: dimensions(offset), deviation: dimensions(deviation), color: color)
            default: operation = item.operation
            }
            let artwork: ImageArtwork?
            if case .image(let reference?) = operation, !region.isEmpty, !primitiveBasis.isEmpty {
                let frame = stepRegion(region)
                if frame.intersects(region) {
                    let usesBounds = filter.primitiveUnits == .objectBoundingBox
                    let imageViewport = usesBounds ? CGSize(width: 1, height: 1) : viewport
                    let map = usesBounds ? CGAffineTransform(a: bounds.width, b: 0, c: 0, d: bounds.height,
                                                              tx: bounds.minX, ty: bounds.minY) : .identity
                    artwork = try loadImage(reference, frame, imageViewport, map)
                } else { artwork = nil }
            } else {
                artwork = nil
            }
            return Plan.Step(operation: operation, inputs: item.inputs, linearRGB: item.linearRGB, artwork: artwork, region: stepRegion)
        }
        return Plan.Pass(region: region, steps: steps, linearRGB: filter.linearRGB)
    }

    private static func functionBounds(_ operation: Operation, input: CGRect) -> CGRect {
        guard !input.isEmpty else { return .null }
        switch operation {
        case .blur(let deviation):
            return input.insetBy(dx: -3 * deviation.width, dy: -3 * deviation.height)
        case let .shadow(offset, deviation, _):
            let shadow = input.offsetBy(dx: offset.width, dy: offset.height)
                .insetBy(dx: -3 * deviation.width, dy: -3 * deviation.height)
            return input.union(shadow)
        default:
            return input
        }
    }

    private func effects(_ value: String?, em: CGFloat, color: CGColor?) -> [Effect]? {
        guard let value, Self.usesFilter(value) else { return [] }
        guard value.utf8.count <= 16_384 else { return nil }
        var remaining = value.drop(while: \.isWhitespace)
        var count = 0
        var effects: [Effect] = []
        var missingReference = false
        var work = 0
        while !remaining.isEmpty {
            count += 1
            guard count <= 16 else { return nil }
            if let address = ReaderEPUBCSS.address(in: remaining) {
                switch definition(address.url) {
                case .missing:
                    missingReference = true
                case .unsupported:
                    return nil
                case .definition(let filter):
                    effects.append(.reference(filter))
                    work += max(1, filter.primitives.count)
                }
                remaining = address.rest
            } else {
                guard let function = ReaderEPUBCSS.filterFunction(in: remaining),
                      let operation = Self.cssOperation(function.name, arguments: function.arguments, em: em, color: color) else { return nil }
                effects.append(.function(operation))
                work += 1
                remaining = function.rest
            }
            guard work <= 64 else { return nil }
            remaining = remaining.drop(while: \.isWhitespace)
        }
        return missingReference ? [] : effects
    }

    private static func cssOperation(_ name: String, arguments: Substring, em: CGFloat, color: CGColor?) -> Operation? {
        let argument = arguments.trimmingCharacters(in: .whitespacesAndNewlines)
        switch name {
        case "blur":
            guard let radius = argument.isEmpty ? 0 : cssLength(argument, em: em), radius >= 0 else { return nil }
            return .blur(CGSize(width: radius, height: radius))
        case "drop-shadow":
            return cssShadow(arguments, em: em, color: color)
        case "opacity":
            let amount = argument.isEmpty ? 1 : ReaderEPUBCSSMeasurement.numberOrPercentage(argument, nonnegative: true)
            guard let amount else { return nil }
            return .transfer([.identity, .identity, .identity, .linear(slope: Float(min(1, amount)), intercept: 0)])
        case "hue-rotate":
            guard let angle = cssDegrees(argument) else { return nil }
            return colorMatrix(["type": "hueRotate", "values": String(Double(angle))])
        default:
            let percentage = argument.hasSuffix("%")
            let digits = percentage ? String(argument.dropLast()) : argument
            guard let parsed = argument.isEmpty ? 1 : number(digits), parsed >= 0 else { return nil }
            let amount = Float(parsed / (percentage ? 100 : 1))
            switch name {
            case "brightness":
                return rgbTransfer(slope: amount, intercept: 0)
            case "contrast":
                return rgbTransfer(slope: amount, intercept: (1 - amount) / 2)
            case "invert":
                let fraction = min(1, amount)
                return rgbTransfer(slope: 1 - 2 * fraction, intercept: fraction)
            case "grayscale":
                let luma: SIMD4<Float> = SIMD4(0.2126, 0.7152, 0.0722, 0)
                return cssMatrix(red: luma, green: luma, blue: luma, amount: min(1, amount))
            case "sepia":
                return cssMatrix(red: SIMD4(0.393, 0.769, 0.189, 0), green: SIMD4(0.349, 0.686, 0.168, 0),
                                 blue: SIMD4(0.272, 0.534, 0.131, 0), amount: min(1, amount))
            case "saturate":
                return colorMatrix(["type": "saturate", "values": String(amount)])
            default:
                return nil
            }
        }
    }

    private static func rgbTransfer(slope: Float, intercept: Float) -> Operation {
        let transfer = Transfer.linear(slope: slope, intercept: intercept)
        return .transfer([transfer, transfer, transfer, .identity])
    }

    private static func cssMatrix(red: SIMD4<Float>, green: SIMD4<Float>, blue: SIMD4<Float>, amount: Float) -> Operation {
        let useInput = 1 - amount
        let rows = [red * amount + SIMD4(useInput, 0, 0, 0), green * amount + SIMD4(0, useInput, 0, 0),
                    blue * amount + SIMD4(0, 0, useInput, 0), SIMD4<Float>(0, 0, 0, 1)]
        return .colorMatrix(simd_float4x4(rows: rows), bias: .zero)
    }

    private static func cssLength(_ source: String, em: CGFloat) -> CGFloat? {
        if number(source) == 0 { return 0 }
        let lower = source.lowercased()
        let units: [(String, CGFloat)] = [("rem", 16), ("em", em), ("px", 1), ("pt", 4.0 / 3), ("pc", 16),
                                         ("in", 96), ("cm", 96 / 2.54), ("mm", 96 / 25.4), ("q", 96 / 101.6)]
        guard let unit = units.first(where: { lower.hasSuffix($0.0) }),
              let magnitude = number(String(lower.dropLast(unit.0.count))) else { return nil }
        let length = magnitude * unit.1
        return length.isFinite && abs(length) <= 32_768 ? length : nil
    }

    private static func cssDegrees(_ source: String) -> CGFloat? {
        if source.isEmpty || number(source) == 0 { return 0 }
        let lower = source.lowercased()
        let units: [(String, CGFloat)] = [("grad", 0.9), ("rad", 180 / .pi), ("deg", 1), ("turn", 360)]
        guard let unit = units.first(where: { lower.hasSuffix($0.0) }),
              let magnitude = number(String(lower.dropLast(unit.0.count))) else { return nil }
        return (magnitude * unit.1).truncatingRemainder(dividingBy: 360)
    }

    private static func cssShadow(_ source: Substring, em: CGFloat, color: CGColor?) -> Operation? {
        let current = color ?? CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 1)
        var lengths: [CGFloat] = []
        var paint: CGColor?
        for word in ReaderEPUBCSS.words(in: source) {
            let token = String(word)
            if let length = cssLength(token, em: em) {
                lengths.append(length)
            } else if paint == nil {
                paint = ReaderEPUBCSSColor.isCurrent(token) ? current : ReaderEPUBCSSColor.resolve(token)
                guard paint != nil else { return nil }
            } else { return nil }
        }
        guard (2...3).contains(lengths.count) else { return nil }
        let radius = lengths.count == 3 ? lengths[2] : 0
        guard radius >= 0 else { return nil }
        return .shadow(offset: CGSize(width: lengths[0], height: lengths[1]),
                       deviation: CGSize(width: radius, height: radius), color: paint ?? current)
    }

    private func filter(at reference: ReaderEPUBReference) -> (ReaderEPUBSVGResources.Scope, Element)? {
        let origin: ReaderEPUBSVGResources.Scope
        if reference.path == scope.chapter.reference.path {
            origin = scope
        } else {
            guard let document = try? resources?.document(for: reference) else { return nil }
            origin = document.scope
        }
        guard let fragment = reference.fragment, let element = origin.chapter.element(withFragment: fragment),
              element.name == "filter", element.namespace == ReaderEPUBMarkup.svgNamespace else { return nil }
        return (origin, element)
    }

    private func definition(_ address: String) -> Lookup {
        guard let reference = ReaderEPUBReference(href: address, from: scope.chapter.reference.path),
              reference.fragment != nil else { return .missing }
        if let cached = definitions[reference] { return cached }
        let result = resolve(reference)
        if !Task.isCancelled { definitions[reference] = result }
        return result
    }

    private func resolve(_ reference: ReaderEPUBReference) -> Lookup {
        guard let (origin, root) = filter(at: reference) else { return .missing }
        var current = reference
        var scope = origin
        var element = root
        var primitiveSource: (scope: ReaderEPUBSVGResources.Scope, element: Element)?
        var attributes: [String: String] = [:]
        var visited: Set<ReaderEPUBReference> = []
        let lengths = ["x", "y", "width", "height"]
        while true {
            guard !Task.isCancelled, visited.count < 16, visited.insert(current).inserted else { return .missing }
            let properties = scope.properties(of: element)
            for key in lengths where attributes[key] == nil { attributes[key] = properties[key] }
            for key in ["filterUnits", "primitiveUnits"] where attributes[key] == nil {
                attributes[key] = element.attributes[key] ?? element.attributes[key.lowercased()]
            }
            if primitiveSource == nil, scope.children[element.path, default: []].contains(where: { !Self.descriptive($0) }) {
                primitiveSource = (scope, element)
            }
            guard let href = element.attributes["href"] else { break }
            guard let next = ReaderEPUBReference(href: href, from: current.path),
                  current.path == self.scope.chapter.reference.path || next.path == current.path,
                  let (nextScope, nextFilter) = self.filter(at: next) else { return .missing }
            current = next
            scope = nextScope
            element = nextFilter
        }
        let source = primitiveSource ?? (origin, root)
        guard let definition = parse(source.element, in: source.scope, attributes: attributes) else { return .unsupported }
        return .definition(definition)
    }

    private func parse(_ element: Element, in scope: ReaderEPUBSVGResources.Scope, attributes: [String: String]) -> Definition? {
        var style = scope.properties(of: element)
        for key in ["color-interpolation-filters", "color"]
            where style[key] == nil || style[key] == "inherit" || ReaderEPUBCSSColor.isCurrent(style[key]) {
            style[key] = (0..<element.path.count).reversed().lazy
                .compactMap { scope.chapter.element(at: Array(element.path.prefix($0))) }
                .compactMap { scope.properties(of: $0)[key] }
                .first { $0 != "inherit" && !ReaderEPUBCSSColor.isCurrent($0) }
        }
        guard let units = Units(rawValue: attributes["filterUnits"] ?? "objectBoundingBox"),
              let primitiveUnits = Units(rawValue: attributes["primitiveUnits"] ?? "userSpaceOnUse"),
              let region = Region(attributes, units: units) else { return nil }

        var primitives: [Primitive] = []
        var names: [String: Int] = [:]
        let colorSpace = style["color-interpolation-filters"] ?? "linearRGB"
        guard ["linearRGB", "sRGB", "auto"].contains(colorSpace) else { return nil }
        func input(_ name: String?) -> Input? {
            let name = name?.trimmingCharacters(in: .whitespacesAndNewlines)
            switch name {
            case nil: return primitives.isEmpty ? .graphic : .result(primitives.count - 1)
            case "SourceGraphic": return .graphic
            case "SourceAlpha": return .alpha
            default: return name.flatMap { names[$0].map(Input.result) }
            }
        }
        for child in scope.children[element.path, default: []] where !Self.descriptive(child) {
            guard primitives.count < 24, child.namespace == ReaderEPUBMarkup.svgNamespace else { return nil }
            let values = scope.properties(of: child)
            let stepColorSpace = values["color-interpolation-filters"] ?? "inherit"
            guard let region = Region(values, units: primitiveUnits),
                  ["inherit", "linearRGB", "sRGB", "auto"].contains(stepColorSpace) else { return nil }
            let operation: Operation
            var inputs: [Input]
            let descendants = scope.children[child.path, default: []].filter { !Self.descriptive($0) }
            if child.name == "feflood" {
                guard let color = Self.floodColor(values, inherited: style) else { return nil }
                operation = .flood(color)
                inputs = []
            } else if child.name == "feimage" {
                let href = child.attributes["href"]?.trimmingCharacters(in: .whitespacesAndNewlines)
                let aspect = values["preserveAspectRatio"] ?? values["preserveaspectratio"]
                let reference = href.flatMap { value in
                    value.isEmpty || value.utf8.count > 8192 ? nil : ImageReference(href: value, origin: scope, aspectRatio: aspect)
                }
                operation = .image(reference)
                inputs = []
            } else if child.name == "feturbulence" {
                guard let noise = Self.noise(values) else { return nil }
                operation = .turbulence(noise)
                inputs = []
            } else if child.name == "femerge" {
                guard descendants.count <= 24, descendants.allSatisfy({
                    $0.name == "femergenode" && scope.children[$0.path, default: []].allSatisfy(Self.descriptive)
                }) else { return nil }
                inputs = descendants.compactMap { input(scope.properties(of: $0)["in"]) }
                guard inputs.count == descendants.count else { return nil }
                operation = .merge
            } else {
                guard let source = input(values["in"]) else { return nil }
                inputs = [source]
                switch child.name {
                case "feconvolvematrix":
                    operation = Self.convolution(values)
                case "fediffuselighting", "fespecularlighting":
                    guard let light = Self.lighting(values, inherited: style, specular: child.name == "fespecularlighting",
                                                    descendants: descendants, in: scope) else { return nil }
                    operation = .lighting(light)
                case "fetile":
                    operation = .tile
                case "fegaussianblur":
                    guard let edge = RasterEdge(rawValue: values["edgeMode"] ?? values["edgemode"] ?? "none"),
                          let deviation = Self.deviation(values["stdDeviation"] ?? values["stddeviation"], defaultValue: 0) else { return nil }
                    operation = .gaussianBlur(deviation, edge)
                case "femorphology":
                    let mode = values["operator"] ?? "erode"
                    guard mode == "erode" || mode == "dilate",
                          let radius = Self.sizePair(values["radius"], defaultValue: 0) else { return nil }
                    operation = .morphology(radius: radius, dilates: mode == "dilate")
                case "fedisplacementmap":
                    guard let other = input(values["in2"]),
                          let scale = Self.number(values["scale"] ?? "0"),
                          let horizontal = Channel(values["xChannelSelector"] ?? values["xchannelselector"] ?? "A"),
                          let vertical = Channel(values["yChannelSelector"] ?? values["ychannelselector"] ?? "A") else { return nil }
                    inputs.append(other)
                    operation = .displacement(scale: CGSize(width: scale, height: scale), horizontal: horizontal, vertical: vertical)
                case "feoffset":
                    guard let offset = Self.offset(values, defaultValue: 0) else { return nil }
                    operation = .offset(offset)
                case "fecomposite":
                    let modes: [String: CGBlendMode] = ["over": .normal, "in": .sourceIn, "out": .sourceOut,
                                                        "atop": .sourceAtop, "xor": .xor, "lighter": .plusLighter]
                    guard let other = input(values["in2"]) else { return nil }
                    inputs.append(other)
                    let method = values["operator"] ?? "over"
                    if method == "arithmetic" {
                        guard let k = Self.arithmetic(values) else { return nil }
                        operation = .arithmetic(k)
                    } else {
                        guard let mode = modes[method] else { return nil }
                        operation = .composite(mode)
                    }
                case "feblend":
                    guard let other = input(values["in2"]),
                          let mode = ReaderEPUBCSS.blendMode(values["mode"] ?? "normal") else { return nil }
                    inputs.append(other)
                    operation = .composite(mode)
                case "fecolormatrix":
                    guard let transform = Self.colorMatrix(values) else { return nil }
                    operation = transform
                case "fecomponenttransfer":
                    guard let transfers = componentTransfer(descendants) else { return nil }
                    operation = .transfer(transfers)
                case "fedropshadow":
                    guard let offset = Self.offset(values, defaultValue: 2),
                          let deviation = Self.deviation(values["stdDeviation"] ?? values["stddeviation"], defaultValue: 2),
                          let color = Self.floodColor(values, inherited: style) else { return nil }
                    operation = .shadow(offset: offset, deviation: deviation, color: color)
                default: return nil
                }
            }
            guard ["femerge", "fecomponenttransfer", "fediffuselighting", "fespecularlighting"].contains(child.name)
                || descendants.isEmpty else { return nil }
            if let result = values["result"]?.trimmingCharacters(in: .whitespacesAndNewlines),
               !result.isEmpty, result != "SourceGraphic", result != "SourceAlpha" { names[result] = primitives.count }
            let effectiveColorSpace = stepColorSpace == "inherit" ? colorSpace : stepColorSpace
            primitives.append(Primitive(operation: operation, inputs: inputs, region: region,
                                        linearRGB: effectiveColorSpace != "sRGB"))
        }
        return Definition(units: units, primitiveUnits: primitiveUnits, region: region, primitives: primitives, linearRGB: colorSpace != "sRGB")
    }

    private static func arithmetic(_ values: [String: String]) -> SIMD4<Float>? {
        let terms = ["k1", "k2", "k3", "k4"].compactMap { number(values[$0] ?? "0").map(Float.init) }
        guard terms.count == 4 else { return nil }
        return SIMD4(terms[0], terms[1], terms[2], terms[3])
    }

    private static func convolution(_ values: [String: String]) -> Operation {
        guard let order = sizePair(values["order"], defaultValue: 3),
              (1...256).contains(order.width), (1...256).contains(order.height) else { return .passthrough }
        let columns = Int(order.width), rows = Int(order.height)
        let count = columns * rows
        func target(_ name: String, _ count: Int) -> Int? {
            guard let value = values[name] ?? values[name.lowercased()] else { return count / 2 }
            return Int(value.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { (0..<count).contains($0) ? $0 : nil }
        }
        let preserve = values["preserveAlpha"] ?? values["preservealpha"] ?? "false"
        guard count <= 256, let matrix = numbers(values["kernelMatrix"] ?? values["kernelmatrix"], limit: count),
              matrix.count == count, let targetX = target("targetX", columns), let targetY = target("targetY", rows),
              let edge = RasterEdge(rawValue: values["edgeMode"] ?? values["edgemode"] ?? "duplicate"),
              let bias = number(values["bias"] ?? "0"), let divisor = number(values["divisor"] ?? "0"),
              preserve == "true" || preserve == "false" else { return .passthrough }
        let sum = matrix.reduce(0, +)
        let denominator = divisor == 0 ? (sum == 0 ? 1 : sum) : Float(divisor)
        // Applying the authored matrix as a convolution reverses both its rows and columns.
        let taps: [Convolution.Tap] = matrix.reversed().enumerated().compactMap { index, coefficient in
            coefficient == 0 ? nil : .init(column: index % columns, row: index / columns, weight: coefficient / denominator)
        }
        guard taps.allSatisfy({ $0.weight.isFinite }) else { return .passthrough }
        let size = sizePair(values["kernelUnitLength"] ?? values["kernelunitlength"], defaultValue: 0)
        let spacing = size.flatMap { $0.width > 0 && $0.height > 0 ? $0 : nil }
        return .convolution(.init(columns: columns, rows: rows, targetX: targetX, targetY: targetY, taps: taps,
                                  bias: Float(bias), edge: edge, preserveAlpha: preserve == "true", spacing: spacing))
    }

    private static func lighting(_ values: [String: String], inherited: [String: String], specular: Bool,
                                 descendants: [Element], in scope: ReaderEPUBSVGResources.Scope) -> Lighting? {
        let constantKey = specular ? "specularConstant" : "diffuseConstant"
        guard descendants.count == 1, let node = descendants.first, node.namespace == ReaderEPUBMarkup.svgNamespace,
              scope.children[node.path, default: []].allSatisfy(Self.descriptive),
              let surface = number(values["surfaceScale"] ?? values["surfacescale"] ?? "1"),
              let constant = number(values[constantKey] ?? values[constantKey.lowercased()] ?? "1"), constant >= 0
        else { return nil }
        let exponent: Double?
        if specular {
            guard let value = number(values["specularExponent"] ?? values["specularexponent"] ?? "1") else { return nil }
            exponent = min(128, max(1, Double(value)))
        } else {
            exponent = nil
        }
        let spacing: CGSize?
        if let length = values["kernelUnitLength"] ?? values["kernelunitlength"] {
            guard let size = sizePair(length, defaultValue: 0) else { return nil }
            spacing = size.width > 0 && size.height > 0 ? size : nil
        } else {
            spacing = nil
        }
        var paint = values["lighting-color"] ?? "white"
        if paint == "inherit" { paint = inherited["lighting-color"] ?? "white" }
        let color = ReaderEPUBCSSColor.isCurrent(paint)
            ? ReaderEPUBCSSColor.resolve(values["color"]) ?? ReaderEPUBCSSColor.resolve(inherited["color"]) ?? CGColor(gray: 0, alpha: 1)
            : ReaderEPUBCSSColor.resolve(paint)
        guard let color, let source = lightSource(node) else { return nil }
        return Lighting(source: source, color: color, surfaceScale: Double(surface), constant: Double(constant),
                        specularExponent: exponent, spacing: spacing)
    }

    private static func lightSource(_ node: Element) -> Lighting.Source? {
        let values = node.attributes
        func component(_ key: String, default fallback: String = "0") -> Double? {
            number(values[key] ?? values[key.lowercased()] ?? fallback).map { Double($0) }
        }
        if node.name == "fedistantlight" {
            guard let azimuth = component("azimuth"), let elevation = component("elevation") else { return nil }
            let a = azimuth * Double.pi / 180
            let e = elevation * Double.pi / 180
            return .distant(SIMD3(cos(a) * cos(e), sin(a) * cos(e), sin(e)))
        }
        guard let x = component("x"), let y = component("y"), let z = component("z") else { return nil }
        let position = SIMD3(x, y, z)
        if node.name == "fepointlight" { return .point(position) }
        guard node.name == "fespotlight",
              let targetX = component("pointsAtX"), let targetY = component("pointsAtY"), let targetZ = component("pointsAtZ"),
              let exponent = component("specularExponent", default: "1"),
              let angle = component("limitingConeAngle", default: "90") else { return nil }
        let axis = Lighting.normalized(SIMD3(targetX, targetY, targetZ) - position)
        return .spot(position: position, axis: axis, exponent: min(128, max(0, exponent)),
                     cutoff: cos(min(90, max(0, angle)) * Double.pi / 180))
    }

    private static func colorMatrix(_ properties: [String: String]) -> Operation? {
        let type = properties["type"] ?? "matrix"
        if type == "luminanceToAlpha" {
            let weights: SIMD4<Float> = SIMD4(0.2126, 0.7152, 0.0722, 0)
            return .colorMatrix(simd_float4x4(rows: [.zero, .zero, .zero, weights]), bias: .zero)
        }
        guard let values = numbers(properties["values"], limit: 256) else { return nil }
        let identity: Operation = .colorMatrix(matrix_identity_float4x4, bias: .zero)
        if type == "matrix" {
            guard values.count == 20 else { return identity }
            func row(at index: Int) -> SIMD4<Float> {
                SIMD4(values[index], values[index + 1], values[index + 2], values[index + 3])
            }
            let matrix = simd_float4x4(rows: [row(at: 0), row(at: 5), row(at: 10), row(at: 15)])
            return .colorMatrix(matrix, bias: SIMD4(values[4], values[9], values[14], values[19]))
        }
        let red: SIMD4<Float> = SIMD4(1, 0, 0, 0)
        let green: SIMD4<Float> = SIMD4(0, 1, 0, 0)
        let blue: SIMD4<Float> = SIMD4(0, 0, 1, 0)
        let alpha: SIMD4<Float> = SIMD4(0, 0, 0, 1)
        let luminance: SIMD4<Float> = SIMD4(0.213, 0.715, 0.072, 0)
        switch type {
        case "saturate":
            guard values.count == 1 else { return identity }
            let amount = values[0]
            let constant = luminance * (1 - amount)
            return .colorMatrix(simd_float4x4(rows: [constant + red * amount, constant + green * amount,
                                                    constant + blue * amount, alpha]), bias: .zero)
        case "hueRotate", "huerotate":
            guard values.count == 1 else { return identity }
            let angle = values[0].truncatingRemainder(dividingBy: 360) * .pi / 180
            let cosine = cos(angle)
            let sine = sin(angle)
            let constant = luminance * (1 - cosine)
            // The sine terms rotate on the luminance plane in the SVG hue matrix.
            let r = constant + red * cosine + SIMD4(-0.213, -0.715, 0.928, 0) * sine
            let g = constant + green * cosine + SIMD4(0.143, 0.140, -0.283, 0) * sine
            let b = constant + blue * cosine + SIMD4(-0.787, 0.715, 0.072, 0) * sine
            return .colorMatrix(simd_float4x4(rows: [r, g, b, alpha]), bias: .zero)
        default:
            return nil
        }
    }

    private func componentTransfer(_ children: [Element]) -> [Transfer]? {
        let channelForName = ["fefuncr": 0, "fefuncg": 1, "fefuncb": 2, "fefunca": 3]
        var functions = Array(repeating: Transfer.identity, count: 4)
        guard children.count <= 32 else { return nil }
        for child in children {
            guard child.namespace == ReaderEPUBMarkup.svgNamespace, let channel = channelForName[child.name],
                  scope.children[child.path, default: []].allSatisfy(Self.descriptive),
                  let function = Self.transfer(scope.properties(of: child)) else { return nil }
            functions[channel] = function
        }
        return functions
    }

    private static func transfer(_ values: [String: String]) -> Transfer? {
        switch values["type"] ?? "identity" {
        case "identity":
            return .identity
        case "table", "discrete":
            guard let entries = numbers(values["tableValues"] ?? values["tablevalues"], limit: 256) else { return nil }
            guard !entries.isEmpty else { return .identity }
            return values["type"] == "table" ? .table(entries) : .discrete(entries)
        case "linear":
            guard let slope = number(values["slope"] ?? "1"), let intercept = number(values["intercept"] ?? "0") else { return nil }
            return .linear(slope: Float(slope), intercept: Float(intercept))
        case "gamma":
            guard let amplitude = number(values["amplitude"] ?? "1"), let exponent = number(values["exponent"] ?? "1"),
                  let offset = number(values["offset"] ?? "0") else { return nil }
            return .gamma(amplitude: Float(amplitude), exponent: Float(exponent), offset: Float(offset))
        default:
            return nil
        }
    }

    private static func numbers(_ value: String?, limit: Int) -> [Float]? {
        guard let value else { return [] }
        guard value.utf8.count <= 16_384 else { return nil }
        let tokens = value.split(whereSeparator: { $0.isWhitespace || $0 == "," })
        guard tokens.count <= limit else { return nil }
        let values = tokens.compactMap { number(String($0)).map(Float.init) }
        return values.count == tokens.count ? values : nil
    }

    private static func descriptive(_ child: Element) -> Bool {
        ["title", "desc", "metadata"].contains(child.name)
    }

    private static func number(_ value: String) -> CGFloat? {
        guard let number = Double(value.trimmingCharacters(in: .whitespacesAndNewlines)),
              number.isFinite, abs(number) <= 32_768 else { return nil }
        return CGFloat(number)
    }

    private static func deviation(_ value: String?, defaultValue: CGFloat) -> CGSize? {
        guard let result = sizePair(value, defaultValue: defaultValue), result.width >= 0, result.height >= 0 else { return nil }
        return result
    }

    private static func sizePair(_ value: String?, defaultValue: CGFloat) -> CGSize? {
        guard let value else { return CGSize(width: defaultValue, height: defaultValue) }
        let parts = value.split(whereSeparator: { $0.isWhitespace || $0 == "," })
        guard (1...2).contains(parts.count), let first = parts.first, let last = parts.last,
              let width = number(String(first)), let height = number(String(last)) else { return nil }
        return CGSize(width: width, height: height)
    }

    private static func offset(_ values: [String: String], defaultValue: CGFloat) -> CGSize? {
        guard let width = number(values["dx"] ?? String(Double(defaultValue))),
              let height = number(values["dy"] ?? String(Double(defaultValue))) else { return nil }
        return CGSize(width: width, height: height)
    }

    private static func noise(_ values: [String: String]) -> Noise? {
        let type = values["type"] ?? "turbulence"
        let mode = values["stitchTiles"] ?? values["stitchtiles"] ?? "noStitch"
        let octaves = values["numOctaves"] ?? values["numoctaves"] ?? "1"
        guard ["turbulence", "fractalNoise"].contains(type), ["noStitch", "stitch"].contains(mode),
              let frequency = sizePair(values["baseFrequency"] ?? values["basefrequency"], defaultValue: 0),
              frequency.width >= 0, frequency.height >= 0,
              let count = Int(octaves.trimmingCharacters(in: .whitespacesAndNewlines)), count >= 0,
              let value = Double((values["seed"] ?? "0").trimmingCharacters(in: .whitespacesAndNewlines)),
              value.isFinite else { return nil }
        let integer = value.rounded(.towardZero)
        let seed = integer <= 0 ? Int64(integer.truncatingRemainder(dividingBy: 2_147_483_646))
            : Int64(min(2_147_483_646, integer))
        return Noise(frequency: frequency, seed: seed, octaves: count, fractal: type == "fractalNoise", stitches: mode == "stitch")
    }

    private static func floodColor(_ values: [String: String], inherited: [String: String]) -> CGColor? {
        let paint = values["flood-color"] ?? "black"
        let color = ReaderEPUBCSSColor.isCurrent(paint)
            ? ReaderEPUBCSSColor.resolve(values["color"]) ?? ReaderEPUBCSSColor.resolve(inherited["color"]) ?? CGColor(gray: 0, alpha: 1)
            : ReaderEPUBCSSColor.resolve(paint)
        let inheritedOpacity = ReaderEPUBFixedPage.svgOpacity(inherited["flood-opacity"], inheriting: 1) ?? 1
        guard let color, let opacity = ReaderEPUBFixedPage.svgOpacity(values["flood-opacity"], inheriting: inheritedOpacity)
        else { return nil }
        return color.copy(alpha: color.alpha * opacity)
    }
}
