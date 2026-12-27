import CoreGraphics
import GraphicsCore
import GraphicsCoreCG
import EBookLayout

public extension RGBColor {
    var systemColor: CGColor {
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

    init(systemColor: CGColor) {
        let color = (try? GraphicsCG.color(systemColor))?.components ?? .zero
        self.init(red: color.x, green: color.y, blue: color.z, alpha: color.w)
    }
}

extension CGContext {
    func setFillColor(_ color: RGBColor) { setFillColor(color.systemColor) }
    func setStrokeColor(_ color: RGBColor) { setStrokeColor(color.systemColor) }
}
