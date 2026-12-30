/**
 * @file Scene.swift
 * @brief 定义已解析的不可变 `SVGScene` 模型、命中测试/文本选区查询及场景图构建器 `SceneBuilder`。
 */

import Foundation
@_spi(Parsing) @_spi(Values) import CSS
@_spi(Rendering) import GraphicsCore

/**
 * @brief 场景中可参与指针命中测试与文本选区查询的单个交互区域。
 */
struct Region: Sendable {
    /// @brief 从场景坐标映射到图元局部坐标的逆仿射变换矩阵。
    let inverse: Affine2D
    /// @brief 图元局部坐标系下的路径几何度量器。
    let measure: PathMeasure
    /// @brief 路径包含性判定使用的填充规则。
    let rule: FillRule
    /// @brief 命中该区域时返回的基础命中元数据。
    let hit: SVGHit
    /// @brief 文本图元附加的字形命中与选区几何接口；非文本图元为 `nil`。
    var text: (any TextGeometry)?
    /// @brief 施加在该区域上的所有祖先裁剪路径与视口裁剪约束。
    var clips: [Clip] = []

    /**
     * @brief 判断场景坐标系中的指定点是否落入本区域且通过所有裁剪约束。
     *
     * @param point 场景坐标系下的测试点。
     * @return 点位于区域几何范围内且满足所有裁剪条件时返回 `true`。
     */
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

/**
 * @brief 命中测试阶段用于过滤交互区域的裁剪约束类型。
 */
enum Clip: Sendable {
    /// @brief 由 `<clipPath>` 展开生成的多区域路径裁剪约束。
    case paths(inverse: Affine2D, parts: [Region])
    /// @brief 由嵌套视口或溢出裁剪生成的矩形区域约束。
    case viewport(Affine2D, Rect2D)
}

/**
 * @brief 完成样式级联、几何展开与资源解码后的不可变 SVG 渲染场景。
 *
 * 包含渲染命令流、离屏定义表、资源表、命中测试区域与无障碍语义节点，支持线程安全传递与查询。
 */
public struct SVGScene: Sendable {
    /// @brief 场景根视口逻辑边界矩形。
    let viewport: Rect2D
    /// @brief 顶层渲染命令流。
    let stream: [SVGCommand]
    @_spi(MVG) public let nearestImages: Set<ImageID>
    /// @brief 场景引用的图像与字体资源表。
    let resourceTable: ResourceTable
    /// @brief 按绘制顺序记录的交互命中区域列表。
    let regions: [Region]
    /// @brief 场景提取的无障碍语义节点列表。
    let labels: [SVGAccessibleNode]

    /// @brief 场景的逻辑视口边界矩形。
    public var bounds: Rect2D { viewport }
    /// @brief 场景的顶层绘制命令序列。
    public var commands: [SVGCommand] { stream }
    /// @brief 渲染本场景允许使用的离屏表面总字节上限。
    @_spi(MVG) public let surfaceLimit: Int
    /// @brief 按实例键索引的裁剪路径、遮罩与图案等定义命令表。
    let table: [SVGInstance: [SVGCommand]]
    /// @brief 供渲染器查询的辅助效果与图案定义命令映射表。
    public var definitions: [SVGInstance: [SVGCommand]] { table }
    /// @brief 场景关联的图像与字体资源表。
    public var resources: ResourceTable { resourceTable }
    /// @brief 场景导出的无障碍节点列表。
    public var accessibility: [SVGAccessibleNode] { labels }

    /**
     * @brief 在场景视口坐标中执行从上到下的指针命中测试。
     *
     * @param point 场景坐标系中的查询点。
     * @return 最顶层命中图元的 `SVGHit` 信息；超出视口或未命中任何图元时返回 `nil`。
     */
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

    /**
     * @brief 计算指定文本实例在给定文本范围内的场景坐标系选区轮廓几何。
     *
     * @param range 查询的文本范围。
     * @param instance 目标文本元素对应的 `SVGInstance`。
     * @return 变换至场景坐标系的文本选区几何数组。
     * @throws 当文本范围单位转换、变换求逆或选区构造失败时抛出错误。
     */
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

/**
 * @brief 将已解析的 `SVGDocument` 与 CSS 级联结果遍历展开为 `SVGScene` 的有状态构建器。
 */
final class SceneBuilder {
    private static let shapeElements: Set<String> = ["circle", "ellipse", "line", "path", "polygon", "polyline", "rect"]
    static let renderableElements = shapeElements.union(["a", "g", "image", "svg", "switch", "text", "use"])
    private static let backgroundContainers: Set<String> = ["a", "g", "marker", "mask", "pattern", "svg", "switch", "symbol"]

    /// @brief 待构建的源 SVG 文档。
    let document: SVGDocument
    let conditions: SVGConditions
    /// @brief 可选的文本排版与图像解码提供器。
    let text: (any SVGTextProvider)?
    /// @brief 场景构建期间收集的字体资源集合。
    var fonts = SceneFonts()
    /// @brief 外部预先供给的二进制资源映射（按规范化资源键索引）。
    let supplied: [String: SVGResource]
    /// @brief 按资源键缓存的已解码图像资源映射。
    var images: [String: ImageResource] = [:]
    /// @brief 按图像节点和采样模式缓存已解析的资源。
    var nodeImages: [ImageNodeKey: ImageContent] = [:]
    var nearestImages = Set<ImageID>()
    var embeddedDocuments: [String: SVGDocument] = [:]
    var textReferenceDocuments: [String: SVGDocument] = [:]
    var outlineDeclarations: [String: [OutlineDeclaration]]?
    var documentFonts: [Int: SVGOutlineFont] = [:]
    var unavailableFonts = Set<Int>()
    var activeExternalDocuments: Set<String> = []
    /// @brief 剩余允许消费的外部及内嵌资源字节预算。
    var encodedRemaining: Int
    var turbulenceTables: [Int64: TurbulenceTable] = [:]
    /// @brief 当前文档的 CSS 级联求值器。
    let cascade: CSSCascade
    private let hasSheets: Bool
    private let hasStackRules: Bool
    private let rootStyle: CSSComputedStyle
    private let rootIsEmpty: Bool
    /// @brief 根场景视口矩形。
    let viewport: Rect2D
    /// @brief 渐变与定义节点样式解析及运算预算计费器。
    let gradients: GradientResolver
    /// @brief 剩余允许预扣的离屏表面总字节预算。
    var surfaceBytes: Int
    /// @brief 剩余允许生成的路径段总数预算。
    var segments: Int
    /// @brief 剩余允许解码的图像像素总数预算。
    var remainingPixels: Int
    var remainingPNGWork = 128 * 1024 * 1024
    /// @brief 已生成的辅助效果与图案定义命令表。
    var table: [SVGInstance: [SVGCommand]] = [:]
    /// @brief 用于生成唯一内部实例键的单调递增序号。
    var serial = 0
    /// @brief 当前正在写入的命令与区域输出缓冲区。
    var output: Output

    /**
     * @brief 单个渲染流作用域（主场景或裁剪/遮罩/图案/标记定义展开）的隔离输出缓冲区。
     *
     * 定义内部的命令保持在其局部坐标系中；离屏表面预算按映射到主场景的完整变换计算，
     * 而未附带滤镜的合成组仅覆盖当前输出目标矩形。
     */
    final class Output {
        /// @brief 当前输出作用域对应的局部目标覆盖矩形。
        let target: Rect2D
        /// @brief 从当前输出作用域到主场景坐标系的累计仿射变换。
        let toScene: Affine2D

        /**
         * @brief 使用目标矩形与到主场景的变换初始化输出缓冲区。
         *
         * @param target 当前输出作用域的目标覆盖矩形。
         * @param toScene 从当前输出作用域映射到主场景的仿射变换。
         */
        init(target: Rect2D, toScene: Affine2D) {
            self.target = target
            self.toScene = toScene
        }

        /// @brief 当前作用域累积的渲染命令序列。
        var commands: [SVGCommand] = []
        /// @brief 当前作用域累积的交互命中区域列表。
        var regions: [Region] = []
        /// @brief 当前作用域累积的无障碍节点列表。
        var labels: [SVGAccessibleNode] = []
        /// @brief 指示当前是否处于 `<clipPath>` 几何收集模式。
        var clipping = false
        var maskContent = false
        var patternGrid = false
        /// @brief 标记展开时生效的宿主绘制上下文；非标记展开时为 `nil`。
        var context: MarkerContext?
        var useGeometry: UseGeometry?
        var measuringPaintBox = false
        // Nested origin probes and the paint pass visit the same instance tree.
        // Keep empty results too, so nested empty groups cannot double the work.
        var originBoxes: [SVGInstance: Rect2D?] = [:]
        var bounds: Rect2D?
    }

    // Measure the rendered geometry of a shadow tree in host coordinates,
    // without emitting paint, effects, hits or accessibility entries.
    final class UseGeometry {
        let toScene: Affine2D
        let stroke: Bool
        private(set) var bounds: Rect2D?

        init(toScene: Affine2D, stroke: Bool = false) {
            self.toScene = toScene
            self.stroke = stroke
        }

        func include(_ rect: Rect2D) throws {
            bounds = try bounds.map { try $0.union(rect) } ?? rect
        }

        func include(_ path: [PathElement2D], cachedBounds: Rect2D?, in host: Affine2D) throws {
            // Reuse local bounds only when the axes remain aligned or exchanged.
            if let cachedBounds, (host.b == 0 && host.c == 0) || (host.a == 0 && host.d == 0) {
                try include(host.enclosing(cachedBounds))
            } else {
                try include(PathMeasure.bounds(of: path, transformedBy: host))
            }
        }
    }

    /// @brief 按节点索引缓存的静态路径几何度量表（供 `<use>` 复用）。
    private var measures: [Int: PathMeasure] = [:]
    /// @brief 当前遍历调用栈上的活跃祖先节点集合，用于检测循环引用与深度限制。
    private(set) var ancestors: Set<Int> = []

    /**
     * @brief 使用文档、样式级联、视口与可选提供器初始化场景构建器。
     *
     * @param document 已解析的 SVG 文档。
     * @param cascade 预先构建的 CSS 级联器。
     * @param viewport 根视口逻辑尺寸。
     * @param inherited 可选的外部继承计算样式（如内联于 XHTML 宿主环境）。
     * @param text 可选的文本排版与图像解码提供器。
     * @param resources 外部预先供给的附属二进制资源映射。
     */
    init(document: SVGDocument, cascade: CSSCascade, viewport: Size2D, inherited: CSSComputedStyle?,
         rootStyle: CSSComputedStyle, rootIsEmpty: Bool,
         text: (any SVGTextProvider)?, resources: [String: SVGResource], hasSheets: Bool,
         hasStackRules: Bool, conditions: SVGConditions) {
        self.hasSheets = hasSheets
        self.hasStackRules = hasStackRules
        self.rootStyle = rootStyle
        self.rootIsEmpty = rootIsEmpty
        self.conditions = conditions
        segments = document.limits.pathElements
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

    private struct ClipAncestor {
        let needsStroke: Bool
        let index: Int
        let transform: Affine2D
    }

    /**
     * @brief 显式迭代遍历栈帧，默认游标共享文档切片，层级逆序时保留重排后的索引。
     */
    private struct Frame {
        // Cache belongs to one parent instance, not its source node. A second
        // <use> may supply different inherited colors or a different viewport.
        var paths: SiblingPaths? = nil
        var usePaints: [String: UsePaintBinding] = [:]
        /// @brief 当前节点索引（`id`）及其所属子树根节点索引（`root`）。
        let id, root: Int
        /// @brief 当前节点的计算样式。
        let style: CSSComputedStyle
        /// @brief 子节点使用的用户坐标系参考尺寸。
        let user: Size2D
        let referenceViewport: Rect2D
        /// @brief 当前节点到输出空间的累计世界变换矩阵。
        let world: Affine2D
        /// @brief 当前实例的 `<use>` 展开链。
        let chain: [String]
        /// @brief 传递给子节点的活动超链接目标地址。
        let link: String?
        /// @brief 当前节点相对于父节点的局部仿射变换。
        let local: Affine2D
        let outputID: ObjectIdentifier
        let commandStart, contentsStart: Int
        /// @brief 预留的合成组 `.beginGroup` 命令索引；无需合成组时为 `nil`。
        var groupIndex: Int?
        /// @brief 嵌套视口溢出裁剪矩形；无需视口裁剪时为 `nil`。
        let viewportClip: Rect2D?
        /// @brief 进入本节点时已记录的命中区域起始索引。
        let regionStart: Int
        /// @brief 本节点及其子节点累加汇总的局部包围盒。
        var bounds: Rect2D?
        var clipAncestor: ClipAncestor? = nil
        var clipBox: ClipBox? = nil
        var needsFillBounds = false
        var projectedFill: Rect2D? = nil
        var projectedStroke: Rect2D? = nil
        /// @brief 尚未遍历的剩余子节点索引切片。
        var children: ArraySlice<Int>
    }

    /// @brief 替代递归调用的显式遍历帧栈。
    final class PathStyle {
        let style: CSSComputedStyle
        var simplePaint: Paint?
        init(_ style: CSSComputedStyle) { self.style = style }
    }

    private final class SiblingPaths {
        var entries = [[String: String]: PathStyle]()
    }

    private var stack: [Frame] = []

    var usePaints: [String: UsePaintBinding] {
        guard let frame = stack.last, frame.outputID == ObjectIdentifier(output) else { return [:] }
        return frame.usePaints
    }

    private func newBackgroundRegion(_ id: Int, style: CSSComputedStyle) -> Substring? {
        guard Self.backgroundContainers.contains(document.nodes[id].name),
              let tokens = style["enable-background"]?.tokens,
              let keyword = tokens.split(maxSplits: 1, whereSeparator: \.isWhitespace).first,
              keyword.lowercased() == "new" else { return nil }
        return tokens[keyword.endIndex...]
    }

    /// Replay only completed siblings in the nearest background scope. Open
    /// ancestor effects are excluded, since their output includes this filter.
    func filterBackdrop(before target: Int, element: Int?, style: CSSComputedStyle, world: Affine2D,
                        inlineAncestors: [InlineTextGroup]) throws -> [SVGCommand] {
        if let element, newBackgroundRegion(element, style: style) != nil { return [] }
        // Inline spans share the text coordinate system and have no traversal
        // frames. Copy completed siblings only, skipping open group placeholders.
        func appendTextPrefix(from start: Int, to commands: inout [SVGCommand]) throws {
            try gradients.charge(target - start)
            var cursor = start
            for group in inlineAncestors where group.index >= start {
                commands.append(contentsOf: output.commands[cursor..<group.index])
                cursor = group.index + 1
            }
            commands.append(contentsOf: output.commands[cursor..<target])
        }
        if let isolated = inlineAncestors.last(where: { $0.isolated }) {
            var commands: [SVGCommand] = []
            try appendTextPrefix(from: isolated.index + 1, to: &commands)
            return commands
        }
        let frames = Array(stack.reversed().prefix { $0.outputID == ObjectIdentifier(output) }.reversed())
        guard let start = frames.lastIndex(where: {
            newBackgroundRegion($0.id, style: $0.style) != nil || $0.style["isolation"]?.tokens.lowercased() == "isolate"
        })
        else { return [] }
        let root = frames[start]
        var bounds: Rect2D?
        if let region = newBackgroundRegion(root.id, style: root.style) {
            let values: [Double]
            do { values = try svgNumbers(String(region), limit: 4) }
            catch is SVGError { return [] }
            if !values.isEmpty {
                guard values.count == 4, values[2] > 0, values[3] > 0,
                      (values[0] + values[2]).isFinite, (values[1] + values[3]).isFinite else { return [] }
                bounds = .init(origin: .init(values[0], values[1]), size: .init(width: values[2], height: values[3]))
            }
        }
        var commands: [SVGCommand] = []
        var close: [SVGCommand] = []
        let instance = key("filter-backdrop")
        for index in start..<frames.count {
            let frame = frames[index]
            let local = index == start ? try Geometry64.compose(Geometry64.inverse(world), frame.world) : frame.local
            commands.append(.push(instance, local))
            close.append(.pop)
            for clip in [index == start ? bounds : nil, frame.viewportClip].compactMap({ $0 }) {
                try reserve(clip, in: frame.world)
                commands.append(try viewportGroup(clip))
                close.append(.endGroup)
            }
            if index == frames.count - 1, !inlineAncestors.isEmpty {
                try appendTextPrefix(from: frame.contentsStart, to: &commands)
                break
            }
            let end = index + 1 < frames.count ? frames[index + 1].commandStart : target
            try gradients.charge(end - frame.contentsStart)
            commands.append(contentsOf: output.commands[frame.contentsStart..<end])
        }
        commands.append(contentsOf: close.reversed())
        return commands
    }

    /**
     * @brief 从根节点遍历整个文档并生成完整的 `SVGScene`。
     *
     * @param asImage 根节点作为图像绘制时，由外层 `<image>` 控制宽高比。
     * @return 构建完成的不可变 `SVGScene`。
     * @throws 当任务取消、样式/几何非法、资源缺失或任何安全预算超限时抛出错误。
     */
    func build(asImage: Bool = false) throws -> SVGScene {
        try visit(0, root: 0, parent: gradients.inherited, user: viewport.size, transform: .identity,
                  chain: [], link: nil, asImage: asImage)
        try drain(until: 0)
        try Task.checkCancellation()
        let scope = fonts.scope ?? images.values.first?.id.scope ?? .zero
        let resources = try ResourceTable(scope: scope, images: Array(images.values),
                                             fonts: fonts.scope == nil ? nil : fonts,
                                             maxImageBytes: min(document.limits.decodedPixels, Int.max / 4) * 4)
        return SVGScene(viewport: viewport, stream: output.commands, nearestImages: nearestImages, resourceTable: resources,
                        regions: output.regions, labels: output.labels, surfaceLimit: document.limits.surfaceBytes, table: table)
    }

    // Tentative SVG stacking is local to a container. Sort before visiting so
    // backdrop reads and reverse hit testing see the same order as painting.
    private func childrenInPaintOrder(_ children: [Int], parent: CSSComputedStyle, tree: Tree) throws -> ArraySlice<Int> {
        guard children.count > 1, !output.clipping else { return children[...] }
        // Each child will be charged by visit. Bound the prepass by that same budget.
        guard children.count <= gradients.remaining else { throw SVGError.limitExceeded }
        var levels = [Int: Int]()
        var previous = Int.min
        var needsSort = false
        for id in children {
            let child = document.nodes[id]
            guard Self.renderableElements.contains(child.name) else { continue }
            var level = 0
            if hasStackRules || child.attributes["style"] != nil || child.attributes["z-index"] != nil {
                guard conditions.matches(child) else { continue }
                let style = try cascade.svgStyle(for: id, in: tree, inheriting: parent)
                if let token = style["z-index"]?.tokens {
                    level = Int(token.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0
                }
            }
            if level != 0 { levels[id] = level }
            if level < previous { needsSort = true }
            previous = level
        }
        guard needsSort else { return children[...] }
        // Swift's stable sort preserves document order for auto and equal levels.
        return children.sorted { levels[$0, default: 0] < levels[$1, default: 0] }[...]
    }

    /**
     * @brief 持续推进显式遍历栈直至栈深度回退到 `depth`，完成子节点访问与合成组收尾。
     *
     * @param depth 目标停止栈深度（主遍历为 `0`，定义展开为展开前的栈深度）。
     * @throws 当任务取消、节点访问、合成组回填或包围盒合并失败时抛出错误。
     */
    private func drain(until depth: Int) throws {
        while stack.count > depth {
            try Task.checkCancellation()
            let index = stack.count - 1
            if let child = stack[index].children.popFirst() {
                let frame = stack[index]
                // A direct group is not a clip silhouette. Skip traversal
                // here so its descendants remain addressable by ID elsewhere.
                if output.clipping, document.nodes[frame.id].name == "clipPath",
                   document.nodes[child].name == "g" { continue }
                try visit(child, root: frame.root, parent: frame.style, user: frame.user,
                          transform: frame.world, chain: frame.chain, link: frame.link)
            } else {
                let frame = stack.removeLast()
                if let index = frame.groupIndex {
                    try finishGroup(index, style: frame.style, bounds: frame.projectedFill ?? frame.bounds,
                                    user: frame.user, world: frame.world, start: frame.regionStart,
                                    commandStart: frame.commandStart, referenceViewport: frame.referenceViewport,
                                    clipBounds: frame.clipBox == .stroke ? frame.projectedStroke : frame.projectedFill,
                                    maskDefinition: document.nodes[frame.id].name == "mask",
                                    element: frame.id)
                }
                if let rect = frame.viewportClip {
                    output.commands.append(.endGroup)
                    let clip = Clip.viewport(try Geometry64.inverse(frame.world), rect)
                    try gradients.charge(output.regions.count - frame.regionStart)
                    for i in frame.regionStart..<output.regions.count { output.regions[i].clips.append(clip) }
                }
                if output.useGeometry == nil {
                    if let bounds = frame.bounds {
                        let rect = try frame.local.enclosing(bounds)
                        if stack.count > depth {
                            let i = stack.count - 1
                            stack[i].bounds = try stack[i].bounds.map { try $0.union(rect) } ?? rect
                        } else {
                            output.bounds = rect
                        }
                    }
                    output.commands.append(.pop)
                }
                ancestors.remove(frame.id)
            }
        }
    }

    /**
     * @brief 在隔离的 `Output` 缓冲区中展开定义节点（如裁剪路径、遮罩、图案或标记），同时共享活跃引用链与全部预算。
     *
     * @param id 定义根节点索引。
     * @param key 为此次展开分配的场景实例键。
     * @param user 定义内部使用的用户坐标系参考尺寸。
     * @param mapping 施加在定义根节点上的额外坐标映射矩阵。
     * @param placement 定义局部空间到外层输出空间的放置变换。
     * @param target 可选的局部裁剪目标矩形；为 `nil` 时由外层目标逆变换推导。
     * @param clipViewport 非空时以裁剪模式展开，使用指定的裁剪定义坐标系。
     * @param context 可选的标记宿主绘制上下文。
     * @return 展开完成后收集到的隔离输出缓冲区。
     * @throws 当定义嵌套深度超过 16 层、存在循环引用或子节点展开失败时抛出错误。
     */
    func expand(_ id: Int, key: SVGInstance, user: Size2D, mapping: Affine2D,
                placement: Affine2D, target: Rect2D? = nil,
                clipViewport: Rect2D? = nil, context: MarkerContext? = nil) throws -> Output {
        guard expansionDepth < 16 else { throw SVGError.limitExceeded }
        expansionDepth += 1
        let saved = output
        defer { output = saved; expansionDepth -= 1 }
        let area = try target ?? Geometry64.inverse(placement).enclosing(saved.target)
        output = try Output(target: area, toScene: Geometry64.compose(saved.toScene, placement))
        output.clipping = clipViewport != nil
        output.maskContent = document.nodes[id].name == "mask"
        output.patternGrid = document.nodes[id].name == "pattern"
        output.context = context
        let depth = stack.count
        try visit(id, root: 0, parent: nil, user: user, transform: .identity,
                  chain: key.useChain, link: nil, definition: mapping, clipViewport: clipViewport)
        try drain(until: depth)
        return output
    }

    /// @brief 当前嵌套定义展开（`expand`）的递归深度计数。
    private var expansionDepth = 0

    private func acceptsUseTarget(_ name: String) -> Bool {
        if output.clipping {
            // A clip use must reference a shape or text directly.
            return Self.shapeElements.contains(name) || name == "text"
        }
        return Self.renderableElements.contains(name) || name == "symbol"
    }

    private func localUseTarget(_ href: String?, from id: Int) -> Int? {
        guard let href, let reference = SVGTextReference(href), reference.file == nil,
              let target = document.ids[reference.useFragment], target != id, !ancestors.contains(target) else {
            return nil
        }
        return acceptsUseTarget(document.nodes[target].name) ? target : nil
    }

    var importedPatterns: [String: (owner: SceneBuilder, id: Int)] = [:]

    var importedMarkers: [String: (owner: SceneBuilder, id: Int)] = [:]
    private var paintDocuments: [String: SceneBuilder] = [:]

    // Bind URLs before inheritance. The host supplies bytes by package key, never by
    // fragment. Only the definition lookup and cascade belong to the other document.
    private func bindExternalPaints(_ style: CSSComputedStyle, at id: Int) throws -> CSSComputedStyle {
        guard document.hasInlineMarker || !supplied.isEmpty else { return style }
        var replacements = [String: String]()
        for property in ["fill", "stroke", "marker-start", "marker-mid", "marker-end"] {
            guard let token = style[property]?.tokens, token.contains("#"),
                  let address = CSSSyntax.address(token[...], quoted: false),
                  let ref = SVGTextReference(address.url), let file = ref.file else { continue }
            let key: String
            let source: SVGDocument
            if property.hasPrefix("marker-"), embeddedType(file) == "public.svg-image" {
                // Fragment selection happens after decoding. Reuse one bounded, isolated
                // SVG document for all vertices and all marker IDs in this payload.
                guard case .vector(let inline) = try resource(file, base: document.source, nearest: false, filter: false)
                else { throw SVGError.invalidDocument }
                source = inline
                key = file
            } else {
                guard SVGTextReference.isSVGFile(file) else { continue }
                key = try SVGDocument.resourceKey(base: document.base(for: id), reference: file)
                guard key != document.source, !activeExternalDocuments.contains(key),
                      let supplied = try suppliedSVGDocument(key) else { continue }
                source = supplied
            }
            let owner: SceneBuilder
            if let cached = paintDocuments[key] {
                owner = cached
            } else {
                owner = try externalBuilder(source, viewport: viewport.size)
                paintDocuments[key] = owner
            }
            try gradients.charge()
            let fragment = ref.useFragment
            let scoped = "#" + UUID().uuidString
            if property.hasPrefix("marker-") {
                guard let target = source.ids[fragment], source.nodes[target].name == "marker" else {
                    replacements[property] = "none"
                    continue
                }
                importedMarkers[scoped] = (owner, target)
            } else if let target = source.ids[fragment], source.nodes[target].name == "pattern" {
                importedPatterns[scoped] = (owner, target)
            } else {
                gradients.imported[scoped] = (owner.gradients, "#" + fragment)
            }
            replacements[property] = "url(" + scoped + ") " + address.rest
        }
        return replacements.isEmpty ? style : style.replacingTokens(replacements)
    }

    // Only inherited URLs travel across the boundary. An explicit declaration
    // in the target can have exactly the same spelling but a different owner.
    private func inheritPaints(_ style: CSSComputedStyle, from owner: SceneBuilder) -> CSSComputedStyle {
        var replacements = [String: String]()
        for key in ["fill", "stroke"] {
            guard let tokens = style[key]?.tokens,
                  let address = CSSSyntax.address(tokens[...], quoted: false),
                  address.url.hasPrefix("#") else { continue }
            let scoped = "#" + UUID().uuidString
            if let pattern = owner.patternReference(tokens) {
                importedPatterns[scoped] = (pattern.owner ?? owner, pattern.id)
            } else {
                gradients.imported[scoped] = (owner.gradients, address.url)
            }
            replacements[key] = "url(" + scoped + ") " + address.rest
        }
        for key in ["marker-start", "marker-mid", "marker-end"] {
            guard let token = style[key]?.tokens,
                  let address = CSSSyntax.address(token[...], quoted: false),
                  let marker = owner.importedMarkers[address.url] else { continue }
            importedMarkers[address.url] = marker
        }
        return replacements.isEmpty ? style : style.replacingTokens(replacements)
    }

    private func externalUse(_ href: String, from id: Int, style: CSSComputedStyle, user: Size2D,
                             world: Affine2D, chain: [String], link: String?) throws -> Rect2D? {
        guard let reference = SVGTextReference(href), let file = reference.file,
              SVGTextReference.isSVGFile(file) else { throw SVGError.forbiddenResource }
        let key = try SVGDocument.resourceKey(base: document.base(for: id), reference: file)
        guard key != document.source, !activeExternalDocuments.contains(key) else { return nil }
        guard let source = try suppliedSVGDocument(key) else { throw SVGError.forbiddenResource }
        guard let target = source.ids[reference.useFragment] else { return nil }
        guard acceptsUseTarget(source.nodes[target].name) else { return nil }
        let child = try externalBuilder(source, viewport: user, inherited: style)
        child.activeExternalDocuments.insert(document.source)
        child.output = Output(target: output.target, toScene: output.toScene)
        child.output.clipping = output.clipping
        child.output.useGeometry = output.useGeometry
        let inherited = child.inheritPaints(style, from: self)
        try child.visit(target, root: target, parent: inherited, user: user, transform: world,
                        chain: chain, link: link)
        try child.drain(until: 0)
        try adoptExternal(child)
        output.commands += child.output.commands
        output.regions += child.output.regions
        output.labels += child.output.labels
        return child.output.bounds
    }

    func externalBuilder(_ source: SVGDocument, viewport: Size2D,
                         inherited: CSSComputedStyle? = nil) throws -> SceneBuilder {
        guard activeExternalDocuments.count < min(document.limits.depth, 16) else { throw SVGError.limitExceeded }
        let child = try source.builder(viewport, inherited: inherited, resources: supplied, text: text, conditions: conditions)
        try prepareExternal(child)
        return child
    }

    // Keep the declaring document's styles and node IDs, but expand in the
    // recipient's output space and resource budget, never on the suspended stack.
    func patternBuilder(from owner: SceneBuilder) throws -> SceneBuilder {
        let child = SceneBuilder(document: owner.document, cascade: owner.cascade, viewport: owner.viewport.size,
                                 inherited: owner.gradients.inherited, rootStyle: owner.rootStyle,
                                 rootIsEmpty: owner.rootIsEmpty, text: text, resources: supplied,
                                 hasSheets: owner.hasSheets, hasStackRules: owner.hasStackRules, conditions: conditions)
        child.ancestors = owner.ancestors
        child.expansionDepth = owner.expansionDepth
        child.importedMarkers = owner.importedMarkers
        child.importedPatterns = owner.importedPatterns
        child.gradients.imported = owner.gradients.imported
        child.output = Output(target: output.target, toScene: output.toScene)
        try prepareExternal(child)
        return child
    }

    private func prepareExternal(_ child: SceneBuilder) throws {
        child.activeExternalDocuments = activeExternalDocuments.union([child.document.source])
        child.encodedRemaining = encodedRemaining
        child.remainingPixels = remainingPixels
        child.remainingPNGWork = remainingPNGWork
        child.segments = segments
        child.surfaceBytes = surfaceBytes
        child.fonts = fonts
        child.serial = serial
        try child.gradients.charge(child.document.limits.visits - gradients.remaining)
    }

    func adoptExternal(_ child: SceneBuilder) throws {
        try gradients.charge(gradients.remaining - child.gradients.remaining)
        encodedRemaining = child.encodedRemaining
        remainingPixels = child.remainingPixels
        remainingPNGWork = child.remainingPNGWork
        segments = child.segments
        surfaceBytes = child.surfaceBytes
        fonts = child.fonts
        serial = child.serial
        images.merge(child.images) { current, _ in current }
        nearestImages.formUnion(child.nearestImages)
        for (key, value) in child.table {
            guard table.updateValue(value, forKey: key) == nil else { throw SVGError.invalidDocument }
        }
    }

    private func bindUsePaints(_ target: Int, in index: Int) throws {
        let host = stack[index]
        var bindings = [String: UsePaintBinding]()
        var sources = [String: UsePaintBinding.Source]()
        var needsBounds = false
        for key in ["fill", "stroke"] {
            let token = host.style[key]?.tokens.trimmingCharacters(in: .whitespacesAndNewlines)
                ?? (key == "fill" ? "black" : "none")
            if let channel = UsePaintBinding.channel(token) {
                if let inherited = host.usePaints[channel] {
                    bindings[key] = inherited
                } else if let marker = output.context {
                    if let tile = marker.pattern(channel) {
                        let map = try Geometry64.inverse(Geometry64.compose(marker.placement, host.world))
                        sources[key] = try .resolved(.tile(tile.relocated(map)))
                    } else {
                        sources[key] = try .resolved(.brush(marker.brush(fill: channel == "fill", world: host.world)))
                    }
                }
            } else if let pattern = patternReference(token) {
                sources[key] = .pattern(pattern)
                needsBounds = needsBounds || patternNeedsObjectBounds(pattern)
            } else {
                sources[key] = .brush(token)
                if let address = CSSSyntax.address(token[...], quoted: false), address.url.hasPrefix("#"),
                   let id = document.ids[String(address.url.dropFirst())] {
                    let node = document.nodes[id]
                    if ["linearGradient", "radialGradient"].contains(node.name),
                       node.attributes["gradientUnits"] != "userSpaceOnUse" { needsBounds = true }
                } else if token.lowercased().contains("gradient(") {
                    needsBounds = true
                }
            }
        }
        func install(_ bounds: Rect2D?, measuring: Bool) {
            let space = EffectSpace(bounds: bounds ?? .init(origin: .zero, size: .init(width: 0, height: 0)),
                                    viewport: host.referenceViewport)
            for (key, source) in sources {
                bindings[key] = UsePaintBinding(source: source, style: host.style, space: space,
                                                world: host.world, measuring: measuring)
            }
            stack[index].usePaints = bindings
        }
        // Origin probes need the host fill box too. While obtaining that box,
        // forward nested sources without recursively expanding use measurements.
        guard needsBounds, !output.measuringPaintBox else {
            install(nil, measuring: output.measuringPaintBox)
            return
        }
        install(nil, measuring: true)
        var bounds = try measureUse(target, host: host)
        if let box = bounds, box.size.width > 0, box.size.height > 0,
           sources.keys.contains(where: { bindings[$0]?.probedEmptyBox == true }) {
            // A line may have borrowed an empty recipient box for its pivot.
            // Recompute the host geometry once with the union available.
            install(box, measuring: false)
            bounds = try measureUse(target, host: host)
        }
        install(bounds, measuring: false)
    }

    private func measureUse(_ target: Int, host: Frame) throws -> Rect2D? {
        let previous = output.useGeometry
        let geometry = try UseGeometry(toScene: Geometry64.compose(previous?.toScene ?? output.toScene, host.world))
        // Provisional pivots are valid only within this fill-box traversal.
        let origins = output.originBoxes
        output.originBoxes = [:]
        output.measuringPaintBox = true
        output.useGeometry = geometry
        defer {
            output.useGeometry = previous
            output.measuringPaintBox = false
            output.originBoxes = origins
        }
        // Keep the host on the same ancestry stack so style inheritance,
        // viewport overrides and reference cycles follow normal traversal.
        let depth = stack.count
        try visit(target, root: host.root, parent: host.style, user: host.user, transform: .identity,
                  chain: host.chain, link: host.link)
        try drain(until: depth)
        return geometry.bounds
    }

    // Reuse the geometry-only traversal, suppressing just the subject's transform.
    // Descendant origins, use x/y, viewport mappings and switch selection still apply.
    private func measureOrigin(_ instance: SVGInstance, placement: Affine2D, stroke: Bool,
                               visitSubject: () throws -> Void) throws -> Rect2D? {
        if let cached = output.originBoxes[instance] { return cached }
        guard expansionDepth < 16 else { throw SVGError.limitExceeded }
        let previous = output.useGeometry
        let geometry = try UseGeometry(toScene: Geometry64.compose(previous?.toScene ?? output.toScene, placement),
                                       stroke: stroke)
        output.useGeometry = geometry
        expansionDepth += 1
        defer { output.useGeometry = previous; expansionDepth -= 1 }
        let depth = stack.count
        try visitSubject()
        try drain(until: depth)
        if previous != nil { output.originBoxes.updateValue(geometry.bounds, forKey: instance) }
        return geometry.bounds
    }

    /**
     * @brief 访问单个 SVG 节点，计算样式、局部变换与视口裁剪，并发射图元命令或压入子节点帧。
     *
     * @param id 待访问节点的索引。
     * @param root 当前选择器匹配与 `<use>` 实例覆盖所使用的子树根节点索引。
     * @param parent 父节点的计算样式；定义根节点展开时为 `nil`。
     * @param user 父级传入的用户坐标系参考尺寸。
     * @param transform 父级累计到输出空间的仿射变换。
     * @param chain 当前 `<use>` 展开链。
     * @param link 父级传递的超链接地址。
     * @param definition 非 `nil` 时表示正在展开定义节点，并作为前置映射复合到局部变换中。
     * @param clipViewport 裁剪定义根节点的参照视口。
     * @param asImage 是否以嵌入图像的规则处理当前文档根节点。
     * @throws 当超过深度/预算限制、检测到循环引用、资源缺失或几何/样式解析失败时抛出错误。
     */
    private func visit(_ id: Int, root: Int, parent: CSSComputedStyle?, user: Size2D, transform: Affine2D,
                       chain: [String], link: String?, definition: Affine2D? = nil,
                       clipViewport: Rect2D? = nil, asImage: Bool = false, measuringSelf: Bool = false) throws {
        if id == 0, rootIsEmpty { return }
        guard ancestors.count < document.limits.depth else { throw SVGError.limitExceeded }
        try gradients.charge()
        if ancestors.contains(id) {
            // A use can re-enter an active node through the target's children.
            // Only recover within the same output, where use is the sole way
            // for the document tree to revisit a node.
            let outputID = ObjectIdentifier(output)
            let frames = stack.reversed().prefix(while: { $0.outputID == outputID })
            if frames.contains(where: { $0.id == id }) { return }
            throw SVGError.cyclicReference
        }
        var node = document.nodes[id]
        let renderable = Self.renderableElements.contains(node.name)
        // Non-rendering nodes remain in the document for styling and ID lookup.
        if definition == nil, !renderable, !(node.name == "symbol" && root == id) { return }
        // Images and switches do not contribute silhouettes to a clipPath.
        if output.clipping && (node.name == "image" || node.name == "switch") { return }
        if definition == nil || renderable {
            guard conditions.matches(node) else { return }
        }
        let tree = Tree(nodes: document.nodes, root: root)
        var style: CSSComputedStyle
        var shared: PathStyle?
        if id == 0 {
            style = rootStyle
        } else if definition != nil {
            style = try gradients.style(id)
        } else if !hasSheets, node.name == "path", node.attributes["style"] == nil,
                  let cache = stack.last?.paths {
            let key = tree.presentation(id)
            if let match = cache.entries[key] {
                style = match.style
                shared = match
            } else {
                style = try cascade.svgStyle(for: id, in: tree, inheriting: parent)
                if cache.entries.count < 128 {
                    let entry = PathStyle(style)
                    cache.entries[key] = entry
                    shared = entry
                }
            }
        } else {
            let computed = try cascade.svgStyle(for: id, in: tree, inheriting: parent)
            // Like nested svg, explicit use/symbol viewport dimensions are
            // attributes. Keep CSS-only sizing for an unspecified axis.
            if node.name == "use" || node.name == "symbol" {
                var dimensions = [String: String]()
                for key in ["width", "height"] {
                    if let value = node.attributes[key]?.trimmingCharacters(in: .whitespacesAndNewlines),
                       value != computed[key]?.tokens,
                       value == "auto" || Double(value)?.isFinite == true ||
                        CSSNumeric(value, allowsViewportUnits: true) != nil {
                        dimensions[key] = value
                    }
                }
                style = dimensions.isEmpty ? computed : computed.replacingTokens(dimensions)
            } else {
                style = computed
            }
        }
        let maskDefinition = node.name == "mask"
        // display on a definition does not hide its referenced content.
        // A child of that definition still observes its own display property.
        let markerDefinition = definition != nil && node.name == "marker"
        if style["display"]?.tokens == "none", !maskDefinition, node.name != "clipPath", !markerDefinition { return }
        style = try bindExternalPaints(style, at: id)
        let useTarget: Int?
        var externalHref: String?
        if node.name == "use" {
            let href = node.href?.trimmingCharacters(in: .whitespacesAndNewlines)
            if let href, SVGTextReference.isDataURL(href) { return }
            externalHref = href.flatMap { !$0.isEmpty && !$0.hasPrefix("#") ? $0 : nil }
            useTarget = localUseTarget(href, from: id)
            guard useTarget != nil || externalHref != nil else { return }
        } else {
            useTarget = nil
        }
        // Keep duplicate IDs for CSS matching, but never alias hit-test identities.
        let uniqueID = node.attributes["id"].flatMap { document.ids[$0] == id ? $0 : nil }
        let instance = SVGInstance(source: document.source, node: uniqueID ?? node.key, useChain: chain)
        let cssPath = node.name == "path" ? style["d"]?.tokens : nil
        if let cssPath { try node.applyCSSPath(cssPath, limit: segments) }
        // Only immutable XML geometry can share a measure by document node ID.
        let cachedMeasure = cssPath == nil ? measures[id] : nil
        let shapes = Shapes(user: user, viewport: viewport.size, style: style, node: node)
        var lengths: ShapeFontLengths?
        func fontContext(_ units: Set<String>, _ basis: Double) throws -> CSSLengthContext {
            try shapeLengthContext(shapes, id: id, usingSceneAncestry: true,
                                   units: units, basis: basis, lengths: &lengths)
        }
        let geometry = output.useGeometry
        let outputID = ObjectIdentifier(output)
        var local = try measuringSelf || node.name == "mask" ? Affine2D.identity
            : svgElementTransform(style["transform"]?.tokens, patternGrid: output.patternGrid)
        let userBox = Rect2D(origin: .zero, size: user)
        let visible = (style["visibility"]?.tokens ?? "visible") == "visible"
        var sizedShape: Shapes.Outline?
        var originMeasure: PathMeasure?
        let transformBox = style["transform-box"]?.tokens.lowercased() ?? "view-box"
        let fillBox = transformBox == "fill-box" || transformBox == "content-box"
        let strokeBox = transformBox == "stroke-box" || transformBox == "border-box"
        let needsPivot = local.a != 1 || local.b != 0 || local.c != 0 || local.d != 1
        let resolveOrigin = definition == nil || clipViewport != nil
        let measureImage = node.name == "image" && resolveOrigin && (fillBox || strokeBox) && needsPivot
        // A singular image must not fetch a resource just to resolve its pivot.
        if measureImage {
            let placement = try Geometry64.compose(transform, local)
            guard (try? Geometry64.inverse(placement)) != nil else { return }
        }
        let preparedImage = try measureImage ? imageLayout(id, shapes, visible: visible, world: Geometry64.compose(transform, local)) : nil
        if resolveOrigin {
            var origin = style["transform-origin"]?.tokens
            var reference = transformBox == "view-box" ? clipViewport ?? userBox : nil
            if fillBox || strokeBox, needsPivot, definition == nil,
               ["g", "a", "switch", "use", "text"].contains(node.name) || (node.name == "svg" && id != 0) {
                let placement = try Geometry64.compose(transform, local)
                guard (try? Geometry64.inverse(placement)) != nil else { return }
                reference = try measureOrigin(instance, placement: placement, stroke: strokeBox) {
                    try visit(id, root: root, parent: parent, user: user, transform: .identity,
                              chain: chain, link: link, measuringSelf: true)
                }
                if geometry == nil { output.originBoxes.removeValue(forKey: instance) }
                origin = origin ?? "0 0"
            } else if let preparedImage {
                reference = preparedImage.target
                origin = origin ?? "0 0"
            } else if fillBox || strokeBox, needsPivot, Self.shapeElements.contains(node.name) {
                // Resolve the pivot in local geometry before composing the instance or parent.
                let outline = try shapeOutline(shapes, id: id, usingSceneAncestry: true)
                guard !outline.path.isEmpty else { return }
                guard outline.path.count <= segments else { throw SVGError.limitExceeded }
                sizedShape = outline
                origin = origin ?? "0 0"
                if strokeBox, let pen = try originStroke(id, style: style, user: user, bounds:
                    outline.roundedBox?.bounds ?? cachedMeasure?.bounds ??
                    PathMeasure.bounds(of: outline.path, transformedBy: .identity)) {
                    // Moving the pivot changes translation only. The linear part already
                    // determines the local extent of a non-scaling pen.
                    let placement = try Geometry64.compose(transform, local)
                    guard (try? Geometry64.inverse(placement)) != nil else { return }
                    let measure = try cachedMeasure ?? PathMeasure(outline.path, tolerance: 0.1)
                    originMeasure = measure
                    reference = try clipStrokeBounds(outline.path, shape: node.name, measure: measure,
                        cornerRadii: outline.roundedBox?.radii, stroke: pen, world: placement,
                        nonScaling: style["vector-effect"]?.tokens == "non-scaling-stroke", needsLocalBox: true).0
                } else if let bounds = outline.roundedBox?.bounds ?? cachedMeasure?.bounds {
                    reference = bounds
                } else if geometry != nil {
                    reference = try PathMeasure.bounds(of: outline.path, transformedBy: .identity)
                } else {
                    let measure = try PathMeasure(outline.path, tolerance: 0.1)
                    originMeasure = measure
                    reference = measure.bounds
                }
            }
            if let reference {
                local = try svgApplyTransformOrigin(local, origin, reference: reference,
                                                    viewport: shapes.viewport, verticalInlineAxis: style.verticalViewportInlineAxis,
                                                    fontContext: fontContext)
            }
        }
        if let definition { local = try Geometry64.compose(definition, local) }
        var childSize = user
        var referenceViewport = clipViewport ?? stack.last.flatMap {
            $0.outputID == outputID ? $0.referenceViewport : nil
        } ?? userBox
        var viewportClip: Rect2D?
        let nestedSVG = node.name == "svg" && id != 0
        let viewportFontContext = nestedSVG ? fontContext : nil
        if node.name == "use" || nestedSVG {
            let x = try shapes.x("x", fontContext: viewportFontContext)
            let y = try shapes.y("y", fontContext: viewportFontContext)
            local = try Geometry64.compose(local, .init(translationX: x, y: y))
        }
        if node.name == "svg" || node.name == "symbol" {
            // A use instance can override either dimension independently. Resolve
            // both against the parent viewport before applying the target viewBox.
            func dimension(_ key: String, basis: Double) throws -> Double {
                if id == 0 { return basis }
                let override = id == root ? parent?[key]?.tokens : nil
                let host = override != nil && override != "auto" ? parent : nil
                let specified = host ?? style
                // Nested svg sizes are XML attributes, not CSS geometry properties
                // (SVG WG #1059). An explicit use dimension still takes precedence.
                let length = nestedSVG && host == nil
                    ? node.attributes[key]?.trimmingCharacters(in: .whitespacesAndNewlines)
                    : specified[key]?.tokens
                return try svgLength(length, basis: basis, viewport: viewport.size, fallback: basis,
                                     verticalInlineAxis: specified.verticalViewportInlineAxis,
                                     fontContext: host == nil ? viewportFontContext : nil)
            }
            let width = try dimension("width", basis: user.width)
            let height = try dimension("height", basis: user.height)
            guard width >= 0, height >= 0 else { throw SVGError.invalidGeometry }
            if width == 0 || height == 0 { return }
            let size = try Size2D(width: width, height: height).checked()
            let box = id == 0 ? document.rootViewBox : try svgViewBox(node.attributes["viewBox"])
            if box?.size.isEmptyViewBox == true { return }
            // The referencing image already fitted its viewport to the intrinsic size.
            let aspectRatio = id == 0 && asImage ? "none" : node.attributes["preserveAspectRatio"]
            let mapping = try box.map { try svgMapping($0, size, aspectRatio) } ?? .identity
            referenceViewport = box ?? .init(origin: .zero, size: size)
            childSize = referenceViewport.size
            if node.name == "symbol" {
                let position = try Point2D(shapes.x("x"), shapes.y("y"))
                let reference = try svgSymbolReference(node.attributes, mapping: mapping, user: childSize)
                let placement = position - reference
                local = try Geometry64.compose(local, .init(translationX: placement.x, y: placement.y))
            }
            if box != nil { local = try Geometry64.compose(local, mapping) }
            if id != 0, !style.showsOverflow {
                viewportClip = try Geometry64.inverse(mapping).enclosing(.init(origin: .zero, size: size))
            }
        }
        let world = try Geometry64.compose(transform, local)
        guard let inverse = try? Geometry64.inverse(world) else { return }
        if sizedShape == nil, node.name == "rect" || node.name == "circle" || node.name == "ellipse" {
            let outline = try shapeOutline(shapes, id: id, usingSceneAncestry: true)
            guard !outline.path.isEmpty else { return }
            sizedShape = outline
        }
        ancestors.insert(id)
        let commandStart = output.commands.count
        if geometry == nil { output.commands.append(.push(instance, local)) }
        let start = output.regions.count
        if geometry == nil, let rect = viewportClip {
            try reserve(rect, in: world)
            output.commands.append(try viewportGroup(rect))
        }
        // Hidden leaf geometry still sizes its ancestors. It does not set up
        // filters or other effects that could paint without source pixels.
        let hiddenLeaf = !visible && (Self.shapeElements.contains(node.name) || node.name == "image")
        let group = try geometry == nil && !hiddenLeaf
            ? reserveGroup(style, maskDefinition: maskDefinition, shape: Self.shapeElements.contains(node.name)) : nil
        // Link only active clip, mask and filter references in this output. Definitions have
        // independent coordinates and may be visited while a reference is active.
        let clipAncestor = try stack.last.flatMap { frame -> ClipAncestor? in
            guard geometry == nil, frame.outputID == outputID else { return nil }
            if frame.clipBox == .stroke || frame.needsFillBounds {
                let needsStroke = frame.clipBox == .stroke || frame.clipAncestor?.needsStroke == true
                return .init(needsStroke: needsStroke, index: stack.count - 1, transform: local)
            }
            guard let ancestor = frame.clipAncestor else { return nil }
            return try .init(needsStroke: ancestor.needsStroke, index: ancestor.index,
                             transform: Geometry64.compose(ancestor.transform, local))
        }
        let clipBox = !output.clipping && group != nil
            ? projectedClipBox(style["clip-path"]?.tokens) : nil
        let needsFillBounds = clipBox == .fill || (group != nil && (
            maskNeedsFillBounds(style["mask"]?.tokens) ||
            groupFilter(style, maskDefinition: maskDefinition)?.lowercased().contains("url(") == true
        ))
        let contentsStart = output.commands.count
        var bounds, strokeBounds: Rect2D?
        var fillProjection, strokeProjection: ClipProjection?
        var children: ArraySlice<Int> = []
        var scope = root, instances = chain
        switch node.name {
        case "svg", "symbol", "g", "a", "marker", "pattern", "mask", "clipPath":
            children = try childrenInPaintOrder(node.children, parent: style, tree: tree)
        case "switch":
            // Select before evaluating display or visibility on the child.
            for child in node.children {
                try gradients.charge()
                let candidate = document.nodes[child]
                if Self.renderableElements.contains(candidate.name), conditions.matches(candidate) {
                    children = [child]
                    break
                }
            }
        case "image":
            let layout = try measureImage ? preparedImage : imageLayout(id, shapes, visible: visible, world: world)
            if let layout {
                bounds = layout.target
                if let geometry {
                    try geometry.include(world.enclosing(layout.target))
                } else if visible, let content = layout.content {
                    try drawImage(content, target: layout.target, shapes: shapes, world: world,
                                  instance: instance, link: link)
                }
            }
        case "text":
            let inheritedLanguage = inheritedTextAttribute(for: id, \.languageAttribute)
            // Inline filter groups need the already painted text prefix as well
            // as completed siblings of the outer text element.
            let index = stack.count
            stack.append(Frame(usePaints: usePaints, id: id, root: root, style: style, user: user,
                               referenceViewport: referenceViewport, world: world,
                               chain: chain, link: link, local: local, outputID: outputID,
                               commandStart: commandStart, contentsStart: contentsStart, groupIndex: group,
                               viewportClip: viewportClip, regionStart: start, bounds: nil, clipBox: clipBox, children: []))
            let needsStroke = geometry?.stroke == true || clipBox == .stroke || clipAncestor?.needsStroke == true
            let boxes = try drawText(id, tree: tree, style: style, viewport: referenceViewport, world: world,
                                    instance: instance, link: link, inheritedLanguage: inheritedLanguage,
                                    needsStroke: needsStroke) { fill, stroke, projection, textPen in
                guard geometry != nil || clipAncestor != nil else { return }
                let cells = ClipProjection.text(projection, nil)
                let pen = ClipProjection.text(projection, textPen)
                try geometry?.include(projectBounds(stroke ?? fill, pen, in: world))
                if let clipAncestor {
                    try includeClipBounds(fill, in: clipAncestor, fillProjection: cells,
                                          strokeBounds: stroke, strokeProjection: pen)
                }
            }
            stack[index].bounds = boxes.fill
            stack[index].projectedStroke = boxes.stroke
            // A hidden text root can still have visible inline descendants.
            if !visible, let group, output.commands.count == contentsStart {
                output.commands.remove(at: group)
                stack[index].groupIndex = nil
            }
            return
        case "use":
            if let useTarget {
                scope = useTarget
                instances.append(node.key)
                children = [useTarget]
            } else if let externalHref {
                bounds = try externalUse(externalHref, from: id, style: style, user: user, world: world,
                                         chain: chain + [node.key], link: link)
            }
        default:
            let path = try sizedShape?.path ?? shapePath(shapes, id: id, usingSceneAncestry: true)
            guard path.count <= segments else { throw SVGError.limitExceeded }
            segments -= path.count
            guard !path.isEmpty else { break }
            if let geometry {
                // Cubic quarter arcs can overshoot the true conic after an axis mix.
                // The host paint must use the geometric box, not the drawn approximation.
                if geometry.stroke, let pen = try originStroke(id, style: style, user: user, bounds:
                    originMeasure?.bounds ?? sizedShape?.roundedBox?.bounds ?? cachedMeasure?.bounds ??
                    PathMeasure.bounds(of: path, transformedBy: .identity)) {
                    let measure = try originMeasure ?? cachedMeasure ?? PathMeasure(path, tolerance: 0.1)
                    let (box, projection) = try clipStrokeBounds(path, shape: node.name, measure: measure,
                        cornerRadii: sizedShape?.roundedBox?.radii, stroke: pen, world: world,
                        nonScaling: style["vector-effect"]?.tokens == "non-scaling-stroke", needsLocalBox: true)
                    try geometry.include(projectBounds(box, projection, in: world))
                } else if let box = sizedShape?.roundedBox {
                    try geometry.include(projectedRoundedBoxBounds(box.bounds, cornerRadii: box.radii,
                                                                   halfWidth: 0, penToLocal: .identity, toReference: world))
                } else {
                    try geometry.include(path, cachedBounds: cachedMeasure?.bounds, in: world)
                }
                break
            }
            let measure: PathMeasure
            if let existing = cachedMeasure { measure = existing }
            else {
                measure = try originMeasure ?? PathMeasure(path, tolerance: 0.1)
                if cssPath == nil, node.geometry != nil { measures[id] = measure }
            }
            bounds = measure.bounds
            let cornerRadii = clipAncestor == nil ? nil : sizedShape?.roundedBox?.radii
            if let cornerRadii {
                fillProjection = .roundedBox(bounds: measure.bounds, cornerRadii: cornerRadii,
                                               halfWidth: 0, penToLocal: .identity)
            } else if clipAncestor != nil, node.name != "rect" {
                // Different ancestors can request fill and stroke boxes for the same path.
                fillProjection = .geometry(path)
            }
            let paint = try visible ? draw(path, style: style, viewport: referenceViewport, measure: measure,
                                           world: world, node: node, id: id, shared: shared) : nil
            if clipBox == .stroke || clipAncestor?.needsStroke == true {
                // Visibility suppresses ink and hits, but an ancestor's stroke box
                // still includes the undashed pen. Avoid emitting hidden effects.
                let stroke = try visible ? paint?.style : originStroke(id, style: style, user: user, bounds: measure.bounds)
                if let stroke {
                    (strokeBounds, strokeProjection) = try clipStrokeBounds(path, shape: node.name, measure: measure,
                        cornerRadii: cornerRadii, stroke: stroke, world: world,
                        nonScaling: style["vector-effect"]?.tokens == "non-scaling-stroke",
                        needsLocalBox: clipBox == .stroke)
                }
            }
            guard visible else { break }
            if let paint, paint.fill != nil, output.clipping || style["pointer-events"]?.tokens != "none" {
                output.regions.append(.init(inverse: inverse, measure: measure, rule: paint.rule,
                                            hit: .init(instance: instance, link: link, text: nil)))
            }
            let title = node.children.first { document.nodes[$0].name == "title" }
            if let label = node.attributes["aria-label"] ?? title.map({ document.nodes[$0].text }) {
                let bounds = try world.enclosing(measure.bounds)
                output.labels.append(.init(instance: instance, label: label, role: node.attributes["role"] ?? "img", bounds: bounds))
            }
        }
        if let bounds, let clipAncestor {
            try includeClipBounds(bounds, in: clipAncestor, fillProjection: fillProjection,
                                    strokeBounds: strokeBounds, strokeProjection: strokeProjection)
        }
        stack.append(Frame(paths: !hasSheets && children.count >= 8 ? SiblingPaths() : nil,
                           usePaints: usePaints,
                           id: id, root: scope, style: style, user: childSize,
                           referenceViewport: referenceViewport, world: world,
                           chain: instances, link: node.name == "a" ? node.href : link,
                           local: local, outputID: outputID, commandStart: commandStart,
                           contentsStart: contentsStart, groupIndex: group, viewportClip: geometry == nil ? viewportClip : nil,
                           regionStart: start, bounds: bounds, clipAncestor: clipAncestor, clipBox: clipBox,
                           needsFillBounds: needsFillBounds, projectedStroke: clipBox == .stroke ? strokeBounds : nil,
                           children: children))
        if let useTarget, !output.clipping {
            try bindUsePaints(useTarget, in: stack.count - 1)
        }
    }

    enum TextProjection {
        case cells(TextCellProjection)
        case outline([PathElement2D])
    }

    private enum ClipProjection {
        case text(TextProjection, TextPen?)
        case geometry([PathElement2D])
        case segments(SegmentStroke)
        case straightContour(StraightContourStroke)
        case bezierContour(BezierContourStroke)
        case roundedBox(bounds: Rect2D, cornerRadii: Size2D, halfWidth: Double, penToLocal: Affine2D)
        case rectangle(RectangleStroke)
    }

    private func includeClipBounds(_ fillBounds: Rect2D, in ancestor: ClipAncestor,
                                     fillProjection: ClipProjection? = nil, strokeBounds: Rect2D? = nil,
                                     strokeProjection: ClipProjection? = nil) throws {
        var target = ancestor
        while true {
            try gradients.charge()
            let transform = target.transform
            let i = target.index
            // URL filters, object-relative masks and fill-box clips share one projection.
            // A stroke-box on the same group can require a different union.
            var fill: Rect2D?
            if stack[i].needsFillBounds {
                let rect = try projectBounds(fillBounds, fillProjection, in: transform)
                fill = rect
                stack[i].projectedFill = try stack[i].projectedFill.map { try $0.union(rect) } ?? rect
            }
            if stack[i].clipBox == .stroke {
                let rect: Rect2D
                if let strokeBounds {
                    rect = try projectBounds(strokeBounds, strokeProjection, in: transform)
                } else {
                    rect = try fill ?? projectBounds(fillBounds, fillProjection, in: transform)
                }
                stack[i].projectedStroke = try stack[i].projectedStroke.map { try $0.union(rect) } ?? rect
            }
            guard let parent = stack[target.index].clipAncestor else { return }
            target = try .init(needsStroke: parent.needsStroke, index: parent.index,
                               transform: Geometry64.compose(parent.transform, transform))
        }
    }

    private func projectBounds(_ bounds: Rect2D, _ projection: ClipProjection?, in transform: Affine2D) throws -> Rect2D {
        let mixesAxes = (transform.b != 0 || transform.c != 0) && (transform.a != 0 || transform.d != 0)
        let rect: Rect2D
        switch projection {
        case .text(let projection, let pen)? where mixesAxes:
            let projected: Rect2D
            switch projection {
            case .cells(let cells):
                projected = try cells.bounds(in: transform, charge: { try gradients.charge($0) })
                    ?? transform.enclosing(bounds)
            case .outline(let path):
                // Without selection cells, project the ink itself, including curve extrema.
                try gradients.charge(path.count)
                projected = try PathMeasure.bounds(of: path, transformedBy: transform)
            }
            rect = try expandedStrokeBounds(projected, padding: textPadding(pen, in: transform))
        case .geometry(let path)? where mixesAxes:
            try gradients.charge(path.count)
            rect = try PathMeasure.bounds(of: path, transformedBy: transform)
        case .segments(let segments)? where mixesAxes:
            // The transformed local box includes empty corners around a round
            // cap or an oblique line. Project the segments before boxing them.
            try gradients.charge(segments.path.count / 2)
            rect = try disconnectedStrokeBounds(segments, toReference: transform) ?? transform.enclosing(bounds)
        case .roundedBox(let box, let cornerRadii, let halfWidth, let penToLocal)? where mixesAxes:
            rect = try projectedRoundedBoxBounds(box, cornerRadii: cornerRadii, halfWidth: halfWidth,
                                                 penToLocal: penToLocal, toReference: transform)
        case .rectangle(let rectangle)?:
            rect = try rectangle.bounds(in: transform) ?? transform.enclosing(bounds)
        case .straightContour(let contour)?:
            try gradients.charge(contour.vertexCount)
            rect = try contour.bounds(in: transform)
        case .bezierContour(let contour)?:
            rect = try contour.bounds(in: transform) { try gradients.charge() }
        default:
            rect = try transform.enclosing(bounds)
        }
        return rect
    }

    struct TextPen {
        let radius: Double
        let fixedToLocal: Affine2D?
    }

    func textPen(_ cells: Rect2D, id: Int, inlineStyles: [Int: CSSComputedStyle],
                 style: CSSComputedStyle, user: Size2D, world: Affine2D) throws -> TextPen? {
        guard let stroke = try originStroke(id, style: style, user: user, inlineStyles: inlineStyles, bounds: cells) else { return nil }
        let fixed = style["vector-effect"]?.tokens == "non-scaling-stroke"
        let inverse = try fixed ? Geometry64.inverse(strokePen(world, nonScaling: true)) : nil
        return TextPen(radius: stroke.width / 2, fixedToLocal: inverse)
    }

    func textPadding(_ pen: TextPen?, in transform: Affine2D) throws -> Point2D {
        guard let pen else { return .zero }
        if let fixed = pen.fixedToLocal {
            // Project the device pen once, without boxing an intermediate ellipse.
            return try roundPenPadding(pen.radius, toUser: Geometry64.compose(transform, fixed))
        }
        return Point2D(pen.radius * (abs(transform.a) + abs(transform.c)),
                       pen.radius * (abs(transform.b) + abs(transform.d)))
    }

    private func originStroke(_ id: Int, style: CSSComputedStyle, user: Size2D,
                              inlineStyles: [Int: CSSComputedStyle] = [:],
                              usingSceneAncestry: Bool = true,
                              bounds: @autoclosure () throws -> Rect2D) throws -> StrokeStyle? {
        guard let token = style["stroke"]?.tokens.trimmingCharacters(in: .whitespacesAndNewlines) else { return nil }
        func pen() throws -> StrokeStyle? {
            let length = styleLengthResolver(id, style: style, user: user, inlineStyles: inlineStyles,
                                             usingSceneAncestry: usingSceneAncestry)
            return try style.svgStrokeStyle(width: length(style["stroke-width"]?.tokens, "stroke-width"))
        }
        // Resolve local URLs with the same fallback rules as drawing. A nil brush
        // removes the pen, while a transparent brush still has stroke geometry.
        if let address = CSSSyntax.address(token[...], quoted: false), address.url.hasPrefix("#") {
            let space = try EffectSpace(bounds: bounds(), viewport: .init(origin: .zero, size: user))
            if let pattern = patternReference(token) {
                if case .brush(nil) = try resolvePattern(pattern, style: style, in: space) { return nil }
            } else if try style.resolvePaint(token, in: space, resolver: gradients) == nil {
                return nil
            }
        }
        if let channel = UsePaintBinding.channel(token), let binding = usePaints[channel] {
            if case .brush(nil) = try contextSource(binding, recipient: style, probe: binding.measuring ? bounds() : nil) {
                return nil
            }
            return try pen()
        }
        switch token.lowercased() {
        case "none": return nil
        case "context-fill" where output.context?.paint?.fill == nil && output.context?.pattern("fill") == nil:
            return nil
        case "context-stroke" where output.context?.paint?.stroke == nil && output.context?.pattern("stroke") == nil:
            return nil
        default: return try pen()
        }
    }

    private func clipStrokeBounds(_ path: [PathElement2D], shape: String, measure: PathMeasure, cornerRadii: Size2D?,
                                  stroke: StrokeStyle, world: Affine2D, nonScaling: Bool,
                                  needsLocalBox: Bool) throws -> (Rect2D, ClipProjection?) {
        switch shape {
        case "rect", "circle", "ellipse":
            // The local axis extrema lie on the offset sides or curve tangents.
            // A rectangle's corner joins stay within those side offsets.
            let halfWidth = stroke.width / 2
            let toPen = try strokePen(world, nonScaling: nonScaling)
            let penToLocal = try Geometry64.inverse(toPen)
            let bounds = try expandedStrokeBounds(measure.bounds, padding: roundPenPadding(halfWidth, toUser: penToLocal))
            if let cornerRadii {
                return (bounds, .roundedBox(bounds: measure.bounds, cornerRadii: cornerRadii,
                                            halfWidth: halfWidth, penToLocal: penToLocal))
            }
            guard shape == "rect" else { return (bounds, nil) }
            if stroke.outlineJoin == nil, stroke.join == .round {
                return (bounds, .roundedBox(bounds: measure.bounds, cornerRadii: .init(width: 0, height: 0),
                                            halfWidth: halfWidth, penToLocal: penToLocal))
            }
            return (bounds, .rectangle(.init(box: measure.bounds, style: stroke, toPen: toPen, penToLocal: penToLocal)))
        default:
            let segments = try segmentStroke(path, style: stroke, world: world, nonScaling: nonScaling)
            let bounds = try segments.flatMap { try disconnectedStrokeBounds($0) } ?? measure.strokeBounds(stroke)
            if segments == nil, shape == "polyline" || shape == "polygon" || shape == "path" {
                let toPen = try strokePen(world, nonScaling: nonScaling)
                let penToLocal = try Geometry64.inverse(toPen)
                // A path made of lines has the same joins and caps as the
                // equivalent polyline or polygon, regardless of the SVG tag.
                if let contour = try StraightContourStroke(path, style: stroke, toPen: toPen, penToLocal: penToLocal) {
                    if needsLocalBox { try gradients.charge(contour.vertexCount) }
                    let local = needsLocalBox ? try contour.bounds(in: .identity) : bounds
                    return (local, .straightContour(contour))
                }
                if shape == "path" {
                    // Multiple subpaths need independent endpoints, even if
                    // every segment is linear. The general projector handles both.
                    try gradients.charge(path.count)
                    if let contour = try BezierContourStroke(path, style: stroke, toPen: toPen, penToLocal: penToLocal) {
                        let local = needsLocalBox ? try contour.bounds(in: .identity) { try gradients.charge() } : bounds
                        return (local, .bezierContour(contour))
                    }
                }
            }
            return (bounds, segments.map(ClipProjection.segments))
        }
    }

    private func projectedRoundedBoxBounds(_ box: Rect2D, cornerRadii: Size2D, halfWidth: Double,
                                           penToLocal: Affine2D, toReference: Affine2D) throws -> Rect2D {
        let halfSize = Point2D(box.size.width / 2, box.size.height / 2)
        let center = toReference.map(box.origin + halfSize)
        guard center.x.isFinite, center.y.isFinite else { throw SVGError.invalidGeometry }
        let rx = min(cornerRadii.width, halfSize.x), ry = min(cornerRadii.height, halfSize.y)
        let innerX = halfSize.x - rx, innerY = halfSize.y - ry
        // The inner rectangle and elliptical corners contribute independent extents.
        let radii = Point2D(
            abs(toReference.a) * innerX + abs(toReference.c) * innerY + hypot(toReference.a * rx, toReference.c * ry),
            abs(toReference.b) * innerX + abs(toReference.d) * innerY + hypot(toReference.b * rx, toReference.d * ry))
        let penToReference = try Geometry64.compose(toReference, penToLocal)
        let extent = radii + roundPenPadding(halfWidth, toUser: penToReference)
        return try expandedStrokeBounds(.init(origin: center, size: .init(width: 0, height: 0)), padding: extent)
    }

    private struct SegmentStroke {
        let path: [PathElement2D]
        let cap: LineCap
        let halfWidth: Double
        let toPen, penToLocal: Affine2D

        var pairs: some Sequence<(PathElement2D, PathElement2D)> {
            stride(from: 0, to: path.count, by: 2).lazy.map { (path[$0], path[$0 + 1]) }
        }
    }

    private func segmentStroke(_ path: [PathElement2D], style: StrokeStyle, world: Affine2D,
                               nonScaling: Bool) throws -> SegmentStroke? {
        guard path.count.isMultiple(of: 2), stride(from: 0, to: path.count, by: 2).allSatisfy({ index in
            let pair = (path[index], path[index + 1])
            if case (.move, .line) = pair { return true }
            return false
        }) else { return nil }
        let toPen = try strokePen(world, nonScaling: nonScaling)
        return try .init(path: path, cap: style.startCap, halfWidth: style.width / 2,
                         toPen: toPen, penToLocal: Geometry64.inverse(toPen))
    }

    private func disconnectedStrokeBounds(_ stroke: SegmentStroke, toReference: Affine2D = .identity) throws -> Rect2D? {
        let linear = Affine2D(a: toReference.a, b: toReference.b, c: toReference.c, d: toReference.d, tx: 0, ty: 0)
        let penToReference = try Geometry64.compose(linear, stroke.penToLocal)
        var bounds: Rect2D?
        // Each open one-segment subpath has its own direction and caps.
        for case (.move(let start), .line(let end)) in stroke.pairs {
            let a = toReference.map(start), b = toReference.map(end)
            let centerline = Rect2D(origin: .init(min(a.x, b.x), min(a.y, b.y)),
                                    size: .init(width: abs(b.x - a.x), height: abs(b.y - a.y)))
            let pad = try segmentStrokePadding(end - start, cap: stroke.cap, halfWidth: stroke.halfWidth,
                                               toPen: stroke.toPen, toUser: penToReference)
            let box = try expandedStrokeBounds(centerline, padding: pad)
            bounds = try bounds.map { try $0.union(box) } ?? box
        }
        return bounds
    }

    func expandedStrokeBounds(_ box: Rect2D, padding pad: Point2D) throws -> Rect2D {
        let size = Size2D(width: box.size.width + 2 * pad.x, height: box.size.height + 2 * pad.y)
        guard size.width.isFinite, size.height.isFinite else { throw SVGError.invalidGeometry }
        return Rect2D(origin: box.origin - pad, size: size)
    }

    func strokePen(_ world: Affine2D, nonScaling: Bool) throws -> Affine2D {
        guard nonScaling else { return .identity }
        let pen = try Geometry64.compose(output.useGeometry?.toScene ?? output.toScene, world)
        return .init(a: pen.a, b: pen.b, c: pen.c, d: pen.d, tx: 0, ty: 0)
    }

    private func roundPenPadding(_ halfWidth: Double, toUser: Affine2D) -> Point2D {
        // The pen disk becomes an ellipse with axis extents given by the row norms.
        .init(halfWidth * hypot(toUser.a, toUser.c), halfWidth * hypot(toUser.b, toUser.d))
    }

    private func segmentStrokePadding(_ segment: Point2D, cap: LineCap, halfWidth: Double,
                                      toPen: Affine2D, toUser: Affine2D) throws -> Point2D {
        // The undashed stroke has caps and no joins. Project its extent from
        // the stroking coordinate space to user space without translation.
        if cap == .round {
            return roundPenPadding(halfWidth, toUser: toUser)
        }
        let delta = toPen.map(segment)
        let length = hypot(delta.x, delta.y)
        guard length.isFinite else { throw SVGError.invalidGeometry }
        if length == 0 {
            let padding = StrokeTerminals.pointPadding(cap, radius: halfWidth, projection: toUser)
            return .init(padding.x, padding.y)
        }
        let tangent = Point2D(delta.x / length, delta.y / length)
        let normal = toUser.map(.init(-tangent.y, tangent.x))
        let extensionAlongLine = cap == .square ? toUser.map(tangent) : .zero
        return .init(halfWidth * (abs(normal.x) + abs(extensionAlongLine.x)),
                     halfWidth * (abs(normal.y) + abs(extensionAlongLine.y)))
    }

    func inheritedTextAttribute<T>(for id: Int, _ attribute: KeyPath<Element, T?>) -> T? {
        let outputID = ObjectIdentifier(output)
        var root = id
        // Instance frames include the <use> hosts in inheritance order.
        for frame in stack.reversed().prefix(while: { $0.outputID == outputID }) {
            root = frame.id
            if let value = document.nodes[root][keyPath: attribute] { return value }
        }
        // An isolated definition keeps the source ancestry above its expansion root.
        var ancestor = document.nodes[root].parent
        while let index = ancestor {
            let node = document.nodes[index]
            if let value = node[keyPath: attribute] { return value }
            ancestor = node.parent
        }
        return nil
    }

    // A referenced guide uses its own geometry and font ancestry, but is
    // projected into the text's coordinate system before distance sampling.
    func textGuideGeometry(_ shape: Shapes, id: Int, world: Affine2D) throws -> ([PathElement2D], Affine2D) {
        let outline = try shapeOutline(shape, id: id, usingSceneAncestry: false)
        let path = outline.path
        guard path.count <= segments else { throw SVGError.limitExceeded }
        let style = shape.style
        let local = try svgElementTransform(style["transform"]?.tokens)
        guard !path.isEmpty, local.a != 1 || local.b != 0 || local.c != 0 || local.d != 1 else {
            return (path, local)
        }
        let box = style["transform-box"]?.tokens.lowercased() ?? "view-box"
        var origin = style["transform-origin"]?.tokens
        let reference: Rect2D
        switch box {
        case "fill-box", "content-box", "stroke-box", "border-box":
            origin = origin ?? "0 0"
            let measure = try PathMeasure(path, tolerance: 0.1)
            let bounds = outline.roundedBox?.bounds ?? measure.bounds
            if box == "stroke-box" || box == "border-box",
               let pen = try originStroke(id, style: style, user: shape.user, usingSceneAncestry: false, bounds: bounds) {
                reference = try clipStrokeBounds(path, shape: shape.node.name, measure: measure,
                    cornerRadii: outline.roundedBox?.radii, stroke: pen, world: Geometry64.compose(world, local),
                    nonScaling: style["vector-effect"]?.tokens == "non-scaling-stroke", needsLocalBox: true).0
            } else {
                reference = bounds
            }
        default:
            reference = Rect2D(origin: .zero, size: shape.user)
        }
        var lengths: ShapeFontLengths?
        let transform = try svgApplyTransformOrigin(local, origin, reference: reference,
            viewport: shape.viewport, verticalInlineAxis: style.verticalViewportInlineAxis) { units, basis in
                try self.shapeLengthContext(shape, id: id, usingSceneAncestry: false,
                                            units: units, basis: basis, lengths: &lengths)
            }
        return (path, transform)
    }

    func shapePath(_ shape: Shapes, id: Int, usingSceneAncestry: Bool) throws -> [PathElement2D] {
        try shapeOutline(shape, id: id, usingSceneAncestry: usingSceneAncestry).path
    }

    private func shapeOutline(_ shape: Shapes, id: Int, usingSceneAncestry: Bool) throws -> Shapes.Outline {
        var lengths: ShapeFontLengths?
        return try shape.outline { units, basis in
            try shapeLengthContext(shape, id: id, usingSceneAncestry: usingSceneAncestry,
                                   units: units, basis: basis, lengths: &lengths)
        }
    }

    private func shapeLengthContext(_ shape: Shapes, id: Int, usingSceneAncestry: Bool,
                                    units: Set<String>, basis: Double,
                                    lengths: inout ShapeFontLengths?) throws -> CSSLengthContext {
        let resolved = try lengths ?? ShapeFontLengths(
            styles: fontStyles(id, style: shape.style, usingSceneAncestry: usingSceneAncestry),
            viewport: shape.viewport, shaper: text as? any SVGTextShaper)
        lengths = resolved
        return try resolved.context(for: units, basis: basis, viewport: shape.viewport,
                                    verticalInlineAxis: shape.style.verticalViewportInlineAxis)
    }

    func fontStyles(_ id: Int, style: CSSComputedStyle, usingSceneAncestry: Bool,
                            inlineStyles: [Int: CSSComputedStyle] = [:]) throws -> [CSSComputedStyle] {
        var frames = usingSceneAncestry
            ? Array(stack.reversed().prefix { $0.outputID == ObjectIdentifier(output) }.reversed()) : []
        if frames.last?.id == id { frames.removeLast() }
        var inherited: [CSSComputedStyle] = []
        var ancestor = document.nodes[frames.first?.id ?? id].parent
        while let current = ancestor {
            inherited.append(try gradients.style(current))
            ancestor = document.nodes[current].parent
        }
        var styles = Array(inherited.reversed()) + frames.map(\.style)
        // Text fragments share the root text frame. Their inline ancestry
        // comes from the instance's computed text styles.
        var inline: [CSSComputedStyle] = []
        var parent = document.nodes[id].parent
        while let node = parent, node != frames.last?.id, let declared = inlineStyles[node] {
            inline.append(declared)
            parent = document.nodes[node].parent
        }
        styles += inline.reversed()
        styles.append(style)
        try gradients.charge(styles.count)
        return styles
    }

    func styleLengthResolver(_ id: Int, style: CSSComputedStyle, user: Size2D, basis: Double? = nil,
                      inlineStyles: [Int: CSSComputedStyle] = [:],
                      usingSceneAncestry: Bool = true) -> (String?, String) throws -> Double {
        var ancestry: [CSSComputedStyle]?
        var measurements: [Int: ShapeFontLengths] = [:]
        // Percentages default to the local diagonal unless a guide supplies its length. CSS viewport
        // units use the initial viewport even inside a nested viewBox.
        let viewport = self.viewport.size
        let vertical = style.verticalViewportInlineAxis
        return { token, property in
            try svgLength(token, basis: basis ?? user.diagonal, viewport: viewport, fallback: property == "stroke-width" ? 1 : 0,
                          verticalInlineAxis: vertical) { units, basis in
                let styles = try ancestry ?? self.fontStyles(id, style: style, usingSceneAncestry: usingSceneAncestry, inlineStyles: inlineStyles)
                ancestry = styles
                // Inherited font units retain the declaring element's metrics.
                var owner = styles.count - 1
                while owner > 0, styles[owner].inheritsProperty(property) { owner -= 1 }
                let lengths = try measurements[owner] ?? ShapeFontLengths(styles: Array(styles[...owner]),
                    viewport: viewport, shaper: self.text as? any SVGTextShaper)
                measurements[owner] = lengths
                return try lengths.context(for: units, basis: basis, viewport: viewport, verticalInlineAxis: vertical)
            }
        }
    }
}

extension Affine2D {
    /**
     * @brief 计算矩形经当前仿射变换映射后的轴对齐最小外接包围盒。
     *
     * @param rect 变换前的输入矩形。
     * @return 变换后四个顶点的最小轴对齐外接矩形。
     * @throws 当外接矩形宽高非有限值时抛出 `SVGError.invalidGeometry`。
     */
    func enclosing(_ rect: Rect2D) throws -> Rect2D {
        let p = rect.origin, q = p + Point2D(rect.size.width, rect.size.height)
        let corners = [p, Point2D(p.x, q.y), q, Point2D(q.x, p.y)].map(map)
        let xs = corners.map(\.x), ys = corners.map(\.y)
        let width = xs.max()! - xs.min()!, height = ys.max()! - ys.min()!
        guard width.isFinite, height.isFinite else { throw SVGError.invalidGeometry }
        return Rect2D(origin: Point2D(xs.min()!, ys.min()!), size: Size2D(width: width, height: height))
    }
}
