/**
 * @file DisplayRenderer.swift
 * @brief 定义用于同步原生视图绘制的页面画布描述符与显示渲染器。
 */

import CoreGraphics
#if EBOOK_HB_ONLY
@_spi(Reader) import EBookHB
#else
@_spi(Reader) import EBook
#endif

/**
 * @brief 描述单页在目标图形上下文中的同步绘制位置与裁切区域。
 *
 * 将借用的原生页面 `EBookNativePage` 与其在目标上下文中的平移原点及可选裁切矩形封装在一起，
 * 供 `EBookDisplayRenderer` 执行同步绘制。
 */
@_spi(Reader) public struct EBookRenderSheet {
    /// @brief 待绘制的原生页面描述。
    public let page: EBookNativePage
    /// @brief 页面在目标图形上下文中的绘制原点偏移。
    public let origin: CGPoint
    /// @brief 页面局部坐标系下的可选裁切矩形；为 `nil` 时不额外施加裁切。
    public let clip: CGRect?

    /**
     * @brief 创建一个同步绘制页面描述符。
     *
     * @param page 待绘制的原生页面描述。
     * @param origin 页面在目标上下文中的绘制原点，默认为 `.zero`。
     * @param clip 页面局部坐标系下的可选裁切矩形，默认为 `nil`。
     */
    public init(page: EBookNativePage, origin: CGPoint = .zero, clip: CGRect? = nil) {
        self.page = page
        self.origin = origin
        self.clip = clip
    }

    /**
     * @brief 校验当前页面描述符是否满足绘制前置条件。
     *
     * 要求底层页面有效、绘制原点坐标均为有限值，且若提供了 `clip`，
     * 该裁切矩形必须非空、非无限且四条边界均为有限值。
     */
    fileprivate var isValid: Bool {
        guard page.isValid, origin.x.isFinite, origin.y.isFinite else { return false }
        guard let clip else { return true }
        return !clip.isEmpty && !clip.isInfinite &&
            [clip.minX, clip.minY, clip.maxX, clip.maxY].allSatisfy { $0.isFinite }
    }
}

/**
 * @brief 面向借用视图图形上下文的同步显示渲染器。
 *
 * 作为异步渲染协调器 `EBookRenderCoordinator` 的同步对应实现，
 * 直接在调用方持有的 `CGContext` 上按页面描述符执行原生同步绘制，并在绘制前后保护图形状态与文本矩阵。
 */
@_spi(Reader) public struct EBookDisplayRenderer: Sendable {
    /// @brief 底层原生同步页面绘制后端。
    private let system: any EBookNativeDrawing

    /**
     * @brief 使用指定的原生同步绘制后端初始化显示渲染器。
     *
     * @param system 负责实际页面内容绘制的原生绘制后端。
     */
    public init(system: any EBookNativeDrawing) { self.system = system }

    /**
     * @brief 将单个页面描述符同步绘制到指定的图形上下文中。
     *
     * @param sheet 待绘制的页面描述符。
     * @param context 调用方持有的 Core Graphics 绘制上下文。
     * @return 若 `sheet` 合法且已完成绘制则返回 `true`；否则不执行绘制并返回 `false`。
     */
    @discardableResult
    public func draw(_ sheet: EBookRenderSheet, in context: CGContext) -> Bool {
        guard sheet.isValid else { return false }
        paint(sheet, in: context)
        return true
    }

    /**
     * @brief 将一组页面描述符按顺序同步绘制到指定的图形上下文中。
     *
     * 采用全有或全无校验策略：仅当数组非空且所有描述符均合法时才依次执行绘制。
     *
     * @param sheets 待绘制的页面描述符数组。
     * @param context 调用方持有的 Core Graphics 绘制上下文。
     * @return 若所有描述符均合法并完成绘制则返回 `true`；若数组为空或存在非法项则返回 `false`。
     */
    @discardableResult
    public func draw(_ sheets: [EBookRenderSheet], in context: CGContext) -> Bool {
        guard !sheets.isEmpty, sheets.allSatisfy(\.isValid) else { return false }
        if sheets.count == 2, let spreadDrawing = system as? any EBookNativeSpreadDrawing {
            let first = sheets[0], second = sheets[1]
            let transform = context.ctm
            if first.origin == second.origin, first.clip == nil, let clip = second.clip,
               first.page.layout.pages[first.page.index].continuation?.frame == clip,
               transform.b == 0, transform.c == 0, transform.a > 0, transform.a == abs(transform.d) {
                do {
                    if let spread = try EBookTextSpreadSnapshot(leading: first.page, following: second.page,
                                                               pixelsPerPoint: transform.a) {
                        try spreadDrawing.draw(spread, at: first.origin, in: context)
                        return true
                    }
                } catch is CancellationError {
                    return false
                } catch {
                    // A failed private surface has painted nothing into the caller's context.
                }
            }
        }
        for sheet in sheets { paint(sheet, in: context) }
        return true
    }

    /**
     * @brief 在受保护的图形状态下对单个已校验页面执行平移、裁切与底层绘制。
     *
     * 绘制完成后恢复 `CGContext` 的图形状态及 `textMatrix`，避免污染后续绘制。
     *
     * @param sheet 已通过合法性检查的页面描述符。
     * @param context 目标 Core Graphics 绘制上下文。
     */
    private func paint(_ sheet: EBookRenderSheet, in context: CGContext) {
        let matrix = context.textMatrix
        context.saveGState()
        context.translateBy(x: sheet.origin.x, y: sheet.origin.y)
        if let clip = sheet.clip { context.clip(to: clip) }
        var page = sheet.page
        page.isScreen = true
        system.draw(page, in: context)
        context.restoreGState()
        context.textMatrix = matrix
    }
}
