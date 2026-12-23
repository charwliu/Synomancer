import Foundation
import CSS
import GraphicsCore

// Only definition data is shared. Percentages and the object box belong to each path.
private struct GradientDefinition {
    let linear: Bool
    let attributes: [String: String]
    let stops: [ColorStop]
    let interpolation: GraphicsSpace

    func bind(_ bounds: Rect2D, user: Size2D) throws -> Brush? {
        guard let last = stops.last else { return nil }
        let basis: Size2D
        let transform = try svgTransform(attributes["gradientTransform"])
        let toUser: Affine2D
        switch attributes["gradientUnits"] ?? "objectBoundingBox" {
        case "objectBoundingBox":
            guard bounds.size.width > 0, bounds.size.height > 0 else { return nil }
            basis = Size2D(width: 1, height: 1)
            let box = Affine2D(a: bounds.size.width, b: 0, c: 0, d: bounds.size.height,
                               tx: bounds.origin.x, ty: bounds.origin.y)
            toUser = try Geometry64.compose(box, transform)
        case "userSpaceOnUse":
            basis = user
            toUser = transform
        default: throw SVGError.unsupported("gradientUnits")
        }
        let spread: SpreadMode
        switch attributes["spreadMethod"] ?? "pad" {
        case "pad": spread = .pad
        case "repeat": spread = .repeatPattern
        case "reflect": spread = .reflect
        default: throw SVGError.unsupported("spreadMethod")
        }
        func length(_ key: String, _ base: Double, _ fallback: Double = 0) throws -> Double {
            try svgLength(attributes[key], basis: base, viewport: user, fallback: fallback)
        }
        let geometry: GradientGeometry
        if linear {
            let start = try Point2D(length("x1", basis.width), length("y1", basis.height))
            let end = try Point2D(length("x2", basis.width, basis.width), length("y2", basis.height))
            guard start != end else { return .color(last.color) }
            geometry = .linear(start: start, end: end)
        } else {
            let center = try Point2D(length("cx", basis.width, basis.width / 2),
                                     length("cy", basis.height, basis.height / 2))
            let focus = try Point2D(length("fx", basis.width, center.x), length("fy", basis.height, center.y))
            let radius = try length("r", basis.diagonal, basis.diagonal / 2)
            let fr = try length("fr", basis.diagonal)
            guard radius >= 0, fr >= 0 else { throw SVGError.invalidGeometry }
            guard radius > 0 else { return .color(last.color) }
            geometry = .radial(center: center, radius: radius, focus: focus, focalRadius: min(fr, radius))
        }
        guard stops.count > 1 else { return .color(last.color) }
        return .gradient(geometry, stops: stops, interpolation: interpolation, spread: spread, toUser: toUser)
    }
}

final class GradientResolver {
    private let document: SVGDocument
    private let cascade: CSSCascade
    let inherited: CSSComputedStyle?
    private var styles: [Int: CSSComputedStyle] = [:]
    private var definitions: [Int: GradientDefinition] = [:]
    private var remaining: Int

    init(document: SVGDocument, cascade: CSSCascade, inherited: CSSComputedStyle?) {
        self.document = document
        self.cascade = cascade
        self.inherited = inherited
        remaining = document.limits.visits
    }

    func charge(_ count: Int = 1) throws {
        try Task.checkCancellation()
        guard count <= remaining else { throw SVGError.limitExceeded }
        remaining -= count
    }

    // Paint servers inherit from their own DOM ancestors, never from the referencing use.
    private func style(_ id: Int) throws -> CSSComputedStyle {
        var chain: [Int] = []
        var cursor: Int? = id
        while let index = cursor, styles[index] == nil {
            try charge()
            chain.append(index)
            cursor = document.nodes[index].parent
        }
        var parent = cursor.flatMap { styles[$0] } ?? inherited
        let tree = Tree(nodes: document.nodes, root: 0)
        for index in chain.reversed() {
            parent = try cascade.style(for: index, in: tree, inheriting: parent)
            styles[index] = parent
        }
        guard let result = parent else { throw SVGError.invalidDocument }
        return result
    }

    private func definition(_ id: Int) throws -> GradientDefinition {
        if let cached = definitions[id] { return cached }
        var seen = Set<Int>()
        var attributes: [String: String] = [:]
        var stops: [ColorStop] = []
        let linear = document.nodes[id].name == "linearGradient"
        let coordinates = linear ? ["x1", "y1", "x2", "y2"] : ["cx", "cy", "fx", "fy", "r", "fr"]
        let common = ["gradientUnits", "gradientTransform", "spreadMethod"]
        var current = id
        while true {
            try charge()
            guard seen.insert(current).inserted else { throw SVGError.cyclicReference }
            guard seen.count <= document.limits.depth else { throw SVGError.limitExceeded }
            let node = document.nodes[current]
            guard node.name == "linearGradient" || node.name == "radialGradient" else {
                throw SVGError.unsupported(node.name)
            }
            let keys = node.name == document.nodes[id].name ? common + coordinates : common
            for key in keys where attributes[key] == nil {
                attributes[key] = node.attributes[key]
            }
            if stops.isEmpty {
                for child in node.children {
                    try charge()
                    guard document.nodes[child].name == "stop" else { continue }
                    guard stops.count < 4096 else { throw SVGError.limitExceeded }
                    let css = try style(child)
                    let offset = try css["offset"] == nil ? 0 : css.opacity("offset")
                    let color = try css.paintColor(css["stop-color"]?.tokens ?? "black")
                    stops.append(try ColorStop(offset: max(stops.last?.offset ?? 0, offset),
                                               color: color.scaledAlpha(css.opacity("stop-opacity"))))
                }
            }
            guard let href = node.href else { break }
            guard href.hasPrefix("#") else { throw SVGError.forbiddenResource }
            guard let target = document.ids[String(href.dropFirst())] else { throw SVGError.missingResource(href) }
            current = target
        }
        let space: GraphicsSpace
        switch try style(id)["color-interpolation"]?.tokens.lowercased() ?? "srgb" {
        case "linearrgb": space = .linearSRGB
        case "auto", "srgb": space = .sRGB
        default: throw SVGError.unsupported("color-interpolation")
        }
        let result = GradientDefinition(linear: linear,
                                        attributes: attributes, stops: stops, interpolation: space)
        definitions[id] = result
        return result
    }

    func resolve(_ reference: String, bounds: Rect2D, user: Size2D) throws -> Brush? {
        guard reference.hasPrefix("#") else { throw SVGError.forbiddenResource }
        guard let id = document.ids[String(reference.dropFirst())] else { throw SVGError.missingResource(reference) }
        return try definition(id).bind(bounds, user: user)
    }
}
