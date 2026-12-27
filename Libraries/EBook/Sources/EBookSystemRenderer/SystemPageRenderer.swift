/**
 * @file SystemPageRenderer.swift
 * @brief 定义基于 Core Graphics 的页面快照绘制协议、系统快照载体与系统页面渲染器。
 */

import CoreGraphics
import EBook
import GraphicsCore
import GraphicsCoreCG

/**
 * @brief 将不可变页面快照绘制到 Core Graphics 上下文的协议。
 */
public protocol EBookPageDrawing {
    /**
     * @brief 在指定的图形上下文中重放页面快照。
     *
     * @param snapshot 待绘制的不可变页面快照。
     * @param context 目标 Core Graphics 绘制上下文。
     * @throws 当快照类型不受支持或重放绘制过程失败时抛出错误。
     */
    func draw(_ snapshot: any EBookPageSnapshot, in context: CGContext) throws
}

/**
 * @brief 供系统渲染器重放的不可变页面快照实现。
 *
 * 预记录的绘制命令在页面坐标系下包含纸张背景与覆盖层内容。
 *
 * @warning `replay` 闭包只能捕获不可变资源，绝不可捕获活动中的布局对象或视图上下文。
 */
@_spi(Reader) public struct EBookSystemSnapshot: EBookPageSnapshot {
    /// @brief 生成本快照的原始渲染请求。
    public let request: EBookRenderRequest
    /// @brief 与快照几何一致的页面交互映射。
    public let interaction: any EBookInteractionMap
    /// @brief 从页面逻辑坐标到目标视口逻辑坐标的仿射变换矩阵。
    public let pageToViewport: Affine2D
    /// @brief 在页面坐标系下重放预准备绘制命令的闭包。
    fileprivate let replay: @Sendable (CGContext) throws -> Void

    /**
     * @brief 校验视口变换与增量脏区合法性，并创建系统页面快照。
     *
     * @param request 经过校验的页面渲染请求。
     * @param replay 在页面坐标系中执行实际绘制的可发送闭包。
     * @throws `EBookError.invalidConfiguration` 当视口变换无效或任一脏区矩形包含非有限值、无限区域或负尺寸时抛出。
     */
    public init(request: EBookRenderRequest, replay: @escaping @Sendable (CGContext) throws -> Void) throws {
        self.pageToViewport = try request.viewportTransform()
        for rect in request.options.dirtyRects ?? [] {
            guard rect.size.width >= 0, rect.size.height >= 0,
                  [rect.minX, rect.maxX, rect.minY, rect.maxY].allSatisfy({ $0.isFinite })
            else { throw EBookError.invalidConfiguration }
        }
        self.request = request
        self.interaction = request.page.interaction
        self.replay = replay
    }
}

/**
 * @brief 基于 Core Graphics 的系统页面快照渲染器。
 *
 * 负责建立视口裁切、页面到视口变换、页面裁切区及增量脏区裁切，
 * 随后执行快照中的预准备绘制闭包，并在结束时恢复上下文图形状态与文本矩阵。
 */
public struct SystemPageRenderer: EBookPageDrawing, Sendable {
    /**
     * @brief 创建一个系统页面渲染器实例。
     */
    public init() {}

    /**
     * @brief 将系统页面快照绘制到指定的 Core Graphics 上下文中。
     *
     * 当 `request.options.dirtyRects` 非 `nil` 且过滤空矩形后为空时，直接跳过绘制。
     *
     * @param snapshot 待绘制的页面快照，须为 `EBookSystemSnapshot` 实例。
     * @param context 目标 Core Graphics 绘制上下文。
     * @throws `EBookError.unsupportedFeature` 当传入的快照不是 `EBookSystemSnapshot` 时抛出；或透传快照重放过程中的错误。
     */
    public func draw(_ snapshot: any EBookPageSnapshot, in context: CGContext) throws {
        guard let prepared = snapshot as? EBookSystemSnapshot else { throw EBookError.unsupportedFeature }
        let request = prepared.request
        let dirty = request.options.dirtyRects?.filter { !$0.isEmpty }
        if dirty?.isEmpty == true { return }

        let matrix = context.textMatrix
        context.saveGState()
        defer {
            context.restoreGState()
            context.textMatrix = matrix
        }
        context.clip(to: CGRect(origin: .zero, size: try GraphicsCG.size(request.viewportSize)))
        context.concatenate(try GraphicsCG.transform(prepared.pageToViewport))
        context.clip(to: try GraphicsCG.rect(request.page.bounds.intersection(request.options.viewport.crop)))
        if let dirty { context.clip(to: try dirty.map(GraphicsCG.rect)) }
        try prepared.replay(context)
    }
}
