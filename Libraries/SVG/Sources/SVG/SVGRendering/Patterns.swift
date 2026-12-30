/**
 * @file Patterns.swift
 * @brief 实现 SVG 路径绘制顺序调度（填充、描边、标记）与 `<pattern>` 平铺绘制。
 */

import Foundation
import GraphicsCore
@_spi(Parsing) @_spi(Values) import CSS

enum PaintBinding {
    case tile(PatternTile)
    case brush(Brush?)
}

struct PatternTile {
    var owner: SceneBuilder?
    let id: Int
    let content: Int
    let tile: Rect2D
    let toUser: Affine2D
    let contentSize: Size2D
    let contentTransform: Affine2D

    func relocated(_ transform: Affine2D) throws -> PatternTile {
        try PatternTile(owner: owner, id: id, content: content, tile: tile,
                        toUser: Geometry64.compose(transform, toUser),
                        contentSize: contentSize, contentTransform: contentTransform)
    }
}

struct PatternReference {
    var owner: SceneBuilder?
    let id: Int
    let fallback: Substring
}

// One binding per channel of a <use> element. Nested context keywords
// forward this source so its bounds and coordinates stay anchored at the host.
final class UsePaintBinding {
    enum Source {
        case pattern(PatternReference)
        case brush(String)
        case resolved(PaintBinding)
    }

    let source: Source
    let style: CSSComputedStyle
    let space: EffectSpace
    let world: Affine2D
    let measuring: Bool
    var probedEmptyBox = false
    var paint: PaintBinding?

    init(source: Source, style: CSSComputedStyle, space: EffectSpace, world: Affine2D, measuring: Bool) {
        self.measuring = measuring
        self.source = source
        self.style = style
        self.space = space
        self.world = world
    }

    static func channel(_ token: String?) -> String? {
        switch token?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "context-fill": return "fill"
        case "context-stroke": return "stroke"
        default: return nil
        }
    }
}

extension SceneBuilder {
    func filterPaint(_ name: String, style: CSSComputedStyle, space: EffectSpace,
                     region: Rect2D, world: Affine2D) throws -> [SVGCommand] {
        guard segments >= 5 else { throw SVGError.limitExceeded }
        segments -= 5
        let path = region.outline
        let pattern = try paintBinding(style[name]?.tokens, style: style, in: space, world: world)
        if case .tile(let tile)? = pattern {
            let saved = output
            defer { output = saved }
            output = Output(target: region, toScene: try Geometry64.compose(saved.toScene, world))
            let paint = try Paint(fill: .color(white()))
            return try patternCommands(tile, path: path, paint: paint, fixed: false, opacity: style.opacity(name + "-opacity"),
                                       space: space, world: .identity, paintArea: region)
        }
        guard let brush = try style.paintBrush(name, in: space,
            resolver: gradients, pattern: pattern, context: output.context, world: world) else { return [] }
        return [.path(path, paint: try Paint(fill: brush), nonScalingStroke: false)]
    }

    /**
     * @brief 按样式的 `paint-order`、图案引用与标记属性向命令流发射路径绘制命令。
     *
     * @param path 图形的二维路径命令序列。
     * @param style 图形元素的计算样式。
     * @param viewport 当前用户坐标系的视口。
     * @param measure 路径的预计算几何度量（含包围盒）。
     * @param world 当前图形到输出空间的累计仿射变换。
     * @param node 对应的 SVG DOM 节点。
     * @return 实际绘制的画刷和描边参数，供命中测试和裁剪参考框使用。
     * @throws 当画笔、图案、标记解析或表面预算检查失败时抛出错误。
     */
    func draw(_ path: [PathElement2D], style: CSSComputedStyle, viewport: Rect2D,
              measure: PathMeasure, world: Affine2D, node: Element, id: Int, shared: PathStyle?) throws -> Paint? {
        if output.clipping {
            let rule: FillRule = style["clip-rule"]?.tokens == "evenodd" ? .evenOdd : .nonZero
            let paint = try Paint(fill: .color(white()), rule: rule)
            output.commands.append(.path(path, paint: paint, nonScalingStroke: false))
            return paint
        }
        let fixed = style["vector-effect"]?.tokens == "non-scaling-stroke"
        // Identical styles can describe paths with different physical lengths.
        let shared = style["path-length"] == nil ? shared : nil
        if let paint = shared?.simplePaint {
            output.commands.append(.path(path, paint: paint, nonScalingStroke: fixed))
            return paint
        }
        let space = EffectSpace(bounds: measure.bounds, viewport: viewport)
        let user = space.user
        let length = styleLengthResolver(id, style: style, user: user)
        let width = try length(style["stroke-width"]?.tokens, "stroke-width")
        var patterns: [String: PaintBinding] = [:]
        for name in ["fill", "stroke"] {
            patterns[name] = try paintBinding(style[name]?.tokens, style: style, in: space, world: world,
                                              strokeWidth: name == "stroke" ? width : nil)
        }
        let dashLength: (String?, String) throws -> Double
        if style["stroke-dasharray"] != nil, measure.length > 0,
           let authored = try style.authorPathLength(length) {
            let scale = measure.length / authored
            // Percent distances use the viewport diagonal. For mixed calc()
            // expressions change the percentage basis before scaling back.
            let mixed = styleLengthResolver(id, style: style, user: user, basis: user.diagonal / scale)
            dashLength = { token, property in
                if token?.hasSuffix("%") == true { return try length(token, property) }
                let value = try mixed(token, property)
                guard value != 0 else { return 0 }
                if !scale.isFinite {
                    // A zero author length makes a positive dash span the
                    // entire contour. Never pass infinities to StrokeStyle.
                    return property == "stroke-dashoffset" ? 0 : measure.length * 2
                }
                return value * scale
            }
        } else {
            dashLength = length
        }
        let paint = try style.svgPaint(in: space, resolver: gradients,
                                       patterns: patterns, context: output.context, world: world,
                                       strokeWidth: width, dashLength: dashLength)
        let order = style["paint-order"].flatMap { CSSSyntax.svgPaintOrder($0.tokens) } ?? ["fill", "stroke", "markers"]
        let markers = try ["marker-start", "marker-mid", "marker-end"].map { property -> MarkerReference? in
            let token = style[property]?.tokens
            if let token, let url = CSSSyntax.address(token[...], quoted: false),
               url.rest.allSatisfy(\.isWhitespace), let imported = importedMarkers[url.url] {
                return MarkerReference(owner: imported.owner, id: imported.id)
            }
            return try reference(token, "marker").map { MarkerReference(owner: nil, id: $0) }
        }
        let marked = markers.contains { $0 != nil }
        let tiled = patterns.values.contains {
            if case .tile = $0 { return true }
            return false
        }
        if !tiled && !marked && order == ["fill", "stroke", "markers"] {
            if let paint {
                output.commands.append(.path(path, paint: paint, nonScalingStroke: fixed))
                // Gradients, URL fallbacks and context paints depend on geometry,
                // marker placement or resource accounting. Resolve them per path.
                if let shared, ["fill", "stroke"].allSatisfy({ key in
                    guard let token = style[key]?.tokens else { return true }
                    return token == "none" || token.hasPrefix("#") || token.hasPrefix("rgb(")
                }) { shared.simplePaint = paint }
            }
        } else {
            for part in order {
                if part == "markers" {
                    if marked {
                        try drawMarkers(path, ignored: node.arcInteriors, ids: markers, width: width,
                                        nonScaling: fixed,
                                        context: paint, patterns: patterns, user: user, world: world,
                                        generatedShape: ["rect", "circle", "ellipse"].contains(node.name))
                    }
                    continue
                }
                let stroke = part == "stroke"
                guard let paint, (stroke ? paint.stroke : paint.fill) != nil else { continue }
                let single = try stroke ? Paint(fill: nil, stroke: paint.stroke, style: paint.style)
                                        : Paint(fill: paint.fill, rule: paint.rule)
                if case .tile(let tile)? = patterns[part] {
                    let commands = try patternCommands(tile, path: path, paint: single, fixed: fixed,
                                                       opacity: style.opacity(part + "-opacity"), space: space, world: world)
                    output.commands += commands
                } else {
                    output.commands.append(.path(path, paint: single, nonScalingStroke: stroke && fixed))
                }
            }
        }
        return paint
    }

    func patternReference(_ token: String?) -> PatternReference? {
        guard let token, let url = CSSSyntax.address(token[...], quoted: false), url.url.hasPrefix("#") else { return nil }
        if let imported = importedPatterns[url.url] {
            return PatternReference(owner: imported.owner, id: imported.id, fallback: url.rest)
        }
        guard let id = document.ids[String(url.url.dropFirst())], document.nodes[id].name == "pattern" else { return nil }
        return PatternReference(id: id, fallback: url.rest)
    }

    func patternNeedsObjectBounds(_ ref: PatternReference) -> Bool {
        let node = (ref.owner ?? self).document.nodes[ref.id]
        let attributes = node.attributes
        if attributes["patternUnits"] != "userSpaceOnUse" { return true }
        if attributes["viewBox"] != nil { return false }
        if let units = attributes["patternContentUnits"] { return units == "objectBoundingBox" }
        // A template may supply content units that the local definition omits.
        return node.href != nil
    }

    func resolvePattern(_ ref: PatternReference, style: CSSComputedStyle, in space: EffectSpace) throws -> PaintBinding {
        if let owner = ref.owner {
            let before = owner.gradients.remaining
            let result = Result { try owner.patternTile(ref.id, in: space) }
            try gradients.charge(before - owner.gradients.remaining)
            if var tile = try result.get() {
                tile.owner = owner
                return .tile(tile)
            }
        } else if let tile = try patternTile(ref.id, in: space) { return .tile(tile) }
        return try .brush(style.paintFallback(ref.fallback).map(Brush.color))
    }

    func paintBinding(_ token: String?, style: CSSComputedStyle, in space: EffectSpace, world: Affine2D,
                      strokeWidth: Double? = nil) throws -> PaintBinding? {
        let channel = UsePaintBinding.channel(token)
        let binding = channel.flatMap { usePaints[$0] }
        let reference = patternReference(token)
        let marker = output.context
        let markerTile = channel.flatMap { marker?.pattern($0) }
        guard binding != nil || reference != nil || markerTile != nil else { return nil }
        if let strokeWidth, strokeWidth <= 0 {
            return .brush(nil)
        }
        if let binding { return try contextualPaint(binding, recipient: style, world: world) }
        if let reference { return try resolvePattern(reference, style: style, in: space) }
        if let marker, let tile = markerTile {
            guard !isActive(tile) else { return .brush(nil) }
            let inverse = try Geometry64.inverse(Geometry64.compose(marker.placement, world))
            return try .tile(tile.relocated(inverse))
        }
        return nil
    }

    // Resolve availability in the source space. Geometry-only probes may use
    // the recipient box while the host is being measured. Never cache that map.
    func contextSource(_ binding: UsePaintBinding, recipient: CSSComputedStyle,
                       probe: Rect2D? = nil) throws -> PaintBinding {
        // A forwarded currentColor depends on each consumer. URL fallbacks
        // and paint servers still resolve once in the host's style and space.
        if case .brush(let token) = binding.source, CSSColorParser.isCurrent(token) {
            return try .brush(.color(recipient.paintColor(token)))
        }
        let paint: PaintBinding
        if let cached = binding.paint {
            paint = cached
        } else {
            if let probe, probe.size.width == 0 || probe.size.height == 0 {
                binding.probedEmptyBox = true
            }
            let space = probe.map { EffectSpace(bounds: $0, viewport: binding.space.viewport) } ?? binding.space
            switch binding.source {
            case .pattern(let ref): paint = try resolvePattern(ref, style: binding.style, in: space)
            case .brush(let token):
                paint = try .brush(binding.style.resolvePaint(token, in: space, resolver: gradients))
            case .resolved(let value): paint = value
            }
            if !binding.measuring { binding.paint = paint }
        }
        if case .tile(let tile) = paint, isActive(tile) {
            guard case .pattern(let ref) = binding.source else { return .brush(nil) }
            return try .brush(binding.style.paintFallback(ref.fallback).map(Brush.color))
        }
        return paint
    }

    private func contextualPaint(_ binding: UsePaintBinding, recipient: CSSComputedStyle,
                                 world: Affine2D) throws -> PaintBinding {
        let paint = try contextSource(binding, recipient: recipient)
        switch paint {
        case .tile(let tile):
            return try .tile(tile.relocated(Geometry64.compose(Geometry64.inverse(world), binding.world)))
        case .brush(.gradient(let gradient)):
            let map = try Geometry64.compose(Geometry64.inverse(world), binding.world)
            return try .brush(.gradient(gradient.relocated(map)))
        case .brush: return paint
        }
    }

    private func isActive(_ tile: PatternTile) -> Bool {
        let active = (tile.owner ?? self).ancestors
        return active.contains(tile.id) || active.contains(tile.content)
    }

    private func patternTile(_ id: Int, in space: EffectSpace) throws -> PatternTile? {
        guard !ancestors.contains(id) else { return nil }
        var current = id, seen = Set<Int>(), content: Int?
        var a: [String: String] = [:]
        while true {
            try gradients.charge()
            guard seen.insert(current).inserted else { break }
            guard seen.count <= document.limits.depth else { throw SVGError.limitExceeded }
            let node = document.nodes[current]
            for name in ["patternUnits", "patternTransform", "patternContentUnits", "viewBox",
                         "preserveAspectRatio", "x", "y", "width", "height"] where a[name] == nil {
                a[name] = node.paintServerAttribute(name)
            }
            if content == nil {
                for child in node.children {
                    try gradients.charge()
                    if Self.renderableElements.contains(document.nodes[child].name) {
                        content = current
                        break
                    }
                }
            }
            guard let href = node.href?.trimmingCharacters(in: .whitespacesAndNewlines), !href.isEmpty else { break }
            guard href.hasPrefix("#") else { throw SVGError.forbiddenResource }
            guard let next = document.ids[String(href.dropFirst())], document.nodes[next].name == "pattern",
                  try gradients.validTemplate(next) else { break }
            current = next
        }
        // A template can reuse an active content node through another pattern ID.
        guard let content, !ancestors.contains(content) else { return nil }
        let (units, base) = try space.units(a["patternUnits"] == "userSpaceOnUse" ? "userSpaceOnUse" : "objectBoundingBox")
        let unitBox = Rect2D(origin: .zero, size: units)
        let tileSpace = EffectSpace(bounds: space.bounds, viewport: unitBox)
        let width = try tileSpace.optionalLength(a["width"], basis: units.width) ?? 0
        let height = try tileSpace.optionalLength(a["height"], basis: units.height) ?? 0
        guard width > 0, height > 0 else { return nil }
        let origin = try Point2D(tileSpace.optionalLength(a["x"], basis: units.width) ?? 0,
                                 tileSpace.optionalLength(a["y"], basis: units.height) ?? 0)
        let tile = Rect2D(origin: origin, size: .init(width: width, height: height))
        do {
            guard let transform = try svgPaintServerTransform(a["patternTransform"], patternGrid: true) else { return nil }
            let origin = try transform == .identity ? nil : gradients.style(id)["transform-origin"]?.tokens
            let anchored = try svgApplyTransformOrigin(transform, origin, reference: unitBox, viewport: space.user)
            let toUser = try Geometry64.compose(base, anchored)
            _ = try Geometry64.inverse(toUser)
            guard let (size, mapping) = try patternContents(a, tile: tile, space: space, base: base) else { return nil }
            _ = try Geometry64.inverse(mapping)
            return PatternTile(id: id, content: content, tile: tile, toUser: toUser,
                               contentSize: size, contentTransform: mapping)
        } catch GraphicsValueError.singular { return nil }
        catch GraphicsValueError.nonFinite { return nil }
    }

    private func patternContents(_ a: [String: String], tile: Rect2D, space: EffectSpace,
                                 base: Affine2D) throws -> (Size2D, Affine2D)? {
        let box: Rect2D?
        do { box = try svgViewBox(a["viewBox"]) }
        catch SVGError.invalidGeometry { return nil }
        if let box {
            guard !box.size.isEmptyViewBox else { return nil }
            // Fit in the tile's user-space dimensions before converting back
            // to tile units. A non-square object box must not distort "meet".
            let size = Size2D(width: tile.size.width * base.a, height: tile.size.height * base.d)
            let mapping: Affine2D
            do { mapping = try svgMapping(box, size, a["preserveAspectRatio"]) }
            catch SVGError.invalidGeometry { mapping = try svgMapping(box, size, nil) }
            let normalization = Affine2D(a: 1 / base.a, b: 0, c: 0, d: 1 / base.d,
                                         tx: tile.origin.x, ty: tile.origin.y)
            return (box.size, try Geometry64.compose(normalization, mapping))
        }
        let (size, map) = try space.units(a["patternContentUnits"] == "objectBoundingBox" ? "objectBoundingBox" : "userSpaceOnUse")
        // Both unit maps are axis-aligned. Convert their scales while
        // keeping the content origin local to the tile's x and y.
        let mapping = Affine2D(a: map.a / base.a, b: 0, c: 0, d: map.d / base.d,
                               tx: tile.origin.x, ty: tile.origin.y)
        return (size, mapping)
    }

    func preparePatternContent(_ pattern: PatternTile, world: Affine2D) throws -> SVGInstance {
        let tile = pattern.tile
        let placement = try Geometry64.compose(world, pattern.toUser)
        try reserve(tile, in: placement)
        let builder = try pattern.owner.map { try patternBuilder(from: $0) } ?? self
        let k = builder.key(builder.document.nodes[pattern.id].attributes["id"] ?? "pattern")
        let commands = try builder.expand(pattern.content, key: k, user: pattern.contentSize, mapping: pattern.contentTransform,
                              placement: placement, target: tile).commands
        if builder !== self { try adoptExternal(builder) }
        table[k] = commands
        return k
    }

    func patternCommands(_ pattern: PatternTile, path: [PathElement2D], paint: Paint, fixed: Bool, opacity: Double,
                         space: EffectSpace, world: Affine2D, paintArea: Rect2D? = nil,
                         coverage: SVGCommand? = nil, prepared: SVGInstance? = nil) throws -> [SVGCommand] {
        let tile = pattern.tile
        let k = try prepared ?? preparePatternContent(pattern, world: world)
        var mask: SVGInstance?
        var area = paintArea ?? space.bounds
        if let coverage {
            let ink = key("pattern-coverage")
            table[ink] = [coverage]
            mask = ink
        } else if paint.stroke != nil {
            let stroke = key("pattern-stroke")
            table[stroke] = [.path(path, paint: paint, nonScalingStroke: fixed)]
            mask = stroke
            if paintArea == nil { area = try Geometry64.inverse(world).enclosing(output.target) }
        }
        let draw = SVGCommand.pattern(mask == nil ? path : area.outline, rule: paint.rule,
                                      content: k, tile: tile, toUser: pattern.toUser)
        guard mask != nil || opacity < 1 else { return [draw] }
        try reserve(area, in: world, copies: mask == nil ? 1 : 2)
        return [.beginGroup(.init(opacity: opacity, clip: nil, mask: mask,
                                  maskMode: .alpha, filters: [], region: area)), draw, .endGroup]
    }
}
