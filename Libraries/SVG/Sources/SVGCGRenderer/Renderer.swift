/**
 * @file Renderer.swift
 * @brief 定义基于 CoreGraphics 的 SVG 场景渲染入口与渲染指令预编译规划器。
 */

import CoreGraphics
import GraphicsCore
import GraphicsCoreCG
@_spi(MVG) import SVG

/**
 * @brief 基于 CoreGraphics 的系统级 SVG 场景渲染器命名空间。
 */
public enum SVGCGRenderer {
    /**
     * @brief 将已构建的 `SVGScene` 渲染到宿主提供的 CoreGraphics 上下文中。
     *
     * @param scene 待渲染的 SVG 场景对象。
     * @param context 宿主提供的左上角原点、y 轴向下的目标 `CGContext`。
     * @throws 当几何无效、资源解码或预算超限、指令流不合法或任务取消时抛出相应错误。
     * @note 所有可能失败的规划、解码与离屏合成都会在修改 `context` 状态之前完成，并在返回前恢复图形状态与原路径。
     */
    public static func draw(_ scene: SVGScene, in context: CGContext) throws {
        let bounds = try GraphicsCG.rect(scene.bounds)
        let plan = try Planner(scene).preparePage(bounds, device: context.ctm)
        try Task.checkCancellation()
        let savedPath = context.path
        context.saveGState()
        defer {
            context.restoreGState()
            context.beginPath()
            if let savedPath { context.addPath(savedPath) }
        }
        context.beginPath()
        context.clip(to: bounds)
        try plan(context)
    }
}

/// @brief 无错误抛出的延迟绘制闭包，用于在准备阶段完成后向目标 `CGContext` 回放绘图操作。
typealias Drawing = (CGContext) -> Void
typealias CompositeDrawing = (CGContext) throws -> Void

/**
 * @brief 负责将 `SVGScene` 中的指令流预先解析、光栅化并编译为无失败绘制闭包的渲染规划器。
 */
final class Planner {
    /// @brief 当前正在规划渲染的目标 SVG 场景。
    let scene: SVGScene
    /// @brief 剩余可用的离屏位图表面字节预算。
    var remaining: Int
    /// @brief 剩余允许展开的渐变色标总数预算，用于防止扩散渐变耗尽内存。
    var remainingStops = 500_000
    // Bound the additional Core Graphics calls for subpixel pattern placement.
    var remainingPatternBlits = 100_000
    private var remainingPatternGeometry = 100_000
    /// @brief 按 `ImageID` 缓存已光栅化的 `CGImage` 实例，避免同一图像重复构造。
    private var images: [ImageID: CGImage] = [:]

    /**
     * @brief 使用指定 SVG 场景初始化渲染规划器，并初始化离屏表面字节预算。
     *
     * @param scene 待规划的 SVG 场景。
     */
    init(_ scene: SVGScene) {
        self.scene = scene
        remaining = scene.surfaceLimit
    }

    /**
     * @brief 解析并规划场景定义表中的可复用实例（如裁剪路径、遮罩或图案内容）。
     *
     * @param id 场景 `definitions` 中的实例标识。
     * @param device 当前从局部空间到设备空间的仿射变换。
     * @param viewport 当前从局部空间到视口空间的仿射变换。
     * @param depth 当前递归渲染深度（内部调用时递增 1）。
     * @return 对应定义内容的 `Drawing` 绘制闭包。
     * @throws 当实例定义不存在、递归深度超限或内部指令规划失败时抛出相应错误。
     */
    func definition(_ id: SVGInstance, device: CGAffineTransform, viewport: CGAffineTransform,
                    depth: Int) throws -> CompositeDrawing {
        guard let commands = scene.definitions[id] else { throw SVGError.invalidDocument }
        var index = 0
        return try stream(commands, index: &index, device: device, viewport: viewport, depth: depth + 1,
                          grouped: false).draw
    }

    /**
     * @brief 规划 SVG 页面。若根合成域需要读取背景，则在回放前将其绘制到受预算限制的离屏表面。
     */
    func preparePage(_ bounds: CGRect, device: CGAffineTransform) throws -> CompositeDrawing {
        var index = 0
        let plan = try stream(scene.commands, index: &index, device: device, viewport: .identity, depth: 0, grouped: false)
        guard plan.readsBackdrop else { return plan.draw }
        let pixels = bounds.applying(device).integral
        let layer = try deviceSurface(pixels, transform: device)
        try plan.draw(layer)
        guard let image = layer.makeImage() else { throw SVGError.limitExceeded }
        return { context in
            context.concatenate(device.inverted())
            context.draw(image, in: pixels)
        }
    }

    /**
     * @brief 按顺序消费指令流直至序列结束或遇到配对的 `.endGroup` 指令，并构建嵌套绘制闭包。
     *
     * @param commands SVG 指令数组。
     * @param index 当前指令读取游标，返回时推进至已消费指令之后的位置。
     * @param device 进入当前作用域时的局部到设备空间仿射变换。
     * @param viewport 进入当前作用域时的局部到视口空间仿射变换。
     * @param depth 当前递归嵌套深度。
     * @param grouped 为 `true` 时表示处于 `beginGroup` 内部，须以 `.endGroup` 闭合；否则须完整消费至指令末尾。
     * @return 依次应用局部变换并执行各子绘制操作的 `Drawing` 闭包。
     * @throws 当递归深度超过 128、变换栈或分组不匹配、资源无效或任务被取消时抛出相应错误。
     */
    private func stream(_ commands: [SVGCommand], index: inout Int, device: CGAffineTransform,
                        viewport: CGAffineTransform, depth: Int,
                        grouped: Bool) throws -> (draw: CompositeDrawing, readsBackdrop: Bool) {
        guard depth <= 128 else { throw SVGError.limitExceeded }
        var transform = CGAffineTransform.identity
        var stack: [CGAffineTransform] = []
        var operations: [CompositeDrawing] = []
        var readsBackdrop = false
        var ended = false
        loop: while index < commands.count {
            try Task.checkCancellation()
            let command = commands[index]
            index += 1
            let local = transform
            let scale = local.concatenating(device)
            let world = local.concatenating(viewport)
            let draw: CompositeDrawing
            switch command {
            case .push(_, let t):
                stack.append(local)
                transform = try GraphicsCG.transform(t).concatenating(local)
                continue
            case .pop:
                guard let parent = stack.popLast() else { throw SVGError.invalidDocument }
                transform = parent
                continue
            case .beginGroup(let group):
                let children = try stream(commands, index: &index, device: scale, viewport: world, depth: depth + 1, grouped: true)
                draw = try composite(group, children.draw, device: scale, viewport: world, depth: depth)
                readsBackdrop = readsBackdrop || group.blend == .colorDodge
            case .endGroup:
                guard grouped else { throw SVGError.invalidDocument }
                ended = true
                break loop
            case .image(let id, let frame):
                let item = try scene.resources.image(id)
                if images[id] == nil {
                    images[id] = try raster(item.bytes, item.width, item.height, item.rowBytes)
                }
                guard let image = images[id] else { throw SVGError.invalidDocument }
                let rect = try GraphicsCG.rect(frame)
                let nearest = scene.nearestImages.contains(id)
                draw = { ctx in
                    if try self.drawResampledImage(item, in: rect, nearest: nearest, to: ctx) { return }
                    if nearest { ctx.saveGState(); ctx.interpolationQuality = .none }
                    blit(image, in: rect, to: ctx)
                    if nearest { ctx.restoreGState() }
                }
            case .path(let path, let paint, let fixed):
                draw = try painted(systemPath(path), paint, device: scale, fixed: fixed ? world : nil)
            case .glyphs(let layout, let paint):
                draw = try glyphs(layout.text, paint, device: scale)
            case .pattern(let elements, let rule, let id, let tile, let placement):
                if let fills = try scene.rectangularPattern(elements, content: id, tile: tile,
                                                            toUser: placement, budget: &remainingPatternGeometry) {
                    let ink = try fills.map { path, paint in
                        try painted(GraphicsCG.path(path), paint, device: scale)
                    }
                    draw = { ctx in for fill in ink { fill(ctx) } }
                    break
                }
                let path = try systemPath(elements)
                let mapping = try GraphicsCG.transform(placement)
                if let grid = try scene.boundaryGrid(elements, content: id, tile: tile, mapping: placement,
                                                     limit: .max, budget: &remainingPatternGeometry) {
                    let ink = try painted(GraphicsCG.path(grid.path), grid.paint,
                                          device: mapping.concatenating(scale))
                    draw = { ctx in
                        ctx.addPath(path)
                        ctx.clip(using: rule == .evenOdd ? .evenOdd : .winding)
                        ctx.concatenate(mapping)
                        ink(ctx)
                    }
                    break
                }
                let tileDevice = mapping.concatenating(scale)
                let content = try definition(id, device: tileDevice, viewport: mapping.concatenating(world), depth: depth)
                let rect = try GraphicsCG.rect(tile)
                let surface = try surface(rect, tileDevice)
                try content(surface)
                guard let image = surface.makeImage() else { throw SVGError.limitExceeded }
                draw = { ctx in
                    ctx.addPath(path)
                    ctx.clip(using: rule == .evenOdd ? .evenOdd : .winding)
                    ctx.concatenate(mapping)
                    try self.tilePattern(image, cell: rect, in: ctx)
                }
            }
            operations.append { ctx in
                ctx.saveGState()
                defer { ctx.restoreGState() }
                ctx.concatenate(local)
                try draw(ctx)
            }
        }
        guard stack.isEmpty, ended == grouped else { throw SVGError.invalidDocument }
        return ({ ctx in for op in operations { try op(ctx) } }, readsBackdrop)
    }

    /**
     * @brief 将已排版文本绘制对象规划为矢量轮廓批次绘制与彩色位图字形绘制的组合闭包。
     *
     * @param text 包含字形运行、位置变换与字体提取接口的文本绘制对象。
     * @param paint 应用于矢量字形轮廓的填充与描边样式。
     * @param device 当前从用户空间到设备空间的仿射变换。
     * @return 按序绘制矢量字形与位图字形的 `Drawing` 闭包。
     * @throws 当提取字形轮廓或位图失败、遇到不支持的非预乘位图字形格式或任务被取消时抛出相应错误。
     */
    private func glyphs(_ text: TextBlob, _ paint: Paint, device: CGAffineTransform) throws -> Drawing {
        var ops: [Drawing] = []
        var path = CGMutablePath()
        func flush() throws {
            guard !path.isEmpty else { return }
            ops.append(try painted(path, paint, device: device))
            path = CGMutablePath()
        }
        for run in text.runs {
            for glyph in run.glyphs {
                try Task.checkCancellation()
                let t = try CGAffineTransform(scaleX: run.fontSize, y: run.fontSize)
                    .concatenating(glyph.transform.map(GraphicsCG.transform) ?? CGAffineTransform.identity)
                    .concatenating(CGAffineTransform(translationX: glyph.position.x, y: glyph.position.y))
                    .concatenating(GraphicsCG.transform(run.runToUser))
                if let outline = try text.fonts.outline(glyph.id, in: run.font) {
                    path.addPath(try GraphicsCG.path(outline), transform: t)
                } else {
                    try flush()
                    let pixels = try text.fonts.bitmap(glyph.id, in: run.font, pixelsPerEm: min(128, run.fontSize))
                    guard pixels.format == .premultipliedSRGBA8 else { throw SVGError.unsupported("alpha glyph") }
                    let image = try raster(pixels.bytes, pixels.width, pixels.height, pixels.width * 4)
                    let frame = try GraphicsCG.rect(pixels.emBounds)
                    ops.append { ctx in
                        ctx.saveGState()
                        ctx.concatenate(t)
                        blit(image, in: frame, to: ctx)
                        ctx.restoreGState()
                    }
                }
            }
        }
        try flush()
        return { ctx in for op in ops { op(ctx) } }
    }
}

private func systemPath(_ path: [PathElement2D]) throws -> CGPath {
    var elements: [PathElement2D] = []
    var subpathStart: Point2D?
    for element in path {
        switch element {
        case .move(let point):
            if case .move? = elements.last { elements.removeLast() }
            subpathStart = point
        case .close:
            if case .close? = elements.last { continue }
        case .line, .quad, .cubic:
            // Quartz fill needs an explicit subpath start after a close.
            if case .close? = elements.last, let subpathStart {
                elements.append(.move(subpathStart))
            }
        }
        elements.append(element)
    }
    return try GraphicsCG.path(elements)
}
