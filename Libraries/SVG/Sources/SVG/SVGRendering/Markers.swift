import Foundation
import GraphicsCore

private struct Vertex {
    let point: Point2D
    var incoming: Double?
    var outgoing: Double?
    var synthetic = false

    var angle: Double {
        guard let a = incoming else { return outgoing ?? 0 }
        guard let b = outgoing else { return a }
        return a + atan2(sin(b - a), cos(b - a)) / 2
    }
}

extension SceneBuilder {
    func drawMarkers(_ path: [PathElement2D], ignored: Set<Int>, ids: [Int?], width: Double,
                     context: Paint?, patterns: [String: Int], user: Size2D, world: Affine2D) throws {
        var vertices: [Vertex] = []
        func flush() throws {
            guard !vertices.isEmpty else { return }
            var direction: Double?
            for i in vertices.indices.reversed() {
                direction = vertices[i].outgoing ?? direction
                vertices[i].outgoing = direction
            }
            direction = nil
            for i in vertices.indices {
                direction = vertices[i].incoming ?? direction
                vertices[i].incoming = direction
                let v = vertices[i]
                if v.synthetic { continue }
                let last = i == vertices.count - 1
                if let id = ids[i == 0 ? 0 : last ? 2 : 1] {
                    try marker(id, at: v, start: i == 0, width: width, context: context, patterns: patterns, user: user, world: world)
                }
                if last && i == 0, let end = ids[2] {
                    try marker(end, at: v, start: false, width: width, context: context, patterns: patterns, user: user, world: world)
                }
            }
            vertices.removeAll(keepingCapacity: true)
        }
        for (i, element) in path.enumerated() {
            if i.isMultiple(of: 512) { try Task.checkCancellation() }
            if case .move(let p) = element {
                try flush()
                vertices.append(Vertex(point: p))
                continue
            }
            guard let start = vertices.last?.point, let first = vertices.first else { continue }
            let end: Point2D, controls: [Point2D]
            switch element {
            case .move: continue
            case .line(let p): end = p; controls = []
            case .quad(let c, let p): end = p; controls = [c]
            case .cubic(let a, let b, let p): end = p; controls = [a, b]
            case .close: end = first.point; controls = []
            }
            if let q = (controls + [end]).first(where: { $0 != start }) {
                vertices[vertices.count - 1].outgoing = atan2(q.y - start.y, q.x - start.x)
            }
            let q = (controls.reversed() + [start]).first { $0 != end }
            vertices.append(Vertex(point: end, incoming: q.map { atan2(end.y - $0.y, end.x - $0.x) },
                                   synthetic: ignored.contains(i)))
        }
        try flush()
    }

    private func marker(_ id: Int, at v: Vertex, start: Bool, width: Double,
                        context: Paint?, patterns: [String: Int], user: Size2D, world: Affine2D) throws {
        try gradients.charge()
        let node = document.nodes[id], a = node.attributes
        let scale: Double
        switch a["markerUnits"] ?? "strokeWidth" {
        case "strokeWidth": scale = width
        case "userSpaceOnUse": scale = 1
        default: throw SVGError.unsupported("markerUnits")
        }
        let w = try svgLength(a["markerWidth"], basis: user.width, viewport: user, fallback: 3)
        let h = try svgLength(a["markerHeight"], basis: user.height, viewport: user, fallback: 3)
        guard w >= 0, h >= 0, scale >= 0 else { throw SVGError.invalidGeometry }
        guard w > 0, h > 0, scale > 0 else { return }
        let angle: Double
        switch a["orient"] ?? "0" {
        case "auto": angle = v.angle
        case "auto-start-reverse": angle = v.angle + (start ? .pi : 0)
        case let value:
            let units = [("deg", Double.pi / 180), ("grad", .pi / 200), ("rad", 1.0), ("turn", 2 * .pi)]
            let unit = units.first { value.hasSuffix($0.0) } ?? ("", .pi / 180)
            guard let n = Double(value.dropLast(unit.0.count)), n.isFinite else { throw SVGError.invalidGeometry }
            angle = n * unit.1
        }
        let size = Size2D(width: w, height: h)
        let box = try svgViewBox(a["viewBox"])
        let basis = box?.size ?? size
        let map = try box.map { try svgMapping($0, size, a["preserveAspectRatio"]) } ?? .identity
        let ref = try map.map(Point2D(svgLength(a["refX"], basis: basis.width, viewport: basis),
                                      svgLength(a["refY"], basis: basis.height, viewport: basis)))
        let c = cos(angle) * scale, s = sin(angle) * scale
        let local = Affine2D(a: c, b: s, c: -s, d: c, tx: v.point.x - c * ref.x + s * ref.y,
                             ty: v.point.y - s * ref.x - c * ref.y)
        let global = try Geometry64.compose(world, local)
        let k = key(a["id"] ?? node.key)
        let source = MarkerContext(paint: context, patterns: patterns, placement: local)
        let visible = try gradients.style(id)["overflow"]?.tokens == "visible"
        let area = Rect2D(origin: .zero, size: size)
        if !visible { try reserve(area, in: global) }
        let child = try expand(id, key: k, user: basis, mapping: map, placement: global,
                               target: visible ? nil : area, context: source)
        output.commands.append(.push(key("marker-placement"), local))
        output.commands += try visible ? child.commands : cropped(child.commands, to: area)
        output.commands.append(.pop)
    }
}

// The scene for a marker uses local coordinates. Keep a context gradient anchored
// in the original shape's user space, including transforms inside the marker.
struct MarkerContext {
    let paint: Paint?
    let patterns: [String: Int]
    let placement: Affine2D

    func brush(fill: Bool, world: Affine2D) throws -> Brush? {
        guard patterns[fill ? "fill" : "stroke"] == nil else { throw SVGError.unsupported("context pattern") }
        let source = fill ? paint?.fill : paint?.stroke
        guard case let .gradient(geometry, stops, space, spread, toUser) = source else { return source }
        let inverse = try Geometry64.inverse(Geometry64.compose(placement, world))
        return try .gradient(geometry, stops: stops, interpolation: space, spread: spread,
                             toUser: Geometry64.compose(inverse, toUser))
    }
}
