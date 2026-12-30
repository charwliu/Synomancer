/**
 * @file TextScene.swift
 * @brief 实现 SVG `<text>` 与 `<textPath>` 的文本布局调度、装饰绘制、裁剪轮廓、命中区域及无障碍标签生成。
 */

import Foundation
@_spi(Values) @_spi(Parsing) import CSS
import GraphicsCore

// Capture final placement, including text subsequently converted to paths.
// Ignore shaping probes and geometry-only passes for <use>.
@_spi(Testing) public enum SVGFontTrace {
    public typealias Observer = @Sendable ([String], TextBlob, String?) throws -> Void
    @TaskLocal public static var observer: Observer?
}

private struct TextGuide {
    let measure: PathMeasure
    // No finite start for a nonzero distance on a zero-calibrated guide.
    let offset: Double?
    let closed: Bool
    let singleContour: Bool
    let warp: TextWarp?
}

private struct TextInk {
    let part: TextPart
    let layout: SVGTextLayout
    let path: [PathElement2D]
    let fixedStroke: [PathElement2D]?
    let glyphEnds: [Int]
    let measure: PathMeasure
    let objectBounds: Rect2D
    let warp: TextWarp?
}

struct InlineTextGroup {
    let isolated: Bool
    let node: Int
    let index: Int
    let regionStart: Int
    let commandStart: Int
}

extension SceneBuilder {
    /// Resolve before collecting characters so a missing guide cannot move
    /// the cursor, split an anchor chunk or enter the accessibility text.
    func textPathTarget(_ id: Int) throws -> Int? {
        let node = document.nodes[id]
        if node.geometry != nil { return id }
        guard let ref = node.href, !ref.isEmpty else { return nil }
        let key: String
        if ref.hasPrefix("#") {
            key = String(ref.dropFirst())
        } else if node.attributes["path"] != nil, document.ids[ref] != nil,
                  !ref.contains(where: { "/:#?".contains($0) }) {
            // Some SVG 2 files use a bare local ID as the fallback.
            key = ref
        } else { throw SVGError.forbiddenResource }
        guard let target = document.ids[key] else { throw SVGError.missingResource(ref) }
        guard target != id else { throw SVGError.cyclicReference }
        switch document.nodes[target].name {
        case "path", "rect", "circle", "ellipse", "line", "polygon", "polyline": return target
        default: return nil
        }
    }

    private func textPath(_ id: Int, user: Size2D, world: Affine2D,
                          styles: [Int: CSSComputedStyle]) throws -> TextGuide {
        let node = document.nodes[id]
        let side = node.attributes["side"] ?? "left"
        let method = node.attributes["method"] ?? "align"
        // Only "right" reverses the path. An invalid side uses the default left.
        guard method == "align" || method == "stretch" else { throw SVGError.unsupported("textPath") }
        var path: [PathElement2D]
        var calibration: Double?
        let transform: Affine2D
        if let inline = node.geometry {
            path = inline
            transform = .identity
        } else {
            guard let target = try textPathTarget(id) else { throw SVGError.invalidGeometry }
            var shape = document.nodes[target]
            let style = try gradients.style(target)
            calibration = try style.authorPathLength(styleLengthResolver(target, style: style, user: user,
                                                                         usingSceneAncestry: false))
            if shape.name == "path", let tokens = style["d"]?.tokens {
                try shape.applyCSSPath(tokens, limit: segments)
            }
            let shapes = Shapes(user: user, viewport: viewport.size, style: style, node: shape)
            (path, transform) = try textGuideGeometry(shapes, id: target, world: world)
        }
        guard path.count <= segments else { throw SVGError.limitExceeded }
        segments -= path.count
        // Measure in local coordinates, with a viewport-space error bound.
        let scale = 0.5 * (hypot(world.a + world.d, world.b - world.c)
                         + hypot(world.a - world.d, world.b + world.c))
        let afterStart = path.dropFirst()
        let singleContour = !afterStart.dropLast().contains(.close) && !afterStart.contains {
            if case .move = $0 { return true }
            return false
        }
        let closed = singleContour && path.last == .close
        let guide = side == "right" ? try reversedGuide(path, transform: transform) : path.map { $0.mapped(transform) }
        let stretch = method == "stretch"
        if stretch, guide.dropFirst().contains(where: { if case .move = $0 { return true }; return false }) {
            // Never bridge a jump between disconnected contours with glyph ink.
            throw SVGError.unsupported("stretch across subpaths")
        }
        let measure = try PathMeasure(guide, tolerance: (stretch ? 0.001 : 0.05) / max(1, scale))
        guard measure.length > 0 else { throw SVGError.invalidGeometry }
        guard let style = styles[id] else { throw SVGError.invalidGeometry }
        func resolve(_ basis: Double) throws -> Double {
            let length = styleLengthResolver(id, style: style, user: user, basis: basis, inlineStyles: styles)
            return try length(node.attributes["startOffset"], "startOffset")
        }
        // Resolve mixed percentages and textPath font units in the author's
        // coordinate system, then map the starting distance onto the guide.
        let offset: Double?
        if let calibration, calibration == 0 {
            offset = try resolve(0) == 0 ? resolve(measure.length) : nil
        } else if let calibration {
            let distance = try resolve(calibration) / calibration * measure.length
            offset = distance.isFinite ? distance : nil
        } else {
            offset = try resolve(measure.length)
        }
        let start = offset.map { closed ? measure.wrappedDistance($0) : $0 }
        return TextGuide(measure: measure, offset: start, closed: closed,
                         singleContour: singleContour,
                         warp: stretch ? TextWarp(guide: measure, scale: max(1, scale), closed: closed) : nil)
    }

    /**
     * @brief 收集、塑形并绘制指定 `<text>` 节点子树，向场景输出字形、装饰线、命中区域及无障碍文本标签。
     *
     * @param id `<text>` 元素在 `document.nodes` 中的索引。
     * @param style `<text>` 元素的 CSS 计算样式。
     * @param viewport 当前用户坐标系的视口。
     * @param world 当前 `<text>` 元素到世界空间的仿射变换。
     * @param instance 当前场景实例标识，用于命中记录与无障碍标签归属。
     * @param link 从外层 `<a>` 元素继承的超链接地址（如有）。
     * @param inheritedLanguage 从当前渲染实例的祖先继承的语言声明（如有）。
     * @param needsStroke 是否需要为裁剪或变换原点收集描边框。
     * @param project 在合并局部范围前，将各片段的填充框和描边框传给祖先测量。
     * @return 字形单元的填充框和按需收集的描边框，均为文字局部坐标。
     * @throws SVGError 当缺少文本提供器、片段边界切分字素簇、样式/路径/锚点不受支持或资源超限时抛出。
     */
    func drawText(_ id: Int, tree: Tree, style: CSSComputedStyle, viewport: Rect2D, world: Affine2D,
                  instance: SVGInstance, link: String?, inheritedLanguage: String?,
                  needsStroke: Bool, project: (Rect2D, Rect2D?, TextProjection, TextPen?) throws -> Void) throws -> (fill: Rect2D?, stroke: Rect2D?) {
        let user = viewport.size
        let content = TextContent(self, tree: tree, user: user)
        let language = inheritedLanguage.flatMap { $0.isEmpty ? nil : $0 }
        let base = try FontRequest(descriptor: .init(families: ["serif"]), size: 16, style: .normal,
                                   language: language, script: nil, features: FontFeatures([:]), orientation: .horizontal)
        let preserve = inheritedTextAttribute(for: id, \.preservesXMLSpace) ?? false
        try content.collect(id, style: style, parent: base, parentSize: base.size, path: nil, link: link, preserve: preserve)
        guard !content.parts.isEmpty else { return (nil, nil) }
        try gradients.charge(content.positions.count)
        guard let text = try documentTextProvider(for: content.parts) else { throw SVGError.unsupported("text provider") }
        let map = TextIndexMap(content.value)
        try content.alignGraphemes(map)
        guard !content.parts.isEmpty else { return (nil, nil) }
        if let first = content.parts.first, first.range.lowerBound == 0,
           let paint = try cascade.firstLetterPaint(for: id, in: tree, base: first.style,
                                                     inShadowTree: tree.instanceRoot != nil),
           let character = content.value.first {
            let end = character.unicodeScalars.count
            if end < first.range.upperBound {
                guard content.parts.count < 4096 else { throw SVGError.limitExceeded }
                var rest = first
                rest.range = end..<first.range.upperBound
                content.parts[0].range = 0..<end
                content.parts.insert(rest, at: 1)
            }
            content.parts[0].style = paint
        }
        try content.splitVerticalRuns()
        if let shaper = text as? any SVGTextShaper {
            try content.layoutLines(map, shaper: shaper)
            guard !content.parts.isEmpty else { return (nil, nil) }
        }
        var cursor = Point2D.zero
        var line: TextGuide?
        var pathID: Int?
        var bounds, strokeBounds: Rect2D?
        var visibleInkBounds: Rect2D?
        // A change of style does not end an anchored chunk. Shape each styled
        // fragment once, and share its advance with the positioning pass.
        var prepared: [Int: TextBlob] = [:]
        var anchorShift: [Int: (amount: Double, anchor: SVGTextAnchor)] = [:]
        var anchorContinuation: [Int: Double] = [:]
        func textAnchor(_ part: TextPart) -> SVGTextAnchor {
            // Both axes position the shaped chunk from its low-coordinate edge.
            // RTL swaps the logical edges without reversing the shaped runs.
            let rtl = part.style["direction"]?.tokens.lowercased() == "rtl"
            switch part.style["text-anchor"]?.tokens.lowercased() {
            case "middle": return .middle
            case "end": return rtl ? .start : .end
            default: return rtl ? .end : .start
            }
        }
        let shaper = text as? any SVGTextShaper
        let traversal = try shaper.map { try content.visualParts(root: id, map: map, shaper: $0) } ?? Array(content.parts.indices)
        try content.kernOutlineSpans(using: text, map: map, traversal: traversal)
        let reordered = !traversal.elementsEqual(content.parts.indices)
        func shape(_ part: TextPart, _ input: GraphicsCore.TextRange, using shaper: any SVGTextShaper) throws -> TextBlob {
            if let joined = part.joined { return joined }
            let font = try part.shapingFont()
            if part.font.orientation == .horizontal {
                return try shaper.shape(input, font: font, bidi: part.bidi)
            }
            return try shaper.shape(input, font: font)
        }
        var patternOwners = Set<Int>()
        if output.useGeometry == nil && !output.clipping {
            for part in content.parts {
                for channel in ["fill", "stroke"] {
                    if let reference = patternReference(part.style[channel]?.tokens), patternNeedsObjectBounds(reference) {
                        patternOwners.insert(content.paintOwner(channel, at: part.node))
                    }
                }
                for source in content.decorationSources(at: part.node).compactMap({ $0 }) {
                    if let reference = patternReference(content.styles[source]?["fill"]?.tokens),
                       patternNeedsObjectBounds(reference) {
                        patternOwners.insert(content.paintOwner("fill", at: source))
                    }
                }
            }
        }
        var objectBounds: [Int: Rect2D] = [:]
        var pendingInk: [TextInk] = []
        var lengthAdjustments: [ArraySlice<TextLengthAdjustment>] = []
        let effectStyles = try output.clipping || output.useGeometry != nil ? [:] :
            content.styles.filter { node, style in
                guard node != id else { return false }
                // Keep the backdrop and effects of each inline element intact
                // across positioned fragments and nested spans.
                return try groupParameters(style) != nil
            }
        let boundsOwners = patternOwners.union(effectStyles.keys)
        let strokeOwners = Set(effectStyles.keys.filter {
            projectedClipBox(effectStyles[$0]?["clip-path"]?.tokens) == .stroke
        })
        var inlineStrokeBounds: [Int: Rect2D] = [:]
        func include(_ cells: Rect2D, for part: TextPart, projection: TextProjection) throws {
            // Project each span before union and before visibility suppresses its ink.
            var pen: TextPen?
            var stroke: Rect2D?
            func measuredStroke() throws -> Rect2D {
                if let stroke { return stroke }
                pen = try textPen(cells, id: part.node, inlineStyles: content.styles, style: part.style, user: user, world: world)
                let box = try expandedStrokeBounds(cells, padding: textPadding(pen, in: .identity))
                stroke = box
                return box
            }
            if needsStroke { _ = try measuredStroke() }
            try project(cells, stroke, projection, pen)
            bounds = try bounds.map { try $0.union(cells) } ?? cells
            if let stroke {
                strokeBounds = try strokeBounds.map { try $0.union(stroke) } ?? stroke
            }
            // Inline clips share a single local box across all positioned runs
            // and descendants. Filters and pattern units still use the fill box.
            guard !boundsOwners.isEmpty else { return }
            var ancestor: Int? = part.node
            while let current = ancestor {
                if boundsOwners.contains(current) {
                    objectBounds[current] = try objectBounds[current].map { try $0.union(cells) } ?? cells
                    if strokeOwners.contains(current) {
                        let box = try measuredStroke()
                        inlineStrokeBounds[current] = try inlineStrokeBounds[current].map { try $0.union(box) } ?? box
                    }
                }
                ancestor = current == id ? nil : document.nodes[current].parent
            }
        }
        var inlineGroups: [InlineTextGroup] = []
        func updateInlineGroups(for node: Int?) throws {
            guard !effectStyles.isEmpty else { return }
            var owners: [Int] = []
            var ancestor = node
            while let current = ancestor, current != id {
                try gradients.charge()
                if effectStyles[current] != nil { owners.append(current) }
                ancestor = document.nodes[current].parent
            }
            owners.reverse()
            let shared = zip(inlineGroups, owners).prefix { $0.node == $1 }.count
            while inlineGroups.count > shared {
                let group = inlineGroups.removeLast()
                guard let style = effectStyles[group.node] else { throw SVGError.invalidDocument }
                try finishGroup(group.index, style: style, bounds: objectBounds[group.node], user: user, world: world,
                                start: group.regionStart, commandStart: group.commandStart, referenceViewport: viewport,
                                clipBounds: inlineStrokeBounds[group.node], element: group.node,
                                inlineAncestors: inlineGroups)
            }
            for owner in owners.dropFirst(shared) {
                let commandStart = output.commands.count
                guard let style = effectStyles[owner], let index = try reserveGroup(style) else {
                    throw SVGError.invalidDocument
                }
                inlineGroups.append(.init(isolated: style["isolation"]?.tokens.lowercased() == "isolate",
                                          node: owner, index: index, regionStart: output.regions.count,
                                          commandStart: commandStart))
            }
        }
        var bands: [CSSDecorationLine: DecorationBand] = [:]
        func emit(_ ink: TextInk) throws {
            // Position lists and nested spans can split one element into
            // multiple layouts. Composite its effects once over all of them.
            let previousGroup = inlineGroups.last?.node
            try updateInlineGroups(for: ink.part.node)
            if previousGroup != inlineGroups.last?.node { bands = [:] }
            try emitTextInk(ink, content: content, root: id, viewport: viewport, world: world, instance: instance,
                            objectBounds: objectBounds, insideOwnGroup: inlineGroups.last?.node == ink.part.node,
                            bands: &bands)
        }
        let adjustLengths = !content.lengths.isEmpty ||
            shaper != nil && content.parts.contains(where: {
                $0.letterSpacing != 0 || $0.wordSpacing != 0 || ($0.kerning ?? 0) != 0
            })
        if adjustLengths || (shaper != nil && content.parts.count > 1) {
            guard let shaper else { throw SVGError.unsupported("textLength shaper") }
            for (index, part) in content.parts.enumerated() {
                let hasDeltas = content.positions[part.range].dropFirst().contains { $0.dx != nil || $0.dy != nil }
                guard adjustLengths || hasDeltas else { continue }
                try Task.checkCancellation()
                let input = try map.range(part.range, in: .unicodeScalar)
                let blob = try shape(part, input, using: shaper)
                prepared[index] = blob
                guard hasDeltas, let mapping = blob.mapping else { continue }
                guard mapping.coverage == input else { throw SVGError.invalidGeometry }
                // Carry into a styled continuation, never into a new text chunk.
                var limit = part.range.upperBound
                if index + 1 < content.parts.count {
                    let next = content.parts[index + 1]
                    let p = content.positions[limit]
                    if next.pathID == part.pathID, next.font.orientation == part.font.orientation,
                       p.x == nil, p.y == nil { limit += 1 }
                }
                for cluster in mapping.clusters where cluster.source.bounds.count > 1 {
                    content.carryDeltas(in: cluster.source.bounds, until: limit)
                }
            }
            if adjustLengths {
                lengthAdjustments = try content.lengthAdjustments(shaped: prepared, traversal: traversal)
            }
        }
        if let shaper {
            var first = 0
            while first < content.parts.count {
                let start = content.parts[first]
                var end = first + 1
                while end < content.parts.count {
                    let next = content.parts[end]
                    let p = content.positions[next.range.lowerBound]
                    if next.pathID != start.pathID || next.font.orientation != start.font.orientation ||
                        p.x != nil || p.y != nil { break }
                    end += 1
                }
                let anchor = textAnchor(start)
                if anchor == .start {
                    // The first fragment owns the chunk anchor. A relative
                    // continuation must not re-anchor itself on either axis.
                    for index in (first + 1)..<end {
                        // Closed-path wrapping still uses the fragment's own anchor.
                        anchorShift[index] = (0, textAnchor(content.parts[index]))
                    }
                } else if end > first + 1 {
                    let vertical = start.font.orientation != .horizontal
                    var advance = 0.0
                    var extent = TextAnchorExtent()
                    // Measure in the same visual order as the positioning pass.
                    // The first glyph cluster need not start at the logical head.
                    var leading: Int?
                    for index in traversal[first..<end] {
                        let item = content.parts[index]
                        let input = try map.range(item.range, in: .unicodeScalar)
                        let blob = try prepared[index] ?? shape(item, input, using: shaper)
                        prepared[index] = blob
                        if leading == nil { leading = blob.mapping?.clusters.first?.source.bounds.lowerBound }
                        let fontScales = try blob.sizeAdjustScales(item.fontSizeAdjust)
                        if !lengthAdjustments.isEmpty, let mapping = blob.mapping {
                            for (cluster, adjustment) in zip(mapping.clusters, lengthAdjustments[index]) {
                                let width = cluster.inlineWidth(in: mapping) * (fontScales?[cluster.runIndex] ?? 1)
                                advance += adjustment.advance(width)
                                let scalar = cluster.source.bounds.lowerBound
                                let position = content.positions[scalar]
                                let offset = scalar == leading ? 0 : (vertical ? position.dy : position.dx) ?? 0
                                extent.append(width: width, adjustment: adjustment, offset: offset)
                            }
                        } else {
                            for (runIndex, run) in blob.runs.enumerated() {
                                let width = run.glyphs.reduce(0.0) { $0 + run.inlineAdvance(of: $1) }
                                advance += width * (fontScales?[runIndex] ?? 1)
                            }
                        }
                        advance += content.positions[item.range].reduce(0.0) { $0 + ((vertical ? $1.dy : $1.dx) ?? 0) }
                        anchorShift[index] = (0, anchor)
                    }
                    let initial = content.positions[leading ?? start.range.lowerBound]
                    advance -= (vertical ? initial.dy : initial.dx) ?? 0
                    let shift = extent.shift(for: anchor, advance: advance)
                    anchorShift[first] = (shift, anchor)
                    anchorContinuation[end - 1] = shift
                }
                if traversal[first] != first {
                    // The logical first fragment owns the anchor and initial pen,
                    // even when another styled run is drawn at the left edge.
                    let from = start.range.lowerBound
                    let to = content.parts[traversal[first]].range.lowerBound
                    content.positions[to].x = content.positions[from].x
                    content.positions[to].y = content.positions[from].y
                    content.positions[from].x = nil
                    content.positions[from].y = nil
                    if anchor == .start { anchorShift[first] = (0, anchor) }
                }
                first = end
            }
        }
        for (ordinal, index) in traversal.enumerated() {
            let part = content.parts[index]
            try Task.checkCancellation()
            if part.pathID != pathID {
                let first = content.positions[part.range.lowerBound]
                if part.pathID == nil, let guide = line, first.x == nil, first.y == nil {
                    // Resume ordinary text at the end of the guide. A closed
                    // guide completes a lap at its offset starting point.
                    cursor = try guide.measure.sample(distance: guide.closed ? (guide.offset ?? 0) : guide.measure.length).point
                } else {
                    cursor = .zero
                }
                pathID = part.pathID
                line = try pathID.map {
                    try textPath($0, user: user, world: world, styles: content.styles)
                }
            }
            if let line, line.offset == nil { continue }
            let input = try map.range(part.range, in: .unicodeScalar)
            let placements = try part.range.map { i -> SVGTextPlacement in
                let p = content.positions[i]
                let first = i == part.range.lowerBound
                let point = try map.range(i..<i, in: input.unit)
                let shift = anchorShift[ordinal]?.amount ?? 0
                let vertical = part.font.orientation != .horizontal
                let x = first ? (p.x ?? cursor.x) - (vertical ? 0 : shift) : p.x
                let y = first ? (p.y ?? cursor.y) - (vertical ? shift : 0) : p.y
                return SVGTextPlacement(point: point, x: x, y: y, dx: p.dx, dy: p.dy, radians: p.radians)
            }
            let anchor = textAnchor(part)
            var request = SVGTextRequest(font: try part.layoutFont(), input: input, style: part.style, positions: placements,
                                         baseline: cursor.y, anchor: anchorShift[ordinal] == nil ? anchor : .start,
                                         path: line?.measure, startOffset: line?.offset ?? 0)
            if line?.closed == true { request.closedPathAnchor = anchorShift[ordinal]?.anchor ?? anchor }
            request.usesPathChord = line?.singleContour == true
            if !lengthAdjustments.isEmpty { request.lengthAdjustments = lengthAdjustments[index] }
            request.baselineShift = part.baselineShift
            request.fontSizeAdjust = part.fontSizeAdjust
            request.baselineTable = content.resolvedBaseline(part.baselineTable)
            let layout: SVGTextLayout
            let warp = line?.warp
            if let warp {
                guard let shaper else { throw SVGError.unsupported("stretch shaper") }
                let blob = try prepared.removeValue(forKey: index) ?? shape(part, input, using: shaper)
                layout = try request.positioned(blob, warp: warp, remaining: &segments)
            } else if let blob = prepared.removeValue(forKey: index) {
                layout = try request.positioned(blob)
            } else if part.sideways || part.font.orientation == .horizontal, let shaper {
                layout = try request.positioned(shape(part, input, using: shaper))
            } else {
                layout = try text.layout(request)
            }
            guard layout.geometry.mapping.coverage == input else { throw SVGError.invalidGeometry }
            if let next = layout.next { cursor = next }
            else if let last = layout.geometry.mapping.carets.last(where: { $0.point.bounds.lowerBound == part.range.upperBound }) {
                cursor = last.position
            }
            if let shift = anchorContinuation[ordinal] {
                // Absolute positioning of the next chunk uses the pen before anchoring.
                cursor = cursor + (part.font.orientation == .horizontal ? Point2D(shift, 0) : Point2D(0, shift))
            }
            guard !layout.text.runs.isEmpty else { continue }
            let projection = try TextCellProjection(layout, range: input)
            let cells = try layout.cellBounds ?? projection.bounds(in: .identity) { try gradients.charge($0) }
            if let cells {
                try include(cells, for: part, projection: .cells(projection))
            }
            if cells != nil, output.useGeometry != nil { continue }
            let visible = (part.style["visibility"]?.tokens ?? "visible") == "visible"
            if visible, output.useGeometry == nil {
                try SVGFontTrace.observer?(request.font.descriptor.families, layout.text,
                                           (layout.text.fonts as? SVGOutlineFont)?.declaredFamily)
                if warp == nil { try fonts.retain(layout.text) }
            }
            let fixed = part.style["vector-effect"]?.tokens == "non-scaling-stroke"
            let patterned = ["fill", "stroke"].contains { channel in
                let token = part.style[channel]?.tokens
                return token == "context-fill" || token == "context-stroke" || patternReference(token) != nil
            }
            let ink = try outlines(layout.text, vectorOnly: warp != nil, fixed: fixed, patterned: patterned)
            var ends = ink.glyphEnds
            let path = try warp?.path(ink.path, glyphEnds: &ends, remaining: &segments) ?? ink.path
            guard !path.isEmpty else { continue }
            let measure = try PathMeasure(path, tolerance: 0.05)
            if cells == nil {
                try include(measure.bounds, for: part, projection: .outline(path))
            }
            if !visible || output.useGeometry != nil { continue }
            visibleInkBounds = try visibleInkBounds.map { try $0.union(measure.bounds) } ?? measure.bounds
            let drawing = TextInk(part: part, layout: layout, path: path, fixedStroke: fixed ? (ink.vectors ?? path) : nil,
                                  glyphEnds: ends, measure: measure,
                                  objectBounds: cells ?? measure.bounds, warp: warp)
            if patternOwners.isEmpty && !reordered {
                try emit(drawing)
            } else {
                pendingInk.append(drawing)
            }
        }
        // Object-box paint spans scope the entire element, even if a child
        // changes its paint or glyphs are placed in several anchored chunks.
        // Preserve DOM painting order and a single group for each inline effect.
        if reordered { pendingInk.sort { $0.part.range.lowerBound < $1.part.range.lowerBound } }
        for drawing in pendingInk {
            try emit(drawing)
        }
        try updateInlineGroups(for: nil)
        if let visibleInkBounds {
            output.labels.append(.init(instance: instance, label: document.nodes[id].attributes["aria-label"] ?? content.value,
                                       role: "text", bounds: try world.enclosing(visibleInkBounds)))
        }
        return (bounds, strokeBounds)
    }

    private func emitTextInk(_ ink: TextInk, content: TextContent, root: Int, viewport: Rect2D, world: Affine2D,
                             instance: SVGInstance, objectBounds: [Int: Rect2D], insideOwnGroup: Bool,
                             bands: inout [CSSDecorationLine: DecorationBand]) throws {
        let previous = bands
        bands = [:]
        try Task.checkCancellation()
        let part = ink.part
        let inverse = try Geometry64.inverse(world)
        let hit = SVGHit(instance: instance, link: part.link, text: nil)
        if output.clipping {
            let paint = try Paint(fill: .color(white()))
            output.commands.append(.path(ink.path, paint: paint, nonScalingStroke: false))
            output.regions.append(Region(inverse: inverse, measure: ink.measure, rule: .nonZero, hit: hit))
            return
        }
        let space = EffectSpace(bounds: ink.measure.bounds, viewport: viewport)
        let user = space.user
        func resolve(_ node: Int, _ style: CSSComputedStyle) throws -> (Paint?, [String: PaintBinding]) {
            let length = styleLengthResolver(node, style: style, user: user, inlineStyles: content.styles)
            let width = try length(style["stroke-width"]?.tokens, "stroke-width")
            var patterns: [String: PaintBinding] = [:]
            for name in ["fill", "stroke"] {
                let bounds = objectBounds[content.paintOwner(name, at: node)] ?? space.bounds
                patterns[name] = try paintBinding(style[name]?.tokens, style: style,
                    in: EffectSpace(bounds: bounds, viewport: viewport), world: world,
                    strokeWidth: name == "stroke" ? width : nil)
            }
            let paint = try style.svgPaint(in: space, resolver: gradients, patterns: patterns,
                context: output.context, world: world, strokeWidth: width, dashLength: length)
            return (paint, patterns)
        }
        let (paint, patterns) = try resolve(part.node, part.style)
        // SVG 1.1 text-decoration: a descendant declaration replaces the inherited
        // decoration. A change of glyph paint alone does not replace it.
        let layers = try part.style.decorations()
        let svg11 = document.nodes[0].svg11
        let decorations = svg11 ? layers.suffix(1) : layers[...]
        guard paint != nil || !decorations.isEmpty else { return }
        let commandStart = output.commands.count
        let groupIndex = try part.node == root || insideOwnGroup ? nil : reserveGroup(part.style)
        let start = output.regions.count
        var decorationPaints: [Int: DecorationInk] = [:]
        let sources = content.decorationSources(at: part.node)
        for index in decorations.indices where sources.indices.contains(index) {
            guard let source = sources[index], let style = content.styles[source] else { continue }
            let (owner, bindings) = try source == part.node ? (paint, patterns) : resolve(source, style)
            if case .tile(let tile)? = bindings["fill"] {
                decorationPaints[index] = .tile(tile, try style.opacity("fill-opacity"))
                continue
            }
            let fromFont = style["text-decoration-thickness"]?.tokens.lowercased() == "from-font"
            if case .tile? = bindings["stroke"] {
                // The placeholder white mask paint must not escape the pattern.
                decorationPaints[index] = .brush(owner?.fill, fromFont: fromFont)
            } else if let owner, owner.stroke != nil, decorations[index].style == .solid {
                decorationPaints[index] = .band(owner, source: source)
            } else {
                decorationPaints[index] = .brush(owner?.fill, fromFont: fromFont)
            }
        }
        let foreground = try decorations.isEmpty ? [] :
            drawDecorations(decorations, layout: ink.layout, content: content, part: part, user: user, warp: ink.warp,
                            bindings: decorationPaints, world: world,
                            previous: groupIndex == nil ? previous : [:], bands: &bands)
        if groupIndex != nil { bands = [:] }
        if let paint {
            try drawTextPaint(ink.layout, path: ink.path, fixedStroke: ink.fixedStroke,
                              glyphEnds: ink.glyphEnds, measure: ink.measure,
                              paint: paint, style: part.style,
                              patterns: patterns, space: space, world: world, warped: ink.warp != nil)
        }
        // A continued strike has one span and one decoration layer.
        // Record its final slot only after glyph paint has emitted its commands.
        bands[.lineThrough]?.command = output.commands.count
        output.commands += foreground
        if let paint, part.style["pointer-events"]?.tokens != "none" {
            output.regions.append(Region(inverse: inverse, measure: ink.measure, rule: paint.rule, hit: hit,
                                         text: ink.layout.geometry))
        }
        if let index = groupIndex {
            try finishGroup(index, style: part.style, bounds: ink.objectBounds, user: user, world: world,
                            start: start, commandStart: commandStart, referenceViewport: viewport)
        }
    }

    private func drawTextPaint(_ layout: SVGTextLayout, path: [PathElement2D], fixedStroke: [PathElement2D]?,
                               glyphEnds: [Int], measure: PathMeasure, paint: Paint,
                               style: CSSComputedStyle, patterns: [String: PaintBinding], space: EffectSpace,
                               world: Affine2D, warped: Bool) throws {
        func command(_ paint: Paint) -> SVGCommand {
            warped ? .path(path, paint: paint, nonScalingStroke: false) : .glyphs(layout, paint: paint)
        }
        let order = style["paint-order"].flatMap { CSSSyntax.svgPaintOrder($0.tokens) } ?? ["fill", "stroke", "markers"]
        let tiled = patterns.values.contains { if case .tile = $0 { return true }; return false }
        let strokeFirst = order.first(where: { $0 != "markers" }) == "stroke"
        // Fixed strokes index only vector outlines. If a run includes bitmap
        // glyphs, keep the glyph mask below instead of painting their boxes.
        var splitPattern = false
        var preparedTile: SVGInstance?
        if !warped, tiled, glyphEnds.count > 1, glyphEnds.last == path.count {
            // Preserve glyph rasterization for a single full-opacity paint.
            // Two passes must interleave, and fractional paint opacity must
            // apply separately to each glyph before source-over.
            if paint.fill != nil && paint.stroke != nil {
                splitPattern = true
            } else {
                let name = paint.fill != nil ? "fill" : "stroke"
                splitPattern = try style.opacity(name + "-opacity") < 1
                if !splitPattern, case .tile(let tile)? = patterns[name] {
                    let content = try preparePatternContent(tile, world: world)
                    preparedTile = content
                    splitPattern = try !opaquePatternCell(content, tile: tile.tile)
                }
            }
        }
        if glyphEnds.count > 1, warped || splitPattern {
            // Resolve each tile once against the run. Only coverage and paint
            // order belong to individual glyphs, including their counters.
            typealias TilePass = (tile: PatternTile, content: SVGInstance, opacity: Double)
            var passes: [(paint: Paint, fixed: Bool, pattern: TilePass?)] = []
            for name in order where name != "markers" {
                let stroke = name == "stroke"
                guard (stroke ? paint.stroke : paint.fill) != nil else { continue }
                let single = try stroke ? Paint(fill: nil, stroke: paint.stroke, style: paint.style)
                                        : Paint(fill: paint.fill, rule: paint.rule)
                var pattern: TilePass?
                if case .tile(let tile)? = patterns[name] {
                    pattern = (tile, try preparedTile ?? preparePatternContent(tile, world: world), try style.opacity(name + "-opacity"))
                }
                passes.append((single, stroke && fixedStroke != nil, pattern))
            }
            var start = 0
            for end in glyphEnds {
                guard end > start else { continue }
                try Task.checkCancellation()
                let glyph = Array(path[start..<end])
                for pass in passes {
                    guard let pattern = pass.pattern else {
                        output.commands.append(.path(glyph, paint: pass.paint, nonScalingStroke: pass.fixed))
                        continue
                    }
                    let area: Rect2D
                    if pass.fixed, let pen = pass.paint.style {
                        let device = try PathMeasure(glyph.map { $0.mapped(world) }, tolerance: 0.05)
                        area = try Geometry64.inverse(world).enclosing(device.strokeBounds(pen))
                    } else {
                        let local = try PathMeasure(glyph, tolerance: 0.05)
                        area = try pass.paint.style.map { try local.strokeBounds($0) } ?? local.bounds
                    }
                    // The glyph already clips its ink. Keep the opacity layer's
                    // rectangular clip outside the edge pixels.
                    var region = area
                    if pattern.opacity < 1 {
                        let inverse = try Geometry64.inverse(world)
                        let dx = abs(inverse.a) + abs(inverse.c)
                        let dy = abs(inverse.b) + abs(inverse.d)
                        region = Rect2D(origin: Point2D(area.origin.x - dx, area.origin.y - dy),
                            size: Size2D(width: area.size.width + 2 * dx, height: area.size.height + 2 * dy))
                    }
                    output.commands += try patternCommands(pattern.tile, path: glyph, paint: pass.paint,
                        fixed: pass.fixed, opacity: pattern.opacity, space: space, world: world,
                        paintArea: region, prepared: pattern.content)
                }
                start = end
            }
            return
        }
        if !warped, !tiled, let fixedStroke, paint.stroke != nil, glyphEnds.count > 1 {
            // Preserve the complete layout for selection, but composite each outline separately.
            var ordered = layout
            ordered.fixedGlyphStrokes = (fixedStroke, glyphEnds)
            ordered.strokeBeforeFill = strokeFirst
            output.commands.append(.glyphs(ordered, paint: paint))
            return
        }
        if !tiled && (fixedStroke == nil || paint.stroke == nil) {
            if !strokeFirst {
                output.commands.append(command(paint))
                return
            }
            if !warped, paint.fill != nil, paint.stroke != nil {
                // Two run-wide passes let an earlier fill cover the next glyph's stroke.
                var ordered = layout
                ordered.strokeBeforeFill = true
                output.commands.append(.glyphs(ordered, paint: paint))
                return
            }
        }
        for name in order where name != "markers" {
            let stroke = name == "stroke"
            guard (stroke ? paint.stroke : paint.fill) != nil else { continue }
            let single = try stroke ? Paint(fill: nil, stroke: paint.stroke, style: paint.style)
                                    : Paint(fill: paint.fill, rule: paint.rule)
            if stroke, let fixedStroke {
                guard !fixedStroke.isEmpty else { continue }
                if case .tile(let tile)? = patterns[name] {
                    let commands = try patternCommands(tile, path: fixedStroke, paint: single, fixed: true,
                        opacity: style.opacity("stroke-opacity"), space: space, world: world, prepared: preparedTile)
                    output.commands += commands
                } else {
                    output.commands.append(.path(fixedStroke, paint: single, nonScalingStroke: true))
                }
            } else if case .tile(let tile)? = patterns[name] {
                let area = try single.style.map { try measure.strokeBounds($0) } ?? measure.bounds
                // Replay the glyph ink as alpha so color glyph bounding boxes
                // never become solid areas painted with a pattern.
                let commands = try patternCommands(tile, path: path, paint: single, fixed: false,
                                                   opacity: style.opacity(name + "-opacity"), space: space, world: world,
                                                   paintArea: area, coverage: command(single), prepared: preparedTile)
                output.commands += commands
            } else {
                output.commands.append(command(single))
            }
        }
    }
}

/// Reverse each edge and the order of the contours before measuring. Explicit
/// closing edges retain their length without joining disjoint subpaths.
private func reversedGuide(_ guide: [PathElement2D], transform: Affine2D) throws -> [PathElement2D] {
    var current = Point2D.zero
    var start = Point2D.zero
    var hasContour = false
    var reversed: [PathElement2D] = []
    reversed.reserveCapacity(guide.count)
    for (i, edge) in guide.enumerated() {
        if i.isMultiple(of: 512) { try Task.checkCancellation() }
        switch edge.mapped(transform) {
        case .move(let p):
            if hasContour { reversed.append(.move(current)) }
            start = p
            current = p
            hasContour = true
        case .line(let p):
            reversed.append(.line(current))
            current = p
        case .quad(let c, let p):
            reversed.append(.quad(c, current))
            current = p
        case .cubic(let a, let b, let p):
            reversed.append(.cubic(b, a, current))
            current = p
        case .close:
            reversed.append(.line(current))
            current = start
        }
    }
    if hasContour { reversed.append(.move(current)) }
    reversed.reverse()
    return reversed
}
