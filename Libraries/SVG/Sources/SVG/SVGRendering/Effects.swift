import Foundation
import GraphicsCore
@_spi(Parsing) import CSS

extension Rect2D {
    func union(_ other: Rect2D) throws -> Rect2D {
        let x = min(origin.x, other.origin.x), y = min(origin.y, other.origin.y)
        let w = max(origin.x + size.width, other.origin.x + other.size.width) - x
        let h = max(origin.y + size.height, other.origin.y + other.size.height) - y
        guard w.isFinite, h.isFinite else { throw SVGError.invalidGeometry }
        return Rect2D(origin: .init(x, y), size: .init(width: w, height: h))
    }

    var boxMap: Affine2D {
        Affine2D(a: size.width, b: 0, c: 0, d: size.height, tx: origin.x, ty: origin.y)
    }

    var outline: [PathElement2D] {
        let end = origin + Point2D(size.width, size.height)
        return [.move(origin), .line(.init(end.x, origin.y)), .line(end), .line(.init(origin.x, end.y)), .close]
    }
}

struct EffectSpace {
    let bounds: Rect2D
    let user: Size2D

    func units(_ name: String?) throws -> (size: Size2D, map: Affine2D) {
        switch name ?? "userSpaceOnUse" {
        case "userSpaceOnUse": return (user, .identity)
        case "objectBoundingBox": return (.init(width: 1, height: 1), bounds.boxMap)
        default: throw SVGError.unsupported("units")
        }
    }

    func rect(_ a: [String: String], _ key: String, tile: Bool = false) throws -> Rect2D {
        let (size, map) = try units(tile ? "userSpaceOnUse" : (a[key] ?? "objectBoundingBox"))
        func value(_ k: String, _ base: Double, _ fraction: Double) throws -> Double {
            try svgLength(a[k], basis: base, viewport: user, fallback: tile ? 0 : base * fraction)
        }
        let origin = try Point2D(value("x", size.width, -0.1), value("y", size.height, -0.1))
        let width = try value("width", size.width, 1.2)
        let height = try value("height", size.height, 1.2)
        guard width > 0, height > 0 else { throw SVGError.invalidGeometry }
        return try map.enclosing(.init(origin: origin, size: .init(width: width, height: height)))
    }
}

extension SceneBuilder {
    func key(_ name: String) -> SVGInstance {
        serial += 1
        return SVGInstance(source: document.source, node: name, useChain: ["effect:\(serial)"])
    }

    func reference(_ value: String?, _ kind: String) throws -> Int? {
        guard let value, value != "none" else { return nil }
        guard let ref = CSSSyntax.address(value[...], quoted: false), ref.rest.allSatisfy(\.isWhitespace)
            else { throw SVGError.unsupported(value) }
        guard ref.url.hasPrefix("#") else { throw SVGError.forbiddenResource }
        guard let id = document.ids[String(ref.url.dropFirst())] else { throw SVGError.missingResource(ref.url) }
        guard document.nodes[id].name == kind else { throw SVGError.unsupported(kind) }
        return id
    }

    func reserve(_ area: Rect2D, in placement: Affine2D = .identity, copies: Int = 1) throws {
        let rect = try Geometry64.compose(output.toScene, placement).enclosing(area)
        let bytes = ceil(rect.size.width) * ceil(rect.size.height) * 4 * Double(copies)
        guard let cost = Int(exactly: bytes), cost >= 0, cost <= surfaceBytes else { throw SVGError.limitExceeded }
        surfaceBytes -= cost
    }

    func reserveGroup(_ style: CSSComputedStyle) throws -> Int? {
        let opacity = try output.clipping ? 1 : style.opacity("opacity")
        let keys = output.clipping ? ["clip-path"] : ["clip-path", "filter", "mask"]
        guard opacity < 1 || keys.contains(where: { (style[$0]?.tokens ?? "none") != "none" }) else { return nil }
        let index = output.commands.count
        // The final object box is known only after all children have contributed.
        output.commands.append(.beginGroup(.init(opacity: opacity, clip: nil, mask: nil, maskMode: .alpha,
                                                 filters: [], region: viewport)))
        return index
    }

    func finishGroup(_ index: Int, style: CSSComputedStyle, bounds: Rect2D?,
                     user: Size2D, world: Affine2D, start: Int) throws {
        guard case .beginGroup(let placeholder) = output.commands[index] else { throw SVGError.invalidDocument }
        let space = EffectSpace(bounds: bounds ?? .init(origin: .zero, size: .init(width: 0, height: 0)), user: user)
        var clip, mask: SVGInstance?
        var mode = SVGMaskMode.alpha
        var filters: [SVGFilter] = []
        var region = try Geometry64.inverse(world).enclosing(output.target)
        if !output.clipping, let id = try reference(style["filter"]?.tokens, "filter") {
            region = try space.rect(document.nodes[id].attributes, "filterUnits")
            filters = try primitives(id, space)
        }
        if filters.isEmpty { try reserve(output.target) }
        else { try reserve(region, in: world, copies: 1 + filters.count) }
        if let id = try reference(style["clip-path"]?.tokens, "clipPath") {
            let node = document.nodes[id]
            let k = key(node.attributes["id"] ?? node.key)
            let (size, map) = try space.units(node.attributes["clipPathUnits"])
            let content = try expand(id, key: k, user: size, mapping: map, placement: world, clip: true)
            table[k] = content.commands
            clip = k
            let constraint = Clip.paths(inverse: try Geometry64.inverse(world), parts: content.regions)
            try gradients.charge(output.regions.count - start)
            for i in start..<output.regions.count { output.regions[i].clips.append(constraint) }
        }
        if !output.clipping, let id = try reference(style["mask"]?.tokens, "mask") {
            let node = document.nodes[id]
            let k = key(node.attributes["id"] ?? node.key)
            let area = try space.rect(node.attributes, "maskUnits")
            try reserve(area, in: world)
            let (size, map) = try space.units(node.attributes["maskContentUnits"])
            switch try gradients.style(id)["mask-type"]?.tokens ?? "luminance" {
            case "alpha": mode = .alpha
            case "luminance": mode = .luminance
            default: throw SVGError.unsupported("mask-type")
            }
            let content = try expand(id, key: k, user: size, mapping: map, placement: world, target: area)
            table[k] = try cropped(content.commands, to: area)
            mask = k
        }
        output.commands[index] = .beginGroup(.init(opacity: placeholder.opacity, clip: clip, mask: mask,
                                                   maskMode: mode, filters: filters, region: region))
    }

    func cropped(_ stream: [SVGCommand], to rect: Rect2D) throws -> [SVGCommand] {
        [try viewportGroup(rect)] + stream + [.endGroup]
    }

    func viewportGroup(_ rect: Rect2D) throws -> SVGCommand {
        let clip = key("viewport")
        table[clip] = [.path(rect.outline, paint: try Paint(fill: .color(white())), nonScalingStroke: false)]
        let group = SVGGroup(opacity: 1, clip: clip, mask: nil, maskMode: .alpha, filters: [], region: rect)
        return .beginGroup(group)
    }

    func white() throws -> ColorValue { try ColorValue(.init(1, 1, 1, 1), in: .sRGB) }
}
