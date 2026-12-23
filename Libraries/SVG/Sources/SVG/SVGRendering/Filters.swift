import Foundation
import GraphicsCore

extension SceneBuilder {
    func primitives(_ id: Int, _ space: EffectSpace) throws -> [SVGFilter] {
        let filter = document.nodes[id]
        guard filter.href == nil else { throw SVGError.unsupported("filter href") }
        let (size, map) = try space.units(filter.attributes["primitiveUnits"])
        var results: [String: Int] = [:]
        var steps: [SVGFilter] = []
        for child in filter.children {
            try gradients.charge()
            let node = document.nodes[child], a = node.attributes
            if ["title", "desc", "metadata"].contains(node.name) { continue }
            guard steps.count < 64 else { throw SVGError.limitExceeded }
            if let input = a["in"] {
                let valid = steps.isEmpty ? input == "SourceGraphic" : results[input] == steps.count - 1
                guard valid else { throw SVGError.unsupported("filter input") }
            }
            guard ["x", "y", "width", "height"].allSatisfy({ a[$0] == nil }) else {
                throw SVGError.unsupported("primitive subregion")
            }
            switch node.name {
            case "feGaussianBlur":
                guard (a["edgeMode"] ?? "none") == "none" else { throw SVGError.unsupported("edgeMode") }
                let v = try svgNumbers(a["stdDeviation"] ?? "0", limit: 2)
                guard let first = v.first, let last = v.last, first >= 0, last >= 0,
                      (first * map.a).isFinite, (last * map.d).isFinite else { throw SVGError.invalidGeometry }
                steps.append(.blur(x: first * map.a, y: last * map.d))
            case "feOffset":
                let x = try svgLength(a["dx"], basis: size.width, viewport: space.user) * map.a
                let y = try svgLength(a["dy"], basis: size.height, viewport: space.user) * map.d
                guard x.isFinite, y.isFinite else { throw SVGError.invalidGeometry }
                steps.append(.offset(.init(x, y)))
            case "feColorMatrix":
                guard (a["type"] ?? "matrix") == "matrix" else { throw SVGError.unsupported("color matrix") }
                let values = try svgNumbers(a["values"] ?? "1 0 0 0 0 0 1 0 0 0 0 0 1 0 0 0 0 0 1 0", limit: 20)
                guard values.count == 20 else { throw SVGError.invalidGeometry }
                steps.append(.colorMatrix(values))
            case "feBlend":
                let mode = a["mode"] ?? "normal"
                guard let name = a["in2"], let input = results[name],
                      ["normal", "multiply", "screen"].contains(mode) else { throw SVGError.unsupported("blend") }
                steps.append(.blend(input: input, mode: mode))
            default: throw SVGError.unsupported(node.name)
            }
            if let name = a["result"] {
                guard !name.isEmpty, !["SourceGraphic", "SourceAlpha"].contains(name) else {
                    throw SVGError.unsupported("filter result")
                }
                results[name] = steps.count - 1
            }
        }
        return steps
    }
}
