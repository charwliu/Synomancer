import MVGCG
import CoreGraphics
import Foundation
import EBookLayout
import GraphicsCore
import GraphicsCoreCG

extension RGBColor.Space {
    var systemSpace: CGColorSpace? {
        let name: CFString = switch self {
        case .sRGB: CGColorSpace.sRGB
        case .extendedSRGB: CGColorSpace.extendedSRGB
        case .linearSRGB: CGColorSpace.linearSRGB
        case .displayP3: CGColorSpace.displayP3
        case .linearP3: CGColorSpace.extendedLinearDisplayP3
        }
        return CGColorSpace(name: name)
    }
}

public extension RasterPixels {
    var systemImage: CGImage? {
        guard let provider = CGDataProvider(data: bytes as CFData),
              let target = isMask ? CGColorSpaceCreateDeviceGray() : space.systemSpace else { return nil }
        return CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: isMask ? 8 : 32,
                       bytesPerRow: bytesPerRow, space: target, bitmapInfo: isMask ? [] : SystemCanvas.format,
                       provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
    }

    convenience init?(systemImage: CGImage) {
        let w = systemImage.width, h = systemImage.height
        guard let surface = SystemCanvas.bitmap(w, h, .sRGB), let data = surface.data else { return nil }
        surface.raw.draw(systemImage, in: CGRect(x: 0, y: 0, width: w, height: h))
        self.init(width: w, height: h, bytesPerRow: surface.bytesPerRow,
                  bytes: Data(bytes: data, count: h * surface.bytesPerRow))
    }
}

package final class SystemCanvas: BookCanvas {
    package let raw: CGContext
    let space: RGBColor.Space
    static let format = CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue).union(.byteOrder32Big)
    package init(_ raw: CGContext, space: RGBColor.Space = .sRGB) {
        self.raw = raw
        self.space = space
    }

    static func bitmap(_ width: Int, _ height: Int, _ space: RGBColor.Space) -> SystemCanvas? {
        guard let target = space.systemSpace,
              let bitmap = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                     bytesPerRow: width * 4, space: target, bitmapInfo: format.rawValue) else { return nil }
        return SystemCanvas(bitmap, space: space)
    }

    static func withSurfaces<T>(_ body: () throws -> T) rethrows -> T {
        try EBookSVGReplay.$draw.withValue(EBookSVGReplay.draw ?? { scene, target in
            guard let canvas = target as? SystemCanvas else { return }
            try SVGMetalCanvas.draw(scene, in: canvas.raw)
        }) {
            try BookSurfaces.$factory.withValue({ bitmap($0, $1, $2) }, operation: body)
        }
    }

    package var width: Int { raw.width }
    package var data: UnsafeMutableRawPointer? { raw.data }
    package var bytesPerRow: Int { raw.bytesPerRow }
    package var bookClip: Rect2D { (try? GraphicsCG.rect(raw.boundingBoxOfClipPath)) ?? .null }
    package var bookDevice: Affine2D { (try? GraphicsCG.transform(raw.userSpaceToDeviceSpaceTransform)) ?? .identity }
    package var bookMatrix: Affine2D { (try? GraphicsCG.transform(raw.ctm)) ?? .identity }
    package var interpolationQuality: BookInterpolation {
        get { raw.interpolationQuality == .none ? .none : raw.interpolationQuality == .high ? .high : .low }
        set { raw.interpolationQuality = newValue == .none ? .none : newValue == .high ? .high : .low }
    }
    package func saveGState() { raw.saveGState() }
    package func restoreGState() { raw.restoreGState() }
    package func translateBy(x: Double, y: Double) { raw.translateBy(x: x, y: y) }
    package func scaleBy(x: Double, y: Double) { raw.scaleBy(x: x, y: y) }
    package func concatenate(_ t: Affine2D) { if let m = try? GraphicsCG.transform(t) { raw.concatenate(m) } }
    package func beginPath() { raw.beginPath() }
    package func addPath(_ elements: [PathElement2D]) { if let path = try? GraphicsCG.path(elements) { raw.addPath(path) } }
    package func clip(using rule: FillRule) { raw.clip(using: rule == .evenOdd ? .evenOdd : .winding) }
    package func clip(to rect: Rect2D) { raw.clip(to: rect.cg) }
    package func clip(to rect: Rect2D, mask: RasterPixels) {
        if let image = mask.systemImage { raw.clip(to: rect.cg, mask: image) } else { raw.clip(to: .zero) }
    }
    package func fill(_ rect: Rect2D) { raw.fill(rect.cg) }
    package func fill(_ rects: [Rect2D]) { raw.fill(rects.map(\.cg)) }
    package func clear(_ rect: Rect2D) { raw.clear(rect.cg) }
    package func fillPath(using rule: FillRule) { raw.fillPath(using: rule == .evenOdd ? .evenOdd : .winding) }
    package func setFillColor(_ color: RGBColor) { raw.setFillColor(color.systemColor) }
    package func setStrokeColor(_ color: RGBColor) { raw.setStrokeColor(color.systemColor) }
    package func setLineWidth(_ value: Double) { raw.setLineWidth(value) }
    package func roundJoins() { raw.setLineJoin(.round) }
    package func move(to p: Point2D) { raw.move(to: CGPoint(x: p.x, y: p.y)) }
    package func addLine(to p: Point2D) { raw.addLine(to: CGPoint(x: p.x, y: p.y)) }
    package func strokePath() { raw.strokePath() }
    package func setShouldAntialias(_ enabled: Bool) { raw.setShouldAntialias(enabled) }
    package func setAlpha(_ value: Double) { raw.setAlpha(value) }
    package func setBlendMode(_ mode: BookBlend) {
        let blend: CGBlendMode = switch mode {
        case .normal: .normal
        case .multiply: .multiply
        case .screen: .screen
        case .overlay: .overlay
        case .darken: .darken
        case .lighten: .lighten
        case .colorDodge: .colorDodge
        case .colorBurn: .colorBurn
        case .hardLight: .hardLight
        case .softLight: .softLight
        case .difference: .difference
        case .exclusion: .exclusion
        case .hue: .hue
        case .saturation: .saturation
        case .color: .color
        case .luminosity: .luminosity
        case .plusLighter: .plusLighter
        case .sourceIn: .sourceIn
        case .sourceOut: .sourceOut
        case .sourceAtop: .sourceAtop
        case .xor: .xor
        }
        raw.setBlendMode(blend)
    }
    package func beginTransparencyLayer(in rect: Rect2D) { raw.beginTransparencyLayer(in: rect.cg, auxiliaryInfo: nil) }
    package func endTransparencyLayer() { raw.endTransparencyLayer() }
    package func draw(_ image: RasterPixels, in rect: Rect2D, byTiling: Bool) {
        if let source = image.systemImage { raw.draw(source, in: rect.cg, byTiling: byTiling) }
    }
    package func makeImage() -> RasterPixels? {
        guard let data else { return nil }
        return RasterPixels(width: width, height: raw.height, bytesPerRow: bytesPerRow, space: space,
                            bytes: Data(bytes: data, count: bytesPerRow * raw.height))
    }
    private final class Sampler {
        let sample: BookShading.Sample
        init(_ shading: BookShading) { sample = shading.sample }
    }
    package func drawShading(_ shading: BookShading) {
        guard let space = shading.space.systemSpace else { return }
        let info = Unmanaged.passRetained(Sampler(shading)).toOpaque()
        var callbacks = CGFunctionCallbacks(version: 0, evaluate: { info, input, output in
            let color = Unmanaged<Sampler>.fromOpaque(info!).takeUnretainedValue().sample(input[0])
            for index in 0..<4 { output[index] = color[index] }
        }, releaseInfo: { info in Unmanaged<Sampler>.fromOpaque(info!).release() })
        guard let function = CGFunction(info: info, domainDimension: 1, domain: [0, 1], rangeDimension: 4,
                                        range: [0, 1, 0, 1, 0, 1, 0, 1], callbacks: &callbacks) else {
            Unmanaged<Sampler>.fromOpaque(info).release()
            return
        }
        let start = CGPoint(x: shading.start.x, y: shading.start.y)
        let end = CGPoint(x: shading.end.x, y: shading.end.y)
        let paint: CGShading?
        if let (a, b) = shading.radii {
            paint = CGShading(radialSpace: space, start: start, startRadius: a, end: end, endRadius: b,
                              function: function, extendStart: shading.extendStart, extendEnd: shading.extendEnd)
        } else {
            paint = CGShading(axialSpace: space, start: start, end: end, function: function,
                              extendStart: shading.extendStart, extendEnd: shading.extendEnd)
        }
        if let paint { raw.drawShading(paint) }
    }
}

extension EBookMathLayout {
    public func draw(in context: CGContext, baseline: CGPoint, scale: CGFloat = 1) {
        draw(in: SystemCanvas(context), baseline: .init(x: baseline.x, y: baseline.y), scale: scale)
    }
}
