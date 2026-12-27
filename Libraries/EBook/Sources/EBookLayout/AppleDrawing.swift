import CoreGraphics
import GraphicsCore
import GraphicsCoreCG
import Foundation

extension CGContext {
    var bookClip: Rect2D { (try? GraphicsCG.rect(boundingBoxOfClipPath)) ?? .null }
    var bookDevice: Affine2D { (try? GraphicsCG.transform(userSpaceToDeviceSpaceTransform)) ?? .identity }
    var bookMatrix: Affine2D { (try? GraphicsCG.transform(ctm)) ?? .identity }
    func concatenate(_ m: Affine2D) { if let map = try? GraphicsCG.transform(m) { concatenate(map) } }
    func clip(to rect: Rect2D) { if let box = try? GraphicsCG.rect(rect) { clip(to: box) } }
    func fill(_ rect: Rect2D) { if let box = try? GraphicsCG.rect(rect) { fill(box) } }
    func fill(_ rects: [Rect2D]) { fill(rects.compactMap { try? GraphicsCG.rect($0) }) }
    func clear(_ rect: Rect2D) { if let box = try? GraphicsCG.rect(rect) { clear(box) } }
    func draw(_ image: CGImage, in rect: Rect2D, byTiling: Bool = false) { if let box = try? GraphicsCG.rect(rect) { draw(image, in: box, byTiling: byTiling) } }
    func addPath(_ path: BookPath) { if let p = try? GraphicsCG.path(path.elements) { addPath(p) } }
    func clip(using rule: FillRule) { clip(using: rule == .evenOdd ? CGPathFillRule.evenOdd : .winding) }
    func fillPath(using rule: FillRule) { fillPath(using: rule == .evenOdd ? CGPathFillRule.evenOdd : .winding) }
    func clip(to rect: Rect2D, mask: CGImage) { if let box = try? GraphicsCG.rect(rect) { clip(to: box, mask: mask) } }
    func beginTransparencyLayer(in rect: Rect2D, auxiliaryInfo: CFDictionary?) {
        if let box = try? GraphicsCG.rect(rect) { beginTransparencyLayer(in: box, auxiliaryInfo: auxiliaryInfo) }
    }
}


package extension RGBColor {
    var platformColor: CGColor {
        let name: CFString = switch space {
        case .sRGB: CGColorSpace.sRGB
        case .extendedSRGB: CGColorSpace.extendedSRGB
        case .linearSRGB: CGColorSpace.extendedLinearSRGB
        case .displayP3: CGColorSpace.extendedDisplayP3
        case .linearP3: CGColorSpace.extendedLinearDisplayP3
        }
        if let target = CGColorSpace(name: name),
           let color = CGColor(colorSpace: target, components: channels.indices.map({ CGFloat(channels[$0]) })) {
            return color
        }
        let c = converted(to: .sRGB)?.channels ?? .zero
        return CGColor(srgbRed: c.x, green: c.y, blue: c.z, alpha: alpha)
    }
}

extension CGContext {
    func setFillColor(_ color: RGBColor) { setFillColor(color.platformColor) }
}
