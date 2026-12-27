/**
 * @file NativeDrawing.swift
 * @brief 定义原生同步页面绘制的数据载体与绘制协议。
 */

import CoreGraphics
#if EBOOK_HB_ONLY
import EBookLayoutHB
#else
import EBookLayout
#endif
import EBookStyles

/**
 * @brief 供原生同步绘制使用的单页上下文描述。
 *
 * 封装了排版结果、目标页索引以及当前需要叠加的选区、高亮和注音搜索命中信息，
 * 由系统绘制后端直接消费，避免生成多余的中间位图。
 *
 * @warning 该值在排版对象所属的执行器上借用，绝不可跨越异步边界传递。
 */
@_spi(Reader) public struct EBookNativePage {
    /// @brief 当前页面所属的排版布局结果。
    public let layout: EBookLayout
    /// @brief 目标页面在 `layout.pages` 中的零基索引。
    public let index: Int
    /// @brief 当前需要高亮显示的文本选区 UTF-16 范围；无选区时为 `nil`。
    public let selection: Range<Int>?
    /// @brief 当前页面需要绘制的持久或临时文本高亮列表。
    public let highlights: [EBookLayout.Highlight]
    /// @brief 当前页面需要标出的注音（Ruby）搜索命中项；无命中时为 `nil`。
    public let rubyMatch: EBookChapter.RubySearchMatch?
    /// @brief 是否在绘制页面内容前使用主题纸张背景色填充整页区域。
    public let fillsPaper: Bool
    /// @brief 是否仅绘制该页的独立表格内容，跳过普通正文与纸张绘制路径。
    public let tableOnly: Bool
    /// Full pages capture the scroll clip. Native scroll views move their unclipped backing themselves.
    public let tableViewport: EBookLayout.TableViewport?
    // Display contexts need not expose bitmap dimensions (e.g. window backing stores).
    package var isScreen = false

    /**
     * @brief 创建一个原生页面绘制描述实例。
     *
     * @param layout 页面所属的排版布局结果。
     * @param index 目标页面在 `layout.pages` 中的索引。
     * @param selection 当前文本选区范围，默认为 `nil`。
     * @param highlights 需要叠加绘制的高亮集合，默认为空数组。
     * @param rubyMatch 需要叠加绘制的注音搜索命中项，默认为 `nil`。
     * @param fillsPaper 是否填充纸张底色，默认为 `true`。
     * @param tableOnly 是否仅绘制表格内容，默认为 `false`。
     * @param tableOffset 独立表格的滚动偏移（点）。绘制完整表格内容时忽略。
     */
    public init(layout: EBookLayout, index: Int, selection: Range<Int>? = nil,
                highlights: [EBookLayout.Highlight] = [], rubyMatch: EBookChapter.RubySearchMatch? = nil,
                fillsPaper: Bool = true, tableOnly: Bool = false, tableOffset: CGFloat = 0) {
        self.layout = layout
        self.index = index
        self.selection = selection
        self.highlights = highlights
        self.rubyMatch = rubyMatch
        self.fillsPaper = fillsPaper
        self.tableOnly = tableOnly
        tableViewport = !tableOnly && layout.pages.indices.contains(index)
            ? layout.pages[index].table?.viewport(at: tableOffset) : nil
    }

    /**
     * @brief 指示当前页面描述是否可用于绘制。
     *
     * 当 `index` 落在 `layout.pages` 合法范围内，且若指定了 `tableOnly`
     * 则对应页面确实包含表格数据时返回 `true`。
     */
    public var isValid: Bool {
        layout.pages.indices.contains(index) && (!tableOnly || layout.pages[index].table != nil)
    }
}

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
