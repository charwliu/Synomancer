import Foundation
import CoreGraphics

extension SVGRecording {
    func gradient(_ node: SVGNode, path: Path64, rule: FillRule, objectBounds: CGRect? = nil) throws {
        guard ["linearGradient", "radialGradient"].contains(node.name) else { throw MVGError.unsupportedFeature }
        var current = node
        var seen = Set<ObjectIdentifier>()
        var a = SVGAttributes(), children = [SVGNode]()
        while true {
            guard seen.insert(ObjectIdentifier(current)).inserted, current.name == node.name else {
                throw MVGError.invalidResource
            }
            if seen.count > 64 { throw MVGError.capacityExceeded }
            a.merge(current.attributes) { first, _ in first }
            if children.isEmpty { children = current.children.filter { $0.name != "title" && $0.name != "desc" } }
            guard let href = current.attributes["href"] ?? current.attributes["xlink:href"] else { break }
            current = try reference(href)
        }
        try charge(children.count * 128)
        guard children.count <= 4096 else { throw MVGError.capacityExceeded }
        var stops = [Gradient.Stop]()
        let parent = try styles.resolve(node)
        for child in children {
            guard child.name == "stop" else { throw MVGError.unsupportedFeature }
            let style = try styles.resolve(child, parent: parent)
            let offset = try max(stops.last?.offset ?? 0, svgOpacity(child.attributes["offset"] ?? "0"))
            let color = try svgColor(style["stop-color"] ?? "black", current: style["color"]).value
            let alpha = try svgOpacity(style["stop-opacity"]) * color.w
            stops.append(.init(offset, RGBA(color.x, color.y, color.z, alpha)))
        }
        guard let last = stops.last else { return }
        let spread: Gradient.Extend
        switch a["spreadMethod"] ?? "pad" {
        case "pad": spread = .pad
        case "repeat": spread = .repeatPattern
        case "reflect": spread = .reflect
        default: throw MVGError.unsupportedFeature
        }
        let gradient = Gradient(stops, extend: spread)
        let scale: CGSize
        var matrix = try svgTransform(a["gradientTransform"])
        let geometry = try Geometry64(path)
        switch a["gradientUnits"] ?? "objectBoundingBox" {
        case "userSpaceOnUse": scale = user
        case "objectBoundingBox":
            let box = objectBounds ?? geometry.cgPath.boundingBoxOfPath
            if box.isEmpty { return }
            scale = CGSize(width: 1, height: 1)
            matrix = try Matrix64(translationX: box.minX, y: box.minY)
                .scaledBy(x: box.width, y: box.height).compose(matrix).checked()
        default: throw MVGError.unsupportedFeature
        }
        let brush: Brush
        if node.name == "linearGradient" {
            let p = try Point64(svgLength(a["x1"], scale.width), svgLength(a["y1"], scale.height))
            let q = try Point64(svgLength(a["x2"], scale.width, scale.width), svgLength(a["y2"], scale.height))
            brush = p == q || stops.count == 1 ? .solid(last.color) : .linear(gradient, from: p, to: q)
        } else {
            let x = try svgLength(a["cx"], scale.width, scale.width / 2)
            let y = try svgLength(a["cy"], scale.height, scale.height / 2)
            let r = try svgLength(a["r"], scale.svgDiagonal, scale.svgDiagonal / 2)
            guard r >= 0 else { throw MVGError.invalidGeometry }
            guard try svgLength(a["fx"], scale.width, x) == x, try svgLength(a["fy"], scale.height, y) == y,
                  try svgLength(a["fr"], scale.svgDiagonal) == 0 else { throw MVGError.unsupportedFeature }
            brush = r == 0 || stops.count == 1 ? .solid(last.color) : .radial(gradient, center: .init(x, y), radius: r)
        }
        // Record in gradient space so nonuniform boxes yield ellipses, not circles.
        try recorder.save()
        try recorder.concat(matrix)
        try recorder.fill(geometry.applying(matrix.inverted()).path, paint: brush, rule: rule)
        try recorder.restore()
    }
}
