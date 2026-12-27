/**
 * @file SystemDrawing.swift
 * @brief 实现基于 Core Graphics 的页面、表格、高亮、注音与公式原生同步绘制逻辑。
 */

import CoreGraphics
import EBookLayout
import SVGHBRenderer
@_spi(Reader) import EBook
import EBookStyles
import Foundation

extension EBookLayout {
    /**
     * @brief 在图形上下文中同步绘制指定索引的完整排版页面。
     *
     * 依次处理纸张背景填充、独立表格页或固定版式页分支；对于流式排版页，
     * 按图层顺序绘制行内表格、浮动插图、高亮与选区、背景插图、文本分栏、跨栏插图、前景插图及注音搜索命中。
     *
     * @param index 目标页面在 `pages` 中的零基索引。
     * @param context 目标 Core Graphics 绘制上下文。
     * @param selection 当前文本选区 UTF-16 范围，默认为 `nil`。
     * @param highlights 需要叠加绘制的高亮集合，默认为空数组。
     * @param rubyMatch 需要高亮标出的注音搜索命中项，默认为 `nil`。
     * @param fillsPaper 是否先使用主题纸张底色填充页面区域，默认为 `true`。
     */
    fileprivate func draw(page index: Int, in context: CGContext, selection: Range<Int>? = nil, highlights: [Highlight] = [],
              rubyMatch: EBookChapter.RubySearchMatch? = nil, fillsPaper: Bool = true, tableViewport: TableViewport?, screen: Bool) {
        guard pages.indices.contains(index) else { return }
        let page = pages[index]
        context.saveGState()
        defer { context.restoreGState() }
        let sheet = CGRect(origin: .zero, size: page.size.cg)
        context.clip(to: sheet)
        if fillsPaper {
            context.setFillColor(EBookTypography.background(configuration.appearance.theme))
            context.fill(sheet)
        }
        if let table = page.table {
            context.clip(to: table.frame.cg)
            let origin = tableViewport?.contentOrigin ?? table.frame.origin
            context.translateBy(x: origin.x, y: origin.y)
            drawTable(onPage: index, in: context, selection: selection, highlights: highlights, rubyMatch: rubyMatch, screen: screen)
            return
        }
        if drawFixedContent(onPage: index, in: SystemCanvas(context)) {
            drawHighlights(page: index, in: context, selection: selection, highlights: highlights)
            drawRubyMatch(rubyMatch, page: index, in: context)
            return
        }
        drawFlowBoxes(onPage: index, in: SystemCanvas(context))
        for table in page.inlineTables {
            context.saveGState()
            context.clip(to: table.frame.cg)
            context.translateBy(x: table.frame.minX, y: table.frame.minY)
            drawTableGrid(table.fragment, in: context)
            context.restoreGState()
        }
        for image in page.floatingImages { drawIllustration(image.reference, in: image.rect, context: SystemCanvas(context)) }
        drawHighlights(page: index, in: context, selection: selection, highlights: highlights)
        drawPageImage(onPage: index, following: false, in: SystemCanvas(context))
        for column in page.columns { drawColumn(column, pageHeight: page.size.height, in: SystemCanvas(context), screen: screen) }
        for image in page.spanningImages { drawIllustration(image.reference, in: image.rect, context: SystemCanvas(context)) }
        drawPageImage(onPage: index, following: true, in: SystemCanvas(context))
        drawRubyMatch(rubyMatch, page: index, in: context)
    }

    /**
     * @brief 在指定页面或表格区域内绘制文本高亮、下划线及当前选区背景。
     *
     * @param index 目标页面索引。
     * @param context 目标 Core Graphics 绘制上下文。
     * @param selection 当前选区 UTF-16 范围；无选区时为 `nil`。
     * @param highlights 待绘制的高亮项列表。
     * @param table 是否针对独立表格坐标系绘制高亮，默认为 `false`。
     */
    private func drawHighlights(page index: Int, in context: CGContext, selection: Range<Int>?, highlights: [Highlight],
                                table: Bool = false) {
        for highlight in highlights {
            let underline = highlight.style == .underline
            context.setFillColor(highlight.ink)
            fillRange(highlight.range, onPage: index, table: table, underline: underline, in: SystemCanvas(context))
        }
        if let selection {
            context.setFillColor(LayoutDecoration.selectionInk)
            fillRange(selection, onPage: index, table: table, underline: false, in: SystemCanvas(context))
        }
    }

    /**
     * @brief 绘制指定页面上的独立表格内容，包含网格、高亮选区、单元格文本与注音搜索命中。
     *
     * @param index 目标页面索引；若该页不存在独立表格则直接返回。
     * @param context 目标 Core Graphics 绘制上下文。
     * @param selection 当前选区 UTF-16 范围。
     * @param highlights 需要叠加的高亮列表。
     * @param rubyMatch 需要标出的注音搜索命中项，默认为 `nil`。
     */
    fileprivate func drawTable(onPage index: Int, in context: CGContext, selection: Range<Int>?, highlights: [Highlight],
                   rubyMatch: EBookChapter.RubySearchMatch? = nil, screen: Bool) {
        guard pages.indices.contains(index), let table = pages[index].table else { return }
        context.saveGState()
        defer { context.restoreGState() }
        drawTableGrid(table.fragment, in: context)
        drawHighlights(page: index, in: context, selection: selection, highlights: highlights, table: true)
        drawTableText(table.fragment, in: SystemCanvas(context), screen: screen)
        drawRubyMatch(rubyMatch, page: index, in: context)
    }

    /**
     * @brief 绘制用于独立预览或弹层展示的表格片段。
     *
     * 会向内微调外框描边边界以避免预览裁切向下取整到设备像素时截断外边框。
     *
     * @param fragment 已完成排版的表格片段。
     * @param context 目标 Core Graphics 绘制上下文。
     */
    @_spi(Reader) public func drawTablePreview(_ fragment: EBookTableLayout.Fragment, in context: CGContext) {
        context.saveGState()
        defer { context.restoreGState() }
        drawTableGrid(fragment, in: context, insetOuterBorder: true)
        SystemCanvas.withSurfaces { drawTableText(fragment, in: SystemCanvas(context)) }
    }

    /**
     * @brief 绘制表格片段的背景色、表头底色以及可见区域内的单元格边框网格。
     *
     * @param fragment 待绘制的表格片段。
     * @param context 目标 Core Graphics 绘制上下文。
     * @param insetOuterBorder 是否将单元格描边与内缩后的外边界求交以防外框被裁切，默认为 `false`。
     */
    private func drawTableGrid(_ fragment: EBookTableLayout.Fragment, in context: CGContext,
                               insetOuterBorder: Bool = false) {
        let visible = context.boundingBoxOfClipPath.insetBy(dx: -1, dy: -1)
        tableGridPaints(fragment, visible: visible.pageRect, insetOuterBorder: insetOuterBorder) { paint in
            switch paint {
            case .fill(let color, let rect):
                context.setFillColor(color)
                context.fill(rect.cg)
            case .stroke(let color, let rect, let width):
                context.setStrokeColor(color)
                context.setLineWidth(width)
                context.stroke(rect.cg)
            }
        }
    }

    /**
     * @brief 在指定页面上绘制注音（Ruby）搜索命中的高亮矩形。
     *
     * @param match 注音搜索命中描述；为 `nil` 时不执行绘制。
     * @param page 目标页面索引。
     * @param context 目标 Core Graphics 绘制上下文。
     */
    private func drawRubyMatch(_ match: EBookChapter.RubySearchMatch?, page: Int, in context: CGContext) {
        guard let match else { return }
        context.setFillColor(CGColor(red: 0.97, green: 0.77, blue: 0.19, alpha: 0.42))
        context.fill(rubySearchRects(for: match, onPage: page).map(\.cg))
    }
}

extension EBookLayout {
    /**
     * @brief 按给定缩放比例在图形上下文中绘制嵌入式数学公式片段。
     *
     * @param item 待绘制的嵌入式公式对象。
     * @param context 目标 Core Graphics 绘制上下文。
     * @param scale 公式绘制缩放比例。
     */
    @_spi(Reader) public func drawFormula(_ item: EmbeddedFormula, in context: CGContext, scale: CGFloat) {
        SystemCanvas.withSurfaces { drawFormulaFragment(item, in: SystemCanvas(context), scale: scale) }
    }
}

@_spi(Reader) extension SystemPageRenderer: EBookNativeDrawing {
    /**
     * @brief 实现 `EBookNativeDrawing` 协议，将借用的原生页面同步绘制到图形上下文。
     *
     * 根据 `page.tableOnly` 决定仅绘制表格内容或执行完整页面绘制。
     *
     * @param page 待绘制的原生页面描述。
     * @param context 目标 Core Graphics 绘制上下文。
     */
    public func draw(_ page: EBookNativePage, in context: CGContext) {
        SystemCanvas.withSurfaces {
            PDFText.withRecording(in: context) {
                EBookSVGReplay.$draw.withValue(EBookSVGReplay.draw ?? { scene, target in
                    guard let canvas = target as? SystemCanvas else { return }
                    try SVGSystemRenderer.draw(scene, in: canvas.raw)
                }) {
                    let screen = page.isScreen || context.width > 0
                    if page.tableOnly {
                        page.layout.drawTable(onPage: page.index, in: context, selection: page.selection,
                                              highlights: page.highlights, rubyMatch: page.rubyMatch, screen: screen)
                    } else {
                        page.layout.draw(page: page.index, in: context, selection: page.selection,
                                         highlights: page.highlights, rubyMatch: page.rubyMatch, fillsPaper: page.fillsPaper,
                                         tableViewport: page.tableViewport, screen: screen)
                    }
                }
            }
        }
    }
}
