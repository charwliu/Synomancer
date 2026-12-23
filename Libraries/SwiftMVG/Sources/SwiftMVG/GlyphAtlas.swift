import CoreGraphics
import Foundation

/// Offset-independent glyph identity. Integral scrolling reuses the same
/// coverage, while fractional motion, scale, rotation and hinting never alias.
private struct StampKey: Hashable {
    let domain: UUID
    let glyph: GlyphKey
    let linear: SIMD4<Double>
    let phase: Point64
    let raster: TextRasterization
    let aa: TextAntialiasing
}

private struct Stamp {
    let box: CGRect
    let pixels: [UInt8]
    let color: Bool
}

/// Only accessed on the renderer's preparation executor. Prepared pages own
/// immutable copies, so eviction never invalidates already submitted UVs.
final class GlyphAtlasCache {
    private var stamps = [StampKey: Stamp]()
    private var bytes = 0
    private(set) var hits = 0
    private(set) var misses = 0
    private(set) var generation = 0

    func clear() {
        stamps.removeAll()
        bytes = 0
        generation += 1
    }

    fileprivate func stamp(_ key: StampKey, make: () throws -> Stamp) rethrows -> Stamp {
        if let cached = stamps[key] { hits += 1; return cached }
        let stamp = try make()
        misses += 1
        if bytes + stamp.pixels.count > 8 << 20 || stamps.count >= 4096 { clear() }
        stamps[key] = stamp
        bytes += stamp.pixels.count
        return stamp
    }
}

struct GlyphInstance: Sendable {
    var destination: SIMD4<Float>
    let source: SIMD4<Float>
    let tint: SIMD4<Float>
}

struct AtlasPage: Sendable {
    let id: UUID
    let generation: Int
    let width, height: Int
    let pixels: [UInt8]
    let instances: [GlyphInstance]
    let bounds: CGRect
    let color: Bool
    var bufferLength: Int { instances.count * MemoryLayout<GlyphInstance>.stride }
}

final class AtlasBuilder {
    private static let side = 1024
    private var slots = [StampKey: CGPoint]()
    private var uploads = [(Int, Int, Stamp)]()
    private var instances = [GlyphInstance]()
    private var x = 0, y = 0, row = 0, width = 0
    private var bounds = CGRect.null
    private let color: Bool
    private let generation: Int

    init(color: Bool, generation: Int) {
        self.color = color
        self.generation = generation
    }

    fileprivate func add(_ stamp: Stamp, key: StampKey, at box: CGRect, tint: SIMD4<Float>) throws -> Bool {
        guard stamp.color == color, instances.count < 65536 else { return false }
        let w = Int(box.width), h = Int(box.height)
        guard w <= Self.side, h <= Self.side else { throw MVGError.capacityExceeded }
        if slots[key] == nil {
            if x + w > Self.side { y += row; x = 0; row = 0 }
            guard y + h <= Self.side else { return false }
            slots[key] = CGPoint(x: x, y: y)
            uploads.append((x, y, stamp))
            x += w
            width = max(width, x)
            row = max(row, h)
        }
        guard let uv = slots[key] else { throw MVGError.invalidState }
        instances.append(.init(destination: .init(Float(box.minX), Float(box.minY), Float(w), Float(h)),
                               source: .init(Float(uv.x), Float(uv.y), Float(w), Float(h)), tint: tint))
        bounds = bounds.union(box)
        return true
    }

    func freeze(canvas: CGRect) -> AtlasPage {
        let height = y + row
        let cropped = bounds.intersection(canvas)
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        for (left, top, stamp) in uploads {
            let stride = Int(stamp.box.width) * 4
            for line in 0..<Int(stamp.box.height) {
                let dest = ((top + line) * width + left) * 4
                pixels[dest..<(dest + stride)] = stamp.pixels[(line * stride)..<((line + 1) * stride)]
            }
        }
        for i in instances.indices {
            instances[i].destination.x -= Float(cropped.minX)
            instances[i].destination.y -= Float(cropped.minY)
        }
        return .init(id: UUID(), generation: generation, width: width, height: height, pixels: pixels,
                     instances: instances, bounds: cropped, color: color)
    }
}

private extension Geometry64 {
    var cgPath: CGPath {
        let result = CGMutablePath()
        func point(_ p: Point64) -> CGPoint { CGPoint(x: p.x, y: p.y) }
        for element in path {
            switch element {
            case .move(let p): result.move(to: point(p))
            case .line(let p): result.addLine(to: point(p))
            case .quad(let a, let b): result.addQuadCurve(to: point(b), control: point(a))
            case .cubic(let a, let b, let c): result.addCurve(to: point(c), control1: point(a), control2: point(b))
            case .close: result.closeSubpath()
            }
        }
        return result
    }
}

extension PageReplay {
    func flushAtlas() {
        guard let builder = atlasBuilder else { return }
        atlasBuilder = nil
        let page = builder.freeze(canvas: canvas)
        let rect = page.bounds
        scene.fill(.rect(0, 0, Float(rect.width), Float(rect.height)), with: .image(textures.count),
                   transform: .translation(Float(rect.minX), Float(rect.minY)))
        textures.append(.atlas(page))
    }

    func atlasGlyphs(_ run: GlyphRun, brush: Brush, state: GraphicsState, matrix: Matrix64,
                     plan: PagePlan, indices: [Int]?) throws {
        guard case .fill = run.drawingMode, case .solid(let ink) = brush, state.blend == .normal
        else { throw MVGError.unsupportedFeature }
        let resources = plan.recording.resources
        let domain = plan.atlasDomain
        for offset in 0..<(indices?.count ?? run.glyphs.count) {
            try Task.checkCancellation()
            let i = indices?[offset] ?? offset
            let key = GlyphKey(font: run.font, glyph: run.glyphs[i])
            let transform = try matrix.compose(run.placement(at: i)).checked()
            let origin = CGPoint(x: floor(transform.tx), y: floor(transform.ty))
            let phase = Point64(transform.tx - origin.x, transform.ty - origin.y)
            let local = Matrix64(a: transform.a, b: transform.b, c: transform.c, d: transform.d,
                                 tx: phase.x, ty: phase.y)
            let identity = StampKey(domain: domain, glyph: key,
                                    linear: .init(local.a, local.b, local.c, local.d), phase: phase,
                                    raster: options.textRasterization, aa: options.textAntialiasing)
            let outline = plan.outlines[key]
            if outline?.path.isEmpty == true { continue }
            let native = options.textRasterization == .nativeBitmap ? try plan.nativeGlyph(key) : nil
            let bitmap: GlyphBitmap?
            let inkBox: CGRect
            if let native {
                bitmap = nil
                inkBox = native.bounds.applying(local)
            } else if let outline {
                bitmap = nil
                inkBox = outline.bounds.applying(local)
            } else {
                let scale = max(hypot(local.a, local.b), hypot(local.c, local.d))
                guard let em = Int(exactly: ceil(scale)), (1...16384).contains(em) else {
                    throw MVGError.capacityExceeded
                }
                guard let value = try resources.bitmap(font: run.font, glyph: key.glyph, pixelsPerEm: em)
                else { throw MVGError.missingGlyph }
                guard value.boundsInEm.validMVGRect else { throw MVGError.invalidResource }
                bitmap = value
                inkBox = value.boundsInEm.applying(local)
            }
            let box = inkBox.integral.insetBy(dx: -2, dy: -2)
            let dest = box.offsetBy(dx: origin.x, dy: origin.y)
            guard !dest.intersection(canvas).isEmpty else { continue }
            let stamp = try atlasCache.stamp(identity) {
                guard let w = Int(exactly: box.width), let h = Int(exactly: box.height),
                      (1...1024).contains(w), (1...1024).contains(h),
                      let space = CGColorSpace(name: CGColorSpace.sRGB),
                      let context = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8,
                                              bytesPerRow: w * 4, space: space,
                                              bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
                      let data = context.data else { throw MVGError.capacityExceeded }
                context.translateBy(x: -box.minX, y: box.maxY)
                context.scaleBy(x: 1, y: -1)
                context.concatenate(local)
                if let native {
                    native.draw(in: context)
                } else if let outline {
                    context.setFillColor(gray: 1, alpha: 1)
                    context.addPath(outline.cgPath)
                    context.fillPath()
                } else if let bitmap {
                    let image = try bitmapImage(bitmap.image, plan: plan)
                    let rect = bitmap.boundsInEm
                    context.translateBy(x: 0, y: rect.minY + rect.maxY)
                    context.scaleBy(x: 1, y: -1)
                    context.draw(image, in: rect)
                }
                return Stamp(box: box, pixels: Array(UnsafeRawBufferPointer(start: data, count: w * h * 4)),
                             color: native?.color ?? (bitmap?.isColor == true))
            }
            let alpha = state.fill * ink.value.w
            let tint = stamp.color ? SIMD4<Float>(repeating: state.fill)
                : SIMD4(ink.value.x * alpha, ink.value.y * alpha, ink.value.z * alpha, alpha)
            if try atlasBuilder?.add(stamp, key: identity, at: dest, tint: tint) != true {
                flushAtlas()
                let builder = AtlasBuilder(color: stamp.color, generation: atlasCache.generation)
                guard try builder.add(stamp, key: identity, at: dest, tint: tint) else { throw MVGError.capacityExceeded }
                atlasBuilder = builder
            }
        }
    }
}
