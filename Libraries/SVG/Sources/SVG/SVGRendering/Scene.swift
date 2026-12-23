import Foundation
import CSS
import GraphicsCore

struct Region: Sendable {
    let inverse: Affine2D
    let measure: PathMeasure
    let rule: FillRule
    let hit: SVGHit
}

public struct SVGScene: Sendable {
    let viewport: Rect2D
    let stream: [SVGCommand]
    let snapshot: ResourceSnapshot
    let regions: [Region]
    let labels: [SVGAccessibleNode]

    public var bounds: Rect2D { viewport }
    public var commands: [SVGCommand] { stream }
    public var definitions: [SVGInstance: [SVGCommand]] { [:] }
    public var resources: ResourceSnapshot { snapshot }
    public var accessibility: [SVGAccessibleNode] { labels }

    public func hitTest(_ point: Point2D) -> SVGHit? {
        guard (0...viewport.size.width).contains(point.x), (0...viewport.size.height).contains(point.y) else { return nil }
        for region in regions.reversed() where region.measure.contains(region.inverse.map(point), rule: region.rule) {
            return region.hit
        }
        return nil
    }

    public func selection(_ range: GraphicsCore.TextRange, in instance: SVGInstance)
        throws -> [TextSelectionGeometry] {
        // A geometry-only scene contains no selectable glyphs.
        []
    }
}

final class SceneBuilder {
    private let document: SVGDocument
    private let cascade: CSSCascade
    private let viewport: Rect2D
    private var remaining: Int
    private var surfaceBytes: Int
    private var segments = 500_000
    private var commands: [SVGCommand] = []
    private var measures: [Int: PathMeasure] = [:]
    private var regions: [Region] = []
    private var labels: [SVGAccessibleNode] = []
    private var ancestors: Set<Int> = []

    init(document: SVGDocument, cascade: CSSCascade, viewport: Size2D) {
        self.document = document
        self.cascade = cascade
        self.viewport = Rect2D(origin: .zero, size: viewport)
        remaining = document.limits.visits
        surfaceBytes = document.limits.surfaceBytes
    }

    // Retain one cursor per active ancestor, independent of sibling count.
    private struct Frame {
        let id, root: Int
        let style: CSSComputedStyle
        let user: Size2D
        let world: Affine2D
        let chain: [String]
        let link: String?
        let grouped: Bool
        var children: ArraySlice<Int>
    }
    private var stack: [Frame] = []

    func build(_ inherited: CSSComputedStyle?) throws -> SVGScene {
        try visit(0, root: 0, parent: inherited, user: viewport.size, transform: .identity, chain: [], link: nil)
        while !stack.isEmpty {
            try Task.checkCancellation()
            let index = stack.count - 1
            if let child = stack[index].children.popFirst() {
                let frame = stack[index]
                try visit(child, root: frame.root, parent: frame.style, user: frame.user,
                          transform: frame.world, chain: frame.chain, link: frame.link)
            } else {
                let frame = stack.removeLast()
                ancestors.remove(frame.id)
                if frame.grouped { commands.append(.endGroup) }
                commands.append(.pop)
            }
        }
        try Task.checkCancellation()
        let resources = try ResourceSnapshot(scope: .zero, images: [], fonts: nil, maxImageBytes: 0)
        return SVGScene(viewport: viewport, stream: commands, snapshot: resources, regions: regions, labels: labels)
    }

    private func visit(_ id: Int, root: Int, parent: CSSComputedStyle?, user: Size2D, transform: Affine2D,
                       chain: [String], link: String?) throws {
        try Task.checkCancellation()
        guard remaining > 0, ancestors.count < document.limits.depth else { throw SVGError.limitExceeded }
        remaining -= 1
        guard !ancestors.contains(id) else { throw SVGError.cyclicReference }
        let node = document.nodes[id]
        if ["defs", "title", "desc", "metadata", "style", "linearGradient", "radialGradient",
            "pattern", "marker", "clipPath", "mask", "filter"].contains(node.name) { return }
        let tree = Tree(nodes: document.nodes, root: root)
        let style = try cascade.style(for: id, in: tree, inheriting: parent)
        if style["display"]?.tokens == "none" { return }
        for property in ["filter", "mask", "clip-path", "marker-start", "marker-mid", "marker-end"] {
            if let value = style[property]?.tokens, value != "none" { throw SVGError.unsupported(property) }
        }
        let instance = SVGInstance(source: document.source, node: node.attributes["id"] ?? node.key, useChain: chain)
        let shapes = Shapes(user: user, style: style, node: node)
        var local = try svgTransform(style["transform"]?.tokens)
        var childSize = user
        if node.name == "use" || (node.name == "svg" && id != 0) {
            local = try Geometry64.compose(local, .init(translationX: shapes.x("x"), y: shapes.y("y")))
        }
        if node.name == "svg" {
            let size = try id == 0 ? user : Size2D(width: shapes.x("width", fallback: user.width),
                                                  height: shapes.y("height", fallback: user.height)).checked()
            if let box = try svgViewBox(node.attributes["viewBox"]) {
                local = try Geometry64.compose(local, svgMapping(box, size, node.attributes["preserveAspectRatio"]))
                childSize = box.size
            } else { childSize = size }
        }
        let world = try Geometry64.compose(transform, local)
        guard let inverse = try? Geometry64.inverse(world) else { return }
        let opacity = try style.opacity("opacity")
        commands.append(.push(instance, local))
        if opacity < 1 {
            // Reserve at least one RGBA8 surface per group at logical resolution.
            // A raster backend must recheck its actual scale and pixel format.
            let bytes = ceil(viewport.size.width) * ceil(viewport.size.height) * 4
            guard let cost = Int(exactly: bytes), cost <= surfaceBytes else { throw SVGError.limitExceeded }
            surfaceBytes -= cost
            commands.append(.beginGroup(.init(opacity: opacity, clip: nil, mask: nil, maskMode: .alpha,
                                              filters: [], region: viewport)))
        }
        var children: ArraySlice<Int> = []
        var scope = root, instances = chain
        switch node.name {
        case "svg", "g", "a":
            children = node.children[...]
        case "use":
            guard let href = node.href, href.hasPrefix("#") else { throw SVGError.forbiddenResource }
            guard let target = document.ids[String(href.dropFirst())] else { throw SVGError.missingResource(href) }
            scope = target
            instances.append(node.key)
            children = [target]
        default:
            if (style["visibility"]?.tokens ?? "visible") == "visible" {
                let path = try shapes.path()
                guard path.count <= segments else { throw SVGError.limitExceeded }
                segments -= path.count
                if !path.isEmpty, let paint = try style.svgPaint(user) {
                    let fixed = style["vector-effect"]?.tokens == "non-scaling-stroke"
                    commands.append(.path(path, paint: paint, nonScalingStroke: fixed))
                    let measure: PathMeasure
                    if let existing = measures[id] { measure = existing }
                    else {
                        measure = try PathMeasure(path, tolerance: 0.1)
                        if node.geometry != nil { measures[id] = measure }
                    }
                    if paint.fill != nil, style["pointer-events"]?.tokens != "none" {
                        regions.append(.init(inverse: inverse, measure: measure, rule: paint.rule,
                                             hit: .init(instance: instance, link: link, text: nil)))
                    }
                    let title = node.children.first { document.nodes[$0].name == "title" }
                    if let label = node.attributes["aria-label"] ?? title.map({ document.nodes[$0].text }) {
                        let bounds = try world.enclosing(measure.bounds)
                        labels.append(.init(instance: instance, label: label, role: node.attributes["role"] ?? "img", bounds: bounds))
                    }
                }
            }
        }
        ancestors.insert(id)
        stack.append(Frame(id: id, root: scope, style: style, user: childSize, world: world,
                           chain: instances, link: node.name == "a" ? node.href : link,
                           grouped: opacity < 1, children: children))
    }
}

private extension Affine2D {
    func enclosing(_ rect: Rect2D) throws -> Rect2D {
        let p = rect.origin, q = p + Point2D(rect.size.width, rect.size.height)
        let corners = [p, Point2D(p.x, q.y), q, Point2D(q.x, p.y)].map(map)
        let xs = corners.map(\.x), ys = corners.map(\.y)
        let width = xs.max()! - xs.min()!, height = ys.max()! - ys.min()!
        guard width.isFinite, height.isFinite else { throw SVGError.invalidGeometry }
        return Rect2D(origin: Point2D(xs.min()!, ys.min()!), size: Size2D(width: width, height: height))
    }
}
