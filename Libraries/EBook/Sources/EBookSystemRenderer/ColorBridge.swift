import CoreGraphics
import GraphicsCore
import GraphicsCoreCG
import EBookLayout

public extension RGBColor {
    var systemColor: CGColor { platformColor }

    init(systemColor: CGColor) {
        let color = (try? GraphicsCG.color(systemColor))?.components ?? .zero
        self.init(red: color.x, green: color.y, blue: color.z, alpha: color.w)
    }
}

extension CGContext {
    func setFillColor(_ color: RGBColor) { setFillColor(color.systemColor) }
    func setStrokeColor(_ color: RGBColor) { setStrokeColor(color.systemColor) }
}
