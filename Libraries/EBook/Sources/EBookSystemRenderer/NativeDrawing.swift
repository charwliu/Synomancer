import CoreGraphics
@_spi(Reader) import EBook

/**
 * @brief 同步原生页面绘制协议。
 *
 * 由具体系统渲染器实现，负责在调用方持有的 `CGContext` 上直接绘制借用的原生页面。
 */
@_spi(Reader) public protocol EBookNativeDrawing: Sendable {
    /**
     * @brief 将指定的原生页面同步绘制到图形上下文中。
     *
     * @param page 待绘制的原生页面描述。
     * @param context 调用方持有的 Core Graphics 绘制上下文。
     */
    func draw(_ page: EBookNativePage, in context: CGContext)
}

/// A system renderer that can paint a complete spread into a caller-owned context.
@_spi(Reader) public protocol EBookNativeSpreadDrawing: EBookNativeDrawing {
    func draw(_ spread: EBookTextSpreadSnapshot, at origin: CGPoint, in context: CGContext) throws
}
