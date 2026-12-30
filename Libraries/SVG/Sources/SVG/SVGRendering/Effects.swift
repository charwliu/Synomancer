/**
 * @file SVGRendering/Effects.swift
 * @brief 实现 SVG 渲染效果坐标系换算、离屏表面预算记账与分组裁剪/遮罩/滤镜组装。
 */

import Foundation
import GraphicsCore
@_spi(Parsing) import CSS

extension Rect2D {
    /**
     * @brief 计算当前矩形与另一矩形的最小外接并集矩形。
     *
     * @param other 待合并的另一个矩形。
     * @return 覆盖两个矩形的最小外接矩形。
     * @throws 当结果宽高非有限值时抛出 `SVGError.invalidGeometry`。
     */
    func union(_ other: Rect2D) throws -> Rect2D {
        let x = min(origin.x, other.origin.x), y = min(origin.y, other.origin.y)
        let w = max(origin.x + size.width, other.origin.x + other.size.width) - x
        let h = max(origin.y + size.height, other.origin.y + other.size.height) - y
        guard w.isFinite, h.isFinite else { throw SVGError.invalidGeometry }
        return Rect2D(origin: .init(x, y), size: .init(width: w, height: h))
    }

    /// @brief 将单位边界框 `[0, 1] x [0, 1]` 映射到当前矩形的仿射变换矩阵。
    var boxMap: Affine2D {
        Affine2D(a: size.width, b: 0, c: 0, d: size.height, tx: origin.x, ty: origin.y)
    }

    /// @brief 当前矩形对应的闭合路径轮廓命令序列。
    var outline: [PathElement2D] {
        let end = origin + Point2D(size.width, size.height)
        return [.move(origin), .line(.init(end.x, origin.y)), .line(end), .line(.init(origin.x, end.y)), .close]
    }
}

/**
 * @brief 封装 SVG 滤镜、裁剪、遮罩与图案的单位坐标系解析上下文。
 */
struct EffectSpace {
    /// @brief 目标图元在用户空间中的几何包围盒（用于 `objectBoundingBox` 映射）。
    let bounds: Rect2D
    /// @brief 当前用户坐标系的视口，包括 viewBox 的原点。
    let viewport: Rect2D
    var user: Size2D { viewport.size }

    /**
     * @brief 根据单位属性名解析参考尺寸与到用户空间的仿射映射。
     *
     * @param name 单位属性值（`userSpaceOnUse` 或 `objectBoundingBox`），为 `nil` 时默认 `userSpaceOnUse`。
     * @return 对应单位空间下的参考尺寸与坐标变换矩阵。
     * @throws 当单位值不受支持时抛出 `SVGError.unsupported`。
     */
    func units(_ name: String?) throws -> (size: Size2D, map: Affine2D) {
        switch name ?? "userSpaceOnUse" {
        case "userSpaceOnUse": return (user, .identity)
        case "objectBoundingBox": return (.init(width: 1, height: 1), bounds.boxMap)
        default: throw SVGError.unsupported("units")
        }
    }

    func optionalLength(_ token: String?, basis: Double) throws -> Double? {
        guard let token, token != "auto" else { return nil }
        do { return try svgLength(token, basis: basis, viewport: user) }
        catch SVGError.invalidGeometry { return nil }
        catch CSSError.invalidEnvironment { return nil }
    }

    /**
     * @brief 按指定单位属性解析滤镜或蒙版的效果区域。
     *
     * @param a 元素属性字典。
     * @param key 单位属性名称（`filterUnits` 或 `maskUnits`）。
     * @return 映射到用户空间后的外接区域矩形。
     * @throws 当单位不受支持或长度解析失败时抛出错误。
     */
    func rect(_ a: [String: String], _ key: String) throws -> Rect2D {
        let isFilter = key == "filterUnits"
        let name = isFilter && a[key] != "userSpaceOnUse" ? "objectBoundingBox" : a[key]
        let (size, map) = try units(name ?? "objectBoundingBox")
        func value(_ k: String, _ base: Double, _ fraction: Double) throws -> Double {
            let fallback = base * fraction
            return isFilter ? try optionalLength(a[k], basis: base) ?? fallback
                : try svgLength(a[k], basis: base, viewport: user, fallback: fallback)
        }
        let origin = try Point2D(value("x", size.width, -0.1), value("y", size.height, -0.1))
        let width = try value("width", size.width, 1.2)
        let height = try value("height", size.height, 1.2)
        if width <= 0 || height <= 0 {
            return .init(origin: .zero, size: .init(width: 0, height: 0))
        }
        return try map.enclosing(.init(origin: origin, size: .init(width: width, height: height)))
    }
}

extension SceneBuilder {
    /**
     * @brief 为当前构建期生成的辅助效果定义分配唯一实例键。
     *
     * @param name 效果节点名称或标识符。
     * @return 带有递增效果序号链的唯一 `SVGInstance`。
     */
    func key(_ name: String) -> SVGInstance {
        serial += 1
        return SVGInstance(source: document.source, node: name, useChain: ["effect:\(serial)"])
    }

    /**
     * @brief 解析 CSS/SVG 属性中的本地片段引用（`url(#id)`）并校验目标元素类型。
     *
     * @param value 属性原始词元值；为 `nil` 或 `"none"` 时表示无引用。
     * @param kind 期望的目标 SVG 元素标签名（如 `"filter"`、`"clipPath"`、`"mask"`、`"marker"`）。
     * @return 匹配到的目标节点索引；无引用时返回 `nil`。
     * @throws 当引用语法非法、指向外部资源、目标缺失或目标标签名不匹配时抛出错误。
     */
    func reference(_ value: String?, _ kind: String) throws -> Int? {
        guard let fragment = try localFragment(value) else { return nil }
        guard let id = document.ids[String(fragment.dropFirst())] else { throw SVGError.missingResource(fragment) }
        guard document.nodes[id].name == kind else { throw SVGError.unsupported(kind) }
        return id
    }

    private func localFragment(_ value: String?) throws -> String? {
        guard let value, value != "none" else { return nil }
        guard let ref = CSSSyntax.address(value[...], quoted: false), ref.rest.allSatisfy(\.isWhitespace)
            else { throw SVGError.unsupported(value) }
        guard ref.url.hasPrefix("#") else { throw SVGError.forbiddenResource }
        return ref.url
    }

    enum ClipBox: Equatable {
        case fill, stroke, viewport

        init?(clipPath token: String?) {
            guard let token else { return nil }
            let words = CSSSyntax.words(in: token[...]).map { $0.lowercased() }
            // The default border box maps to the stroke box in SVG.
            if words == ["circle()"] {
                self = .stroke
                return
            }
            guard words.count == 2, words.contains("circle()"),
                  let box = words.first(where: { $0 != "circle()" }) else { return nil }
            switch box {
            case "fill-box", "content-box", "padding-box": self = .fill
            case "stroke-box", "border-box", "margin-box": self = .stroke
            case "view-box": self = .viewport
            default: return nil
            }
        }
    }

    private enum ClipReference {
        case definition(Int)
        case circle(ClipBox)
    }

    private func clipReference(_ token: String?) throws -> ClipReference? {
        if let box = ClipBox(clipPath: token) { return .circle(box) }
        guard let token, token.lowercased() != "none", let fragment = try localFragment(token),
              let id = document.ids[String(fragment.dropFirst())], document.nodes[id].name == "clipPath",
              !ancestors.contains(id) else { return nil }
        return .definition(id)
    }

    // Select the geometry to accumulate before visiting children. Leave
    // invalid-reference handling to finishGroup after mask/filter resolution.
    func projectedClipBox(_ token: String?) -> ClipBox? {
        switch try? clipReference(token) {
        case .circle(let box): return box
        case .definition(let id):
            return document.nodes[id].attributes["clipPathUnits"] == "objectBoundingBox" ? .fill : nil
        case nil: return nil
        }
    }

    private enum MaskResolution {
        case transparent
        case definition(id: Int, area: Rect2D)

        var isTransparent: Bool {
            switch self {
            case .transparent: return true
            case .definition(_, let area): return area.size.width == 0 || area.size.height == 0
            }
        }
    }

    private enum MaskReference {
        case transparent
        case definition(Int)
    }

    private func maskReference(_ token: String?) throws -> MaskReference? {
        guard !output.clipping, let token, token.lowercased() != "none",
              let fragment = try localFragment(token) else { return nil }
        guard let id = document.ids[String(fragment.dropFirst())],
              document.nodes[id].name == "mask" else { return .transparent }
        // Ignore only the recursive application on this expansion path.
        guard !ancestors.contains(id) else { return nil }
        return .definition(id)
    }

    func maskNeedsFillBounds(_ token: String?) -> Bool {
        // Defer reference errors until finishGroup can apply filter precedence.
        guard case .definition(let id) = try? maskReference(token) else { return false }
        let attributes = document.nodes[id].attributes
        return (attributes["maskUnits"] ?? "objectBoundingBox") == "objectBoundingBox"
            || attributes["maskContentUnits"] == "objectBoundingBox"
    }

    private func resolveMask(_ token: String?, space: EffectSpace) throws -> MaskResolution? {
        switch try maskReference(token) {
        case nil: return nil
        case .transparent: return .transparent
        case .definition(let id):
            return .definition(id: id, area: try space.rect(document.nodes[id].attributes, "maskUnits"))
        }
    }

    /**
     * @brief 从全局离屏表面字节预算中预扣指定区域与副本数所需的内存开销。
     *
     * @param area 局部坐标系下的离屏表面区域。
     * @param placement 从该局部坐标系到当前输出空间的变换矩阵。
     * @param copies 需要的离屏表面副本份数（默认 `1`）。
     * @throws 当变换无效、字节数溢出或超出剩余表面预算时抛出错误。
     */
    func reserve(_ area: Rect2D, in placement: Affine2D = .identity, copies: Int = 1) throws {
        let rect = try Geometry64.compose(output.toScene, placement).enclosing(area)
        let bytes = ceil(rect.size.width) * ceil(rect.size.height) * 4 * Double(copies)
        guard let cost = Int(exactly: bytes), cost >= 0, cost <= surfaceBytes else { throw SVGError.limitExceeded }
        surfaceBytes -= cost
    }

    func groupFilter(_ style: CSSComputedStyle, maskDefinition: Bool) -> String? {
        output.clipping || maskDefinition ? nil : style["filter"]?.tokens
    }

    // Inline text needs the same group decision before it visits the first run.
    func groupParameters(_ style: CSSComputedStyle, maskDefinition: Bool = false) throws
        -> (opacity: Double, blend: SVGGroupBlend)? {
        let opacity = try output.clipping || maskDefinition ? 1 : style.opacity("opacity")
        let hasClip = (style["clip-path"]?.tokens ?? "none") != "none"
        let hasMask = !output.clipping && (style["mask"]?.tokens ?? "none") != "none"
        let hasFilter = (groupFilter(style, maskDefinition: maskDefinition) ?? "none") != "none"
        // An ordinary group lets children blend against the existing backdrop.
        // Explicit isolation, opacity and effects start a transparent backdrop.
        let blend = output.clipping ? .normal : style["mix-blend-mode"].flatMap {
            SVGGroupBlend(rawValue: $0.tokens.lowercased())
        } ?? SVGGroupBlend.normal
        let isolate = !output.clipping && style["isolation"]?.tokens.lowercased() == "isolate"
        guard isolate || blend != .normal || opacity < 1 || hasClip || hasMask || hasFilter else { return nil }
        return (opacity, blend)
    }

    /**
     * @brief 检查样式是否需要开启离屏合成组，若需要则在命令流中占位并返回命令索引。
     *
     * @param style 当前元素的计算样式。
     * @param maskDefinition 是否为被引用的 `mask` 定义根节点，其 opacity 和 filter 不适用。
     * @return 占位的 `.beginGroup` 命令索引；若无需开启合成组则返回 `nil`。
     * @throws 当 `opacity` 解析失败时抛出错误。
     */
    func reserveGroup(_ style: CSSComputedStyle, maskDefinition: Bool = false, shape: Bool = false) throws -> Int? {
        let parameters = try groupParameters(style, maskDefinition: maskDefinition)
        // The inherited space belongs to the painted shape. Do not isolate the
        // containing group, which would hide the backdrop from its children.
        // Mask definitions have a separate luminance conversion pass.
        let linear = shape && !output.clipping && !output.maskContent
            && style["color-interpolation"]?.tokens.lowercased() == "linearrgb"
            && (parameters?.blend ?? .normal) == .normal
        guard parameters != nil || linear else { return nil }
        let (opacity, blend) = parameters ?? (1, .normal)
        let index = output.commands.count
        // The final object box is known only after all children have contributed.
        output.commands.append(.beginGroup(.init(opacity: opacity, clip: nil, mask: nil, maskMode: .alpha,
                                                 linearSourceOver: linear, blend: blend, filters: [], region: viewport)))
        return index
    }

    private func filterPathInkBounds(_ index: Int, bounds: Rect2D?) throws -> Rect2D? {
        // A Bézier curve lies inside the convex hull of its control
        // points. Include them so a flattened bound cannot trim the ink.
        guard output.commands.count == index + 2,
              case .path(let path, let paint, _) = output.commands[index + 1],
              paint.stroke == nil, path.count <= 64, var ink = bounds else { return nil }
        for element in path {
            switch element {
            case .quad(let a, _):
                ink = try ink.union(Rect2D(origin: a, size: .init(width: 0, height: 0)))
            case .cubic(let a, let b, _):
                for point in [a, b] {
                    ink = try ink.union(Rect2D(origin: point, size: .init(width: 0, height: 0)))
                }
            default: break
            }
        }
        return ink.size.width > 0 && ink.size.height > 0 ? ink : nil
    }

    private func filterInputBounds(_ index: Int, bounds: Rect2D?, viewport: Rect2D) throws -> Rect2D {
        if let ink = try filterPathInkBounds(index, bounds: bounds),
           ink.origin.x >= viewport.origin.x, ink.origin.y >= viewport.origin.y,
           ink.origin.x + ink.size.width <= viewport.origin.x + viewport.size.width,
           ink.origin.y + ink.size.height <= viewport.origin.y + viewport.size.height {
            return ink
        }
        return viewport
    }

    /// Wrap the content in execution order and return the outermost stage.
    /// Its opacity, blend, clip and mask are applied once by finishGroup.
    private func filterGroup(_ index: Int, style: CSSComputedStyle, space: EffectSpace,
                             world: Affine2D, commandStart: Int, stages: [FilterStage],
                             resolvedFilters: [Int: FilterDefinition], element: Int?,
                             inlineAncestors: [InlineTextGroup]) throws -> SVGGroup? {
        var region = try Geometry64.inverse(world).enclosing(output.target)
        var remaining = 64
        var groups = [SVGGroup]()
        for stage in stages {
            try Task.checkCancellation()
            let filterOptions: SVGFilterOptions
            let filters: [SVGFilter]
            var sourceBlur: Point2D?
            var paintSurface: Rect2D?
            switch stage {
            case .transparent:
                output.commands.removeSubrange((index + 1)...)
                return nil
            case .functions(let steps, let padX, let padY, let options):
                guard steps.count <= remaining else { throw SVGError.limitExceeded }
                remaining -= steps.count
                if steps.isEmpty || region.size.width == 0 || region.size.height == 0 { continue }
                filters = steps
                filterOptions = options
                // After a URL, keep its full output, even outside the
                // original shape. A subsequent CSS offset may move it back.
                if groups.isEmpty {
                    region = try filterInputBounds(index, bounds: space.bounds, viewport: region)
                }
                let size = try Size2D(width: region.size.width + 2 * padX,
                                      height: region.size.height + 2 * padY).checked()
                region = Rect2D(origin: Point2D(region.origin.x - padX, region.origin.y - padY), size: size)
            case .reference(let id):
                // Each URL uses the same object geometry but a new input,
                // result namespace, primitive units and clipping region.
                let definition = try resolvedFilters[id] ?? filterDefinition(id)
                // A resolved filter with no primitive tree outputs transparent black.
                // A later URL can still generate pixels from its own primitives.
                region = definition.children.isEmpty ? Rect2D(origin: .zero, size: .init(width: 0, height: 0))
                    : try space.rect(definition.attributes, "filterUnits")
                if region.size.width == 0 || region.size.height == 0 {
                    output.commands.removeSubrange((index + 1)...)
                    groups.removeAll()
                    continue
                }
                paintSurface = try paintBlurSurface(definition, space: space, region: region)
                let surface = paintSurface ?? region
                let plan = try primitives(definition, space, region: region, surfaceRegion: surface,
                                          world: world, remaining: &remaining) { name, inputRegion in
                    if name == "BackgroundImage" {
                        return try self.filterBackdrop(before: commandStart, element: element, style: style,
                                                       world: world, inlineAncestors: inlineAncestors)
                    }
                    return try self.filterPaint(name == "FillPaint" ? "fill" : "stroke",
                                                style: style, space: space, region: inputRegion, world: world)
                }
                filters = plan.steps
                filterOptions = plan.options
                if groups.isEmpty, definition.children.count == 1,
                   document.nodes[definition.children[0]].name == "feGaussianBlur",
                   case .blur(let x, let y) = filters.first {
                    sourceBlur = Point2D(x, y)
                }
                if let source = plan.source {
                    // A source-independent stage replaces only the visual
                    // input. Preserve hit regions and accessibility.
                    guard segments >= 5 else { throw SVGError.limitExceeded }
                    segments -= 5
                    output.commands.replaceSubrange((index + 1)..., with: source)
                    groups.removeAll()
                }
            }
            // Re-selecting an immutable result does not allocate another surface.
            let copies = 1 + filters.count - filterOptions.references.count
            do {
                try reserve(paintSurface ?? region, in: world, copies: copies)
            } catch SVGError.limitExceeded {
                let device = try Geometry64.compose(output.toScene, world)
                guard let sigma = sourceBlur, device.b == 0, device.c == 0, device.a != 0, device.d != 0,
                      let ink = try filterPathInkBounds(index, bounds: space.bounds) else {
                    throw SVGError.limitExceeded
                }
                // The finite Gaussian kernel reaches ceil(3 * sigma) pixels.
                // Leave room for that rounding and the source's edge coverage.
                let pad = Point2D(3 * sigma.x + 2 / min(1, abs(device.a)),
                                  3 * sigma.y + 2 / min(1, abs(device.d)))
                guard pad.x.isFinite, pad.y.isFinite else { throw SVGError.limitExceeded }
                let support = Rect2D(origin: ink.origin - pad,
                                     size: .init(width: ink.size.width + 2 * pad.x,
                                                 height: ink.size.height + 2 * pad.y))
                let compact = intersection(support, region)
                guard compact.size.width > 0, compact.size.height > 0 else { throw SVGError.limitExceeded }
                try reserve(compact, in: world, copies: copies)
                region = compact
            }
            groups.append(.init(opacity: 1, clip: nil, mask: nil, maskMode: .alpha,
                                filterOptions: filterOptions, filters: filters, region: paintSurface ?? region))
        }
        guard let outer = groups.popLast() else {
            guard region.size.width > 0, region.size.height > 0 else { return nil }
            try reserve(output.target)
            return .init(opacity: 1, clip: nil, mask: nil, maskMode: .alpha, filters: [], region: region)
        }
        if !groups.isEmpty {
            output.commands.insert(contentsOf: groups.reversed().map(SVGCommand.beginGroup), at: index + 1)
            output.commands.append(contentsOf: repeatElement(.endGroup, count: groups.count))
        }
        return outer
    }

    // Emit all cells in one path so adjacent edges are integrated only once.
    // The first rectangle has already been charged by filterGroup.
    private func repeatedFlood(_ ink: Rect2D, tile: SVGTile) throws -> [PathElement2D]? {
        let w = tile.input.size.width, h = tile.input.size.height
        guard w > 0, h > 0 else { return nil }
        guard ink.size.width > 0, ink.size.height > 0 else { return [] }
        let left = tile.output.origin.x - ink.origin.x
        let top = tile.output.origin.y - ink.origin.y
        let x0 = floor((left - ink.size.width) / w) + 1
        let y0 = floor((top - ink.size.height) / h) + 1
        let x1 = ceil((left + tile.output.size.width) / w)
        let y1 = ceil((top + tile.output.size.height) / h)
        guard [x0, y0, x1, y1].allSatisfy({ abs($0) < 1e12 }) else { return nil }
        guard x1 > x0, y1 > y0 else { return [] }
        guard (x1 - x0) * (y1 - y0) <= Double(min(512, segments / 5 + 1)) else { return nil }
        var path: [PathElement2D] = []
        for j in Int(y0)..<Int(y1) {
            try Task.checkCancellation()
            for i in Int(x0)..<Int(x1) {
                let origin = ink.origin + Point2D(Double(i) * w, Double(j) * h)
                let cell = intersection(.init(origin: origin, size: ink.size), tile.output)
                if cell.size.width > 0, cell.size.height > 0 { path += cell.outline }
            }
        }
        segments -= max(0, path.count - 5)
        return path
    }

    /**
     * @brief 在子节点全部遍历完成并确定最终包围盒后，回填合成组的滤镜、裁剪路径与遮罩定义。
     *
     * @param index `reserveGroup(_:)` 预留的 `.beginGroup` 命令索引。
     * @param style 当前元素的计算样式。
     * @param bounds 当前元素及其子树汇总得到的局部包围盒。
     * @param user 当前用户坐标系的参考尺寸。
     * @param world 当前元素到输出空间的累计仿射变换。
     * @param start 本元素起始时已记录的命中区域索引，用于追加裁剪约束。
     * @throws 当命令占位不匹配、资源引用非法、滤镜/遮罩不受支持或预算超限时抛出错误。
     */
    func finishGroup(_ index: Int, style: CSSComputedStyle, bounds: Rect2D?,
                     user: Size2D, world: Affine2D, start: Int, commandStart: Int,
                     referenceViewport: Rect2D? = nil, clipBounds: Rect2D? = nil,
                     maskDefinition: Bool = false, element: Int? = nil,
                     inlineAncestors: [InlineTextGroup] = []) throws {
        guard case .beginGroup(let placeholder) = output.commands[index] else { throw SVGError.invalidDocument }
        let filter = groupFilter(style, maskDefinition: maskDefinition)
        var stages = try filterStages(filter, user: user, style: style)
        let space = EffectSpace(bounds: bounds ?? .init(origin: .zero, size: .init(width: 0, height: 0)),
                                viewport: referenceViewport ?? .init(origin: .zero, size: user))
        // A valid empty mask can skip the visual filter. Defer mask errors
        // because a filter can make the group transparent on its own.
        let maskGeometry = Result { try resolveMask(style["mask"]?.tokens, space: space) }
        let clipReference = Result { try self.clipReference(style["clip-path"]?.tokens) }
        let emptyMask = (try? maskGeometry.get()?.isTransparent) ?? false
        var resolvedFilters: [Int: FilterDefinition] = [:]
        if !emptyMask, space.bounds.size.width == 0 || space.bounds.size.height == 0 {
            // A user-space filter region can be valid when its primitive
            // coordinate system has collapsed. Skip that stage and preserve
            // its input, including any stroke and earlier filter results.
            stages = try stages.filter { stage in
                guard case .reference(let id) = stage else { return true }
                let definition = try filterDefinition(id)
                if !definition.children.isEmpty, definition.attributes["filterUnits"] == "userSpaceOnUse",
                   definition.attributes["primitiveUnits"] == "objectBoundingBox" {
                    let region = try space.rect(definition.attributes, "filterUnits")
                    if region.size.width > 0 && region.size.height > 0 { return false }
                }
                resolvedFilters[id] = definition
                return true
            }
        }
        if stages.isEmpty, placeholder.opacity == 1, placeholder.blend == .normal,
           style["isolation"]?.tokens.lowercased() != "isolate",
           case .success(nil) = clipReference, case .success(nil) = maskGeometry {
            if placeholder.linearSourceOver {
                // An inline Metal blend needs no offscreen surface allocation.
                let area = try Geometry64.inverse(world).enclosing(output.target)
                output.commands[index] = .beginGroup(.init(opacity: 1, clip: nil, mask: nil, maskMode: .alpha,
                    linearSourceOver: true, filters: [], region: area))
                output.commands.append(.endGroup)
            } else {
                output.commands.remove(at: index)
            }
            return
        }
        let group = try emptyMask ? nil : filterGroup(index, style: style, space: space, world: world,
                                                     commandStart: commandStart, stages: stages,
                                                     resolvedFilters: resolvedFilters, element: element,
                                                     inlineAncestors: inlineAncestors)
        if group == nil && !emptyMask {
            output.commands.append(.endGroup)
            return
        }
        var clip, mask: SVGInstance?
        var mode = SVGMaskMode.alpha
        var linear = false
        if let reference = try clipReference.get() {
            let k: SVGInstance, regions: [Region]
            let inverse = try Geometry64.inverse(world)
            switch reference {
            case .definition(let id):
                let node = document.nodes[id]
                k = key(node.attributes["id"] ?? node.key)
                let units = node.attributes["clipPathUnits"]
                // A stroke-box clip can differ from the mask's fill box.
                let clipSpace = EffectSpace(bounds: clipBounds ?? space.bounds, viewport: space.viewport)
                let (size, map) = try clipSpace.units(units)
                let viewport = units == "objectBoundingBox" ? Rect2D(origin: .zero, size: size) : space.viewport
                let content = try expand(id, key: k, user: size, mapping: map, placement: world, clipViewport: viewport)
                table[k] = content.commands
                regions = content.regions
            case .circle(let box):
                let rect: Rect2D
                switch box {
                case .viewport: rect = referenceViewport ?? .init(origin: .zero, size: user)
                case .stroke, .fill: rect = clipBounds ?? space.bounds
                }
                let radius = min(rect.size.width, rect.size.height) / 2
                let diameter = radius * 2
                let x = rect.origin.x + (rect.size.width - diameter) / 2
                let y = rect.origin.y + (rect.size.height - diameter) / 2
                let path = try Shapes.rounded(x, y, diameter, diameter, radius, radius)
                k = key("circle-clip")
                let paint = try Paint(fill: .color(white()))
                table[k] = path.isEmpty ? [] : [.path(path, paint: paint, nonScalingStroke: false)]
                regions = try path.isEmpty ? [] : [Region(
                    inverse: .identity, measure: PathMeasure(path, tolerance: 0.05), rule: .nonZero,
                    hit: SVGHit(instance: k, link: nil, text: nil))]
            }
            clip = k
            let constraint = Clip.paths(inverse: inverse, parts: regions)
            try gradients.charge(output.regions.count - start)
            for i in start..<output.regions.count { output.regions[i].clips.append(constraint) }
        }
        guard let group else {
            // An empty mask has no visual output. Keep hit regions and the
            // clip constraints above, which are independent of mask pixels.
            output.commands.removeSubrange(index...)
            return
        }
        if case .definition(let id, let area) = try maskGeometry.get() {
            let node = document.nodes[id]
            let k = key(node.attributes["id"] ?? node.key)
            try reserve(area, in: world)
            let (size, map) = try space.units(node.attributes["maskContentUnits"])
            let maskStyle = try gradients.style(id)
            linear = maskStyle["color-interpolation"]?.tokens.lowercased() == "linearrgb"
            mode = maskStyle["mask-type"]?.tokens.lowercased() == "alpha" ? .alpha : .luminance
            let content = try expand(id, key: k, user: size, mapping: map, placement: world, target: area)
            table[k] = try cropped(content.commands, to: area)
            mask = k
        }
        // Keep the declared period and offset in user space for mixed axes.
        // A raster offset would round before repetition and sample again on placement.
        if world.b != 0 || world.c != 0, placeholder.opacity == 1, placeholder.blend == .normal, !placeholder.linearSourceOver,
           clip == nil, mask == nil, output.commands.count == index + 2,
           let flood = group.filterOptions.tiledFlood,
           case .path(_, let paint, _) = output.commands[index + 1],
           let path = try repeatedFlood(flood.ink, tile: flood.tile) {
            output.commands.removeSubrange(index...)
            if !path.isEmpty { output.commands.append(.path(path, paint: paint, nonScalingStroke: false)) }
            return
        }
        // An affine placement would sample the intermediate a second time.
        // Keep a single translated fill or an already bounded raster in its
        // original representation until the final device transform is known.
        if world.b != 0 || world.c != 0, placeholder.opacity == 1, placeholder.blend == .normal, !placeholder.linearSourceOver,
           clip == nil, mask == nil, output.commands.count == index + 2,
           group.filters.count == 1, case .offset(let delta) = group.filters[0],
           group.filterOptions.references.isEmpty, group.filterOptions.inputDefinitions.isEmpty,
           group.filterOptions.pixelAlignedOffsets.isEmpty {
            let source = group.filterOptions.sourceClip(in: group.region)
            if delta == .zero, source == nil, group.filterOptions.outputIsCropped,
               case .image = output.commands[index + 1] {
                output.commands.remove(at: index)
                return
            }
            if delta != .zero, let source, !group.filterOptions.outputIsCropped,
               case .path(let path, let paint, _) = output.commands[index + 1],
               paint.stroke == nil, case .color = paint.fill, let bounds, path == bounds.outline {
                // Clip SourceGraphic before moving it, then clip the result.
                // A single solid rectangle needs only one coverage evaluation.
                let input = intersection(bounds, source)
                let shifted = Rect2D(origin: input.origin + delta, size: input.size)
                let area = intersection(shifted, group.region)
                output.commands.removeSubrange(index...)
                if area.size.width > 0, area.size.height > 0 {
                    output.commands.append(.path(area.outline, paint: paint, nonScalingStroke: false))
                }
                return
            }
        }
        var options = group.filterOptions
        // An unstroked rectangle already rasterizes the exact filter boundary.
        // A pointwise RGB transfer with identity alpha preserves that coverage.
        // Clipping on both input and output would cube it at fractional edges.
        if group.filters.count == 1, let channels = options.transfers[0],
           case .identity = channels[3], options.inputDefinitions.isEmpty,
           options.sourceClip(in: group.region) == group.region,
           output.commands.count == index + 2,
           case .path(let path, let paint, _) = output.commands[index + 1],
           paint.stroke == nil, path == group.region.outline {
            options.inputsWithDeferredCrop.insert(0)
            options.outputIsCropped = true
        }
        output.commands[index] = .beginGroup(.init(opacity: placeholder.opacity, clip: clip, mask: mask,
                                                   maskMode: mode, filterOptions: options,
                                                   linearLuminance: linear, linearSourceOver: placeholder.linearSourceOver,
                                                   blend: placeholder.blend,
                                                   filters: group.filters, region: group.region))
        output.commands.append(.endGroup)
    }

    /**
     * @brief 使用指定矩形视口裁剪组包裹一段渲染命令流。
     *
     * @param stream 待裁剪的渲染命令列表。
     * @param rect 裁剪目标矩形。
     * @return 首尾加上 `.beginGroup` 与 `.endGroup` 的新命令列表。
     * @throws 当构建裁剪路径画笔失败时抛出错误。
     */
    func cropped(_ stream: [SVGCommand], to rect: Rect2D) throws -> [SVGCommand] {
        [try viewportGroup(rect)] + stream + [.endGroup]
    }

    /**
     * @brief 创建基于矩形轮廓裁剪定义的 `.beginGroup` 命令并注册对应裁剪定义。
     *
     * @param rect 视口裁剪矩形。
     * @return 绑定该矩形裁剪定义的 `.beginGroup` 命令。
     * @throws 当创建填充颜色或画笔失败时抛出错误。
     */
    func viewportGroup(_ rect: Rect2D) throws -> SVGCommand {
        let clip = key("viewport")
        table[clip] = [.path(rect.outline, paint: try Paint(fill: .color(white())), nonScalingStroke: false)]
        let group = SVGGroup(opacity: 1, clip: clip, mask: nil, maskMode: .alpha, filters: [], region: rect)
        return .beginGroup(group)
    }

    /**
     * @brief 构造不透明纯白色（sRGB `1, 1, 1, 1`）颜色值，用于裁剪路径填充。
     *
     * @return sRGB 色彩空间下的不透明白色值。
     * @throws 当构造颜色值失败时抛出错误。
     */
    func white() throws -> ColorValue { try ColorValue(.init(1, 1, 1, 1), in: .sRGB) }
}
