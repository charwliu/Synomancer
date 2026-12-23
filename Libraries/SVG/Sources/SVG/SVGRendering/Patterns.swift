import Foundation
import GraphicsCore
@_spi(Parsing) import CSS

extension SceneBuilder {
    func draw(_ path: [PathElement2D], style: CSSComputedStyle, user: Size2D,
              measure: PathMeasure, world: Affine2D, node: Element) throws -> FillRule? {
        if output.clipping {
            let rule: FillRule = style["clip-rule"]?.tokens == "evenodd" ? .evenOdd : .nonZero
            let paint = try Paint(fill: .color(white()), rule: rule)
            output.commands.append(.path(path, paint: paint, nonScalingStroke: false))
            return rule
        }
        var patterns: [String: Int] = [:]
        for name in ["fill", "stroke"] {
            if let token = style[name]?.tokens, let url = CSSSyntax.address(token[...], quoted: false),
               url.url.hasPrefix("#"), let id = document.ids[String(url.url.dropFirst())],
               document.nodes[id].name == "pattern" { patterns[name] = id }
        }
        let paint = try style.svgPaint(user, bounds: measure.bounds, resolver: gradients,
                                       patterns: patterns, context: output.context, world: world)
        let fixed = style["vector-effect"]?.tokens == "non-scaling-stroke"
        let order = try style.paintOrder()
        let markers = try ["marker-start", "marker-mid", "marker-end"].map { try reference(style[$0]?.tokens, "marker") }
        let marked = markers.contains { $0 != nil } && ["path", "polyline", "polygon", "line"].contains(node.name)
        if patterns.isEmpty && !marked && order == ["fill", "stroke", "markers"] {
            if let paint { output.commands.append(.path(path, paint: paint, nonScalingStroke: fixed)) }
        } else {
            for part in order {
                if part == "markers" {
                    if marked {
                        let width = try svgLength(style["stroke-width"]?.tokens, basis: user.diagonal, viewport: user, fallback: 1)
                        try drawMarkers(path, ignored: node.arcInteriors, ids: markers, width: width,
                                        context: paint, patterns: patterns, user: user, world: world)
                    }
                    continue
                }
                let stroke = part == "stroke"
                guard let paint, (stroke ? paint.stroke : paint.fill) != nil else { continue }
                let single = try stroke ? Paint(fill: nil, stroke: paint.stroke, style: paint.style)
                                        : Paint(fill: paint.fill, rule: paint.rule)
                if let id = patterns[part] {
                    try pattern(id, path: path, paint: single, fixed: fixed, opacity: style.opacity(part + "-opacity"),
                                space: EffectSpace(bounds: measure.bounds, user: user), world: world)
                } else {
                    output.commands.append(.path(path, paint: single, nonScalingStroke: stroke && fixed))
                }
            }
        }
        return paint?.fill == nil ? nil : paint?.rule
    }

    private func pattern(_ id: Int, path: [PathElement2D], paint: Paint, fixed: Bool, opacity: Double,
                         space: EffectSpace, world: Affine2D) throws {
        var current = id, seen = Set<Int>(), content: Int?
        var a: [String: String] = [:]
        while true {
            try gradients.charge()
            guard seen.insert(current).inserted else { throw SVGError.cyclicReference }
            guard seen.count <= document.limits.depth else { throw SVGError.limitExceeded }
            let node = document.nodes[current]
            guard node.name == "pattern" else { throw SVGError.unsupported(node.name) }
            for name in ["patternUnits", "patternTransform", "patternContentUnits", "viewBox",
                         "preserveAspectRatio", "x", "y", "width", "height"] where a[name] == nil {
                a[name] = node.attributes[name]
            }
            if content == nil {
                for child in node.children {
                    try gradients.charge()
                    if !["title", "desc", "metadata", "style", "defs"].contains(document.nodes[child].name) {
                        content = current
                        break
                    }
                }
            }
            guard let href = node.href else { break }
            guard href.hasPrefix("#") else { throw SVGError.forbiddenResource }
            guard let next = document.ids[String(href.dropFirst())] else { throw SVGError.missingResource(href) }
            current = next
        }
        let (units, base) = try space.units(a["patternUnits"] ?? "objectBoundingBox")
        let tileSpace = EffectSpace(bounds: space.bounds, user: units)
        let tile = try tileSpace.rect(a, "patternUnits", tile: true)
        guard let content else { return }
        let toUser = try Geometry64.compose(base, svgTransform(a["patternTransform"]))
        _ = try Geometry64.inverse(toUser)
        let placement = try Geometry64.compose(world, toUser)
        try reserve(tile, in: placement)
        let size: Size2D, mapping: Affine2D
        if let box = try svgViewBox(a["viewBox"]) {
            size = box.size
            mapping = try Geometry64.compose(.init(translationX: tile.origin.x, y: tile.origin.y),
                                              svgMapping(box, tile.size, a["preserveAspectRatio"]))
        } else {
            let contentSpace = try space.units(a["patternContentUnits"])
            size = contentSpace.size
            mapping = try Geometry64.compose(Geometry64.inverse(base), contentSpace.map)
        }
        let k = key(document.nodes[id].attributes["id"] ?? "pattern")
        table[k] = try expand(content, key: k, user: size, mapping: mapping,
                              placement: placement, target: tile).commands
        var mask: SVGInstance?
        var area = space.bounds
        if paint.stroke != nil {
            let stroke = key("pattern-stroke")
            table[stroke] = [.path(path, paint: paint, nonScalingStroke: fixed)]
            mask = stroke
            area = try Geometry64.inverse(world).enclosing(output.target)
        }
        let grouped = mask != nil || opacity < 1
        if grouped {
            try reserve(area, in: world, copies: mask == nil ? 1 : 2)
            output.commands.append(.beginGroup(.init(opacity: opacity, clip: nil, mask: mask,
                                                       maskMode: .alpha, filters: [], region: area)))
        }
        output.commands.append(.pattern(mask == nil ? path : area.outline, rule: paint.rule,
                                        content: k, tile: tile, toUser: toUser))
        if grouped { output.commands.append(.endGroup) }
    }
}
