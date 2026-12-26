import Foundation
import GraphicsCore
@_spi(Parsing) @_spi(Values) import CSS

extension SceneBuilder {
    func lighting(_ id: Int, map: Affine2D, area: Rect2D?) throws -> SVGLighting? {
        let node = document.nodes[id]
        guard let lightID = try node.children.first(where: { child in
            try gradients.charge()
            return ["feDistantLight", "fePointLight", "feSpotLight"].contains(document.nodes[child].name)
        }) else { return nil }
        let source = document.nodes[lightID]
        let attrs = node.attributes

        func number(_ attributes: [String: String], _ key: String, default value: Double = 0) throws -> Double {
            guard let raw = attributes[key] else { return value }
            guard let number = Double(raw.trimmingCharacters(in: .whitespacesAndNewlines)),
                  number.isFinite, abs(number) <= 1e9 else { throw SVGError.invalidGeometry }
            return number
        }

        // In objectBoundingBox units, convert Z by the normalized diagonal,
        // the scalar length for a direction outside the XY plane.
        guard map.a > 0, map.d > 0 else { return nil }
        let zScale = hypot(map.a, map.d) / sqrt(2.0)
        func point(_ a: [String: String], x: String, y: String, z: String) throws -> SIMD3<Double> {
            let point = try SIMD3(number(a, x) * map.a + map.tx, number(a, y) * map.d + map.ty,
                                  number(a, z) * zScale)
            guard (point.x + point.y + point.z).isFinite else { throw SVGError.invalidGeometry }
            return point
        }

        let light: SVGLighting.Light
        let a = source.attributes
        switch source.name {
        case "feDistantLight":
            let azimuth = try number(a, "azimuth") * .pi / 180
            let degrees = try number(a, "elevation")
            let pole = degrees.remainder(dividingBy: 360)
            if abs(pole) == 90 {
                // Preserve the exact pole so a downward light has a zero specular half-vector.
                light = .distant(.init(0, 0, pole / 90))
                break
            }
            let elevation = degrees * .pi / 180
            light = .distant(.init(cos(azimuth) * cos(elevation), sin(azimuth) * cos(elevation), sin(elevation)))
        case "fePointLight":
            light = .point(try point(a, x: "x", y: "y", z: "z"))
        default:
            let position = try point(a, x: "x", y: "y", z: "z")
            let target = try point(a, x: "pointsAtX", y: "pointsAtY", z: "pointsAtZ")
            let vector = target - position
            let length = hypot(hypot(vector.x, vector.y), vector.z)
            let direction = length > 0 ? vector / length : .zero
            let exponent: Double
            do {
                let focus = try number(a, "specularExponent", default: 1)
                exponent = focus < 0 ? 1 : focus
            } catch SVGError.invalidGeometry {
                // An invalid focus uses the light's default, just like an omitted one.
                exponent = 1
            }
            let angle = abs(try number(a, "limitingConeAngle", default: 90))
            let cone = angle >= 90 ? 0 : cos(angle * .pi / 180)
            light = .spot(position: position, direction: direction, exponent: exponent, cone: cone)
        }

        var kernel: Size2D?
        if let raw = attrs["kernelUnitLength"] {
            let values = try svgNumbers(raw, limit: 2)
            if let x = values.first, let y = values.last, x > 0, y > 0 {
                let w = x * map.a, h = y * map.d
                guard (1e-9...1e9).contains(w), (1e-9...1e9).contains(h) else { throw SVGError.invalidGeometry }
                kernel = .init(width: w, height: h)
            }
        }
        let style = try gradients.style(id)
        let color = try style.paintColor(style["lighting-color"]?.tokens ?? "white")
        let specular = node.name == "feSpecularLighting"
        let constant = max(0, try number(attrs, specular ? "specularConstant" : "diffuseConstant", default: 1))
        let exponent = specular ? try number(attrs, "specularExponent", default: 1) : nil
        if let exponent, !(1...128).contains(exponent) { return nil }
        return try .init(light: light, color: color, surfaceScale: number(attrs, "surfaceScale", default: 1),
                         constant: constant, exponent: exponent, kernel: kernel, area: area)
    }
}
