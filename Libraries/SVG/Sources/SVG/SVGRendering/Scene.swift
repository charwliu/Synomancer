import Foundation
import CSS
import GraphicsCore

struct Region: Sendable {
    let inverse: Affine2D
    let measure: PathMeasure
    let rule: FillRule
    let hit: SVGHit
    var text: (any TextGeometry)?
    var clips: [Clip] = []

    func contains(_ point: Point2D) -> Bool {
        (text != nil || measure.contains(inverse.map(point), rule: rule)) && clips.allSatisfy { clip in
            switch clip {
            case .paths(let inverse, let parts):
                let local = inverse.map(point)
                return parts.contains { $0.contains(local) }
            case .viewport(let inverse, let rect):
                let p = inverse.map(point) - rect.origin
                return (0...rect.size.width).contains(p.x) && (0...rect.size.height).contains(p.y)
            }
        }
    }
}

enum Clip: Sendable {
    case paths(inverse: Affine2D, parts: [Region])
    case viewport(Affine2D, Rect2D)
}

public struct SVGScene: Sendable {
    let viewport: Rect2D
    let stream: [SVGCommand]
    let snapshot: ResourceSnapshot
    let regions: [Region]
    let labels: [SVGAccessibleNode]

    public var bounds: Rect2D { viewport }
    public var commands: [SVGCommand] { stream }
    package let surfaceLimit: Int
    let table: [SVGInstance: [SVGCommand]]
    public var definitions: [SVGInstance: [SVGCommand]] { table }
    public var resources: ResourceSnapshot { snapshot }
    public var accessibility: [SVGAccessibleNode] { labels }

    public func hitTest(_ point: Point2D) -> SVGHit? {
        guard (0...viewport.size.width).contains(point.x), (0...viewport.size.height).contains(point.y) else { return nil }
        for region in regions.reversed() where region.contains(point) {
            if let geometry = region.text {
                guard let hit = try? geometry.hitTest(region.inverse.map(point), nearest: false), hit.inside else { continue }
                return SVGHit(instance: region.hit.instance, link: region.hit.link, text: hit)
            }
            return region.hit
        }
        return nil
    }

    public func selection(_ range: GraphicsCore.TextRange, in instance: SVGInstance)
        throws -> [TextSelectionGeometry] {
        var result: [TextSelectionGeometry] = []
        for region in regions where region.hit.instance == instance {
            guard let geometry = region.text else { continue }
            let span = geometry.mapping.coverage
            let query = try span.source.convert(range, to: span.unit)
            let overlap = query.bounds.clamped(to: span.bounds)
            guard !overlap.isEmpty else { continue }
            let local = try span.source.range(overlap, in: span.unit)
            let world = try Geometry64.inverse(region.inverse)
            for item in try geometry.selection(local) {
                let contours = item.contours.map { $0.map(world.map) }
                result.append(try TextSelectionGeometry(range: item.range, contours: contours))
            }
        }
        return result
    }
}

final class SceneBuilder {
    let document: SVGDocument
    let text: (any SVGTextProvider)?
    var fonts = SceneFonts()
    let supplied: [String: SVGResource]
    var images: [String: ImageResource] = [:]
    var nodeImages: [Int: ImageResource] = [:]
    var encodedRemaining: Int
    let cascade: CSSCascade
    let viewport: Rect2D
    let gradients: GradientResolver
    var surfaceBytes: Int
    var segments = 500_000
    var remainingPixels: Int
    var table: [SVGInstance: [SVGCommand]] = [:]
    var serial = 0
    var output: Output
    final class Output {
        // Definition commands stay local. Surface charges use the full placement
        // into the scene, while unfiltered groups cover only this output target.
        let target: Rect2D
        let toScene: Affine2D

        init(target: Rect2D, toScene: Affine2D) {
            self.target = target
            self.toScene = toScene
        }

        var commands: [SVGCommand] = []
        var regions: [Region] = []
        var labels: [SVGAccessibleNode] = []
        var clipping = false
        var context: MarkerContext?
    }
    private var measures: [Int: PathMeasure] = [:]
    private var ancestors: Set<Int> = []

    init(document: SVGDocument, cascade: CSSCascade, viewport: Size2D, inherited: CSSComputedStyle?,
         text: (any SVGTextProvider)?, resources: [String: SVGResource]) {
        supplied = resources
        encodedRemaining = document.limits.inputBytes
        self.text = text
        remainingPixels = document.limits.decodedPixels
        self.document = document
        self.cascade = cascade
        self.viewport = Rect2D(origin: .zero, size: viewport)
        output = Output(target: self.viewport, toScene: .identity)
        gradients = GradientResolver(document: document, cascade: cascade, inherited: inherited)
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
        let local: Affine2D
        let groupIndex: Int?
        let viewportClip: Rect2D?
        let regionStart: Int
        var bounds: Rect2D?
        var children: ArraySlice<Int>
    }
    private var stack: [Frame] = []

    func build() throws -> SVGScene {
        try visit(0, root: 0, parent: gradients.inherited, user: viewport.size, transform: .identity, chain: [], link: nil)
        try drain(until: 0)
        try Task.checkCancellation()
        let scope = fonts.scope ?? images.values.first?.id.scope ?? .zero
        let resources = try ResourceSnapshot(scope: scope, images: Array(images.values),
                                             fonts: fonts.scope == nil ? nil : fonts,
                                             maxImageBytes: min(document.limits.decodedPixels, Int.max / 4) * 4)
        return SVGScene(viewport: viewport, stream: output.commands, snapshot: resources,
                        regions: output.regions, labels: output.labels, surfaceLimit: document.limits.surfaceBytes, table: table)
    }

    private func drain(until depth: Int) throws {
        while stack.count > depth {
            try Task.checkCancellation()
            let index = stack.count - 1
            if let child = stack[index].children.popFirst() {
                let frame = stack[index]
                try visit(child, root: frame.root, parent: frame.style, user: frame.user,
                          transform: frame.world, chain: frame.chain, link: frame.link)
            } else {
                let frame = stack.removeLast()
                if let index = frame.groupIndex {
                    try finishGroup(index, style: frame.style, bounds: frame.bounds,
                                    user: frame.user, world: frame.world, start: frame.regionStart)
                    output.commands.append(.endGroup)
                }
                if let rect = frame.viewportClip {
                    output.commands.append(.endGroup)
                    let clip = Clip.viewport(try Geometry64.inverse(frame.world), rect)
                    try gradients.charge(output.regions.count - frame.regionStart)
                    for i in frame.regionStart..<output.regions.count { output.regions[i].clips.append(clip) }
                }
                if stack.count > depth, let bounds = frame.bounds {
                    let rect = try frame.local.enclosing(bounds)
                    let i = stack.count - 1
                    stack[i].bounds = try stack[i].bounds.map { try $0.union(rect) } ?? rect
                }
                ancestors.remove(frame.id)
                output.commands.append(.pop)
            }
        }
    }

    // Isolate definition output but retain the active reference chain and all budgets.
    func expand(_ id: Int, key: SVGInstance, user: Size2D, mapping: Affine2D,
                placement: Affine2D, target: Rect2D? = nil,
                clip: Bool = false, context: MarkerContext? = nil) throws -> Output {
        guard expansionDepth < 16 else { throw SVGError.limitExceeded }
        expansionDepth += 1
        let saved = output
        defer { output = saved; expansionDepth -= 1 }
        let area = try target ?? Geometry64.inverse(placement).enclosing(saved.target)
        output = try Output(target: area, toScene: Geometry64.compose(saved.toScene, placement))
        output.clipping = clip
        output.context = context
        let depth = stack.count
        try visit(id, root: 0, parent: nil, user: user, transform: .identity,
                  chain: key.useChain, link: nil, definition: mapping)
        try drain(until: depth)
        return output
    }
    private var expansionDepth = 0

    private func visit(_ id: Int, root: Int, parent: CSSComputedStyle?, user: Size2D, transform: Affine2D,
                       chain: [String], link: String?, definition: Affine2D? = nil) throws {
        guard ancestors.count < document.limits.depth else { throw SVGError.limitExceeded }
        try gradients.charge()
        guard !ancestors.contains(id) else { throw SVGError.cyclicReference }
        let node = document.nodes[id]
        if definition == nil, ["defs", "title", "desc", "metadata", "style", "linearGradient", "radialGradient",
            "pattern", "marker", "clipPath", "mask", "filter"].contains(node.name) { return }
        if node.name == "symbol" && root != id { return }
        let tree = Tree(nodes: document.nodes, root: root)
        let style = try definition == nil ? cascade.style(for: id, in: tree, inheriting: parent) : gradients.style(id)
        if style["display"]?.tokens == "none" { return }
        let instance = SVGInstance(source: document.source, node: node.attributes["id"] ?? node.key, useChain: chain)
        let shapes = Shapes(user: user, style: style, node: node)
        var local = try svgTransform(style["transform"]?.tokens)
        if let definition { local = try Geometry64.compose(definition, local) }
        var childSize = user
        var viewportClip: Rect2D?
        if node.name == "use" || (node.name == "svg" && id != 0) {
            local = try Geometry64.compose(local, .init(translationX: shapes.x("x"), y: shapes.y("y")))
        }
        if node.name == "svg" || node.name == "symbol" {
            // A use instance can override either dimension independently. Resolve
            // both against the parent viewport before applying the target viewBox.
            func dimension(_ key: String, basis: Double) throws -> Double {
                if id == 0 { return basis }
                let override = id == root ? parent?[key]?.tokens : nil
                let token = override == nil || override == "auto" ? style[key]?.tokens : override
                return try svgLength(token, basis: basis, viewport: user, fallback: basis)
            }
            let width = try dimension("width", basis: user.width)
            let height = try dimension("height", basis: user.height)
            guard width >= 0, height >= 0 else { throw SVGError.invalidGeometry }
            if width == 0 || height == 0 { return }
            let size = try Size2D(width: width, height: height).checked()
            var mapping = Affine2D.identity
            if let box = try svgViewBox(node.attributes["viewBox"]) {
                mapping = try svgMapping(box, size, node.attributes["preserveAspectRatio"])
                local = try Geometry64.compose(local, mapping)
                childSize = box.size
            } else { childSize = size }
            if id != 0, !style.showsOverflow {
                viewportClip = try Geometry64.inverse(mapping).enclosing(.init(origin: .zero, size: size))
            }
        }
        let world = try Geometry64.compose(transform, local)
        guard let inverse = try? Geometry64.inverse(world) else { return }
        ancestors.insert(id)
        output.commands.append(.push(instance, local))
        let start = output.regions.count
        if let rect = viewportClip {
            try reserve(rect, in: world)
            output.commands.append(try viewportGroup(rect))
        }
        let group = try reserveGroup(style)
        var bounds: Rect2D?
        var children: ArraySlice<Int> = []
        var scope = root, instances = chain
        switch node.name {
        case "svg", "symbol", "g", "a", "marker", "pattern", "mask", "clipPath":
            children = node.children[...]
        case "image":
            if (style["visibility"]?.tokens ?? "visible") == "visible" {
                bounds = try image(id, shapes, world: world, instance: instance, link: link)
            }
        case "text":
            bounds = try drawText(id, root: root, style: style, user: user, world: world,
                                  instance: instance, link: link)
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
                if !path.isEmpty {
                    let measure: PathMeasure
                    if let existing = measures[id] { measure = existing }
                    else {
                        measure = try PathMeasure(path, tolerance: 0.1)
                        if node.geometry != nil { measures[id] = measure }
                    }
                    bounds = measure.bounds
                    let filled = try draw(path, style: style, user: user, measure: measure,
                                          world: world, node: node)
                    if let rule = filled, output.clipping || style["pointer-events"]?.tokens != "none" {
                        output.regions.append(.init(inverse: inverse, measure: measure, rule: rule,
                                                    hit: .init(instance: instance, link: link, text: nil)))
                    }
                    let title = node.children.first { document.nodes[$0].name == "title" }
                    if let label = node.attributes["aria-label"] ?? title.map({ document.nodes[$0].text }) {
                        let bounds = try world.enclosing(measure.bounds)
                        output.labels.append(.init(instance: instance, label: label, role: node.attributes["role"] ?? "img", bounds: bounds))
                    }
                }
            }
        }
        stack.append(Frame(id: id, root: scope, style: style, user: childSize, world: world,
                           chain: instances, link: node.name == "a" ? node.href : link,
                           local: local, groupIndex: group, viewportClip: viewportClip, regionStart: start, bounds: bounds, children: children))
    }
}

extension Affine2D {
    func enclosing(_ rect: Rect2D) throws -> Rect2D {
        let p = rect.origin, q = p + Point2D(rect.size.width, rect.size.height)
        let corners = [p, Point2D(p.x, q.y), q, Point2D(q.x, p.y)].map(map)
        let xs = corners.map(\.x), ys = corners.map(\.y)
        let width = xs.max()! - xs.min()!, height = ys.max()! - ys.min()!
        guard width.isFinite, height.isFinite else { throw SVGError.invalidGeometry }
        return Rect2D(origin: Point2D(xs.min()!, ys.min()!), size: Size2D(width: width, height: height))
    }
}
