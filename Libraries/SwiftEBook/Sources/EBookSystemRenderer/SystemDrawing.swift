import CoreGraphics
import EBookLayout
import EBookStyles
import Foundation
@_spi(Reader) import SwiftEBook

extension EBookLayout {
    fileprivate func draw(page index: Int, in context: CGContext, selection: Range<Int>? = nil, highlights: [Highlight] = [],
              rubyMatch: EBookChapter.RubySearchMatch? = nil, fillsPaper: Bool = true) {
        guard pages.indices.contains(index) else { return }
        let page = pages[index]
        context.saveGState()
        defer { context.restoreGState() }
        let sheet = CGRect(origin: .zero, size: page.size)
        context.clip(to: sheet)
        if fillsPaper {
            context.setFillColor(EBookTypography.background(configuration.appearance.theme))
            context.fill(sheet)
        }
        if let table = page.table {
            context.clip(to: table.frame)
            context.translateBy(x: table.frame.minX, y: table.frame.minY)
            drawTable(onPage: index, in: context, selection: selection, highlights: highlights, rubyMatch: rubyMatch)
            return
        }
        if drawFixedContent(onPage: index, in: context) {
            drawHighlights(page: index, in: context, selection: selection, highlights: highlights)
            drawRubyMatch(rubyMatch, page: index, in: context)
            return
        }
        for table in page.inlineTables {
            context.saveGState()
            context.clip(to: table.frame)
            context.translateBy(x: table.frame.minX, y: table.frame.minY)
            drawTableGrid(table.fragment, in: context)
            context.restoreGState()
        }
        for image in page.floatingImages { drawIllustration(image.reference, in: image.rect, context: context) }
        drawHighlights(page: index, in: context, selection: selection, highlights: highlights)
        drawPageImage(onPage: index, following: false, in: context)
        for column in page.columns { drawColumn(column, pageHeight: page.size.height, in: context) }
        for image in page.spanningImages { drawIllustration(image.reference, in: image.rect, context: context) }
        drawPageImage(onPage: index, following: true, in: context)
        drawRubyMatch(rubyMatch, page: index, in: context)
    }

    private func drawHighlights(page index: Int, in context: CGContext, selection: Range<Int>?, highlights: [Highlight],
                                table: Bool = false) {
        for highlight in highlights {
            let underline = highlight.style == .underline
            context.setFillColor(underline ? LayoutDecoration.underlineInk : highlight.color.epubColor(alpha: 0.40))
            fillRange(highlight.range, onPage: index, table: table, underline: underline, in: context)
        }
        if let selection {
            context.setFillColor(CGColor(red: 0.97, green: 0.77, blue: 0.19, alpha: 0.42))
            fillRange(selection, onPage: index, table: table, underline: false, in: context)
        }
    }

    fileprivate func drawTable(onPage index: Int, in context: CGContext, selection: Range<Int>?, highlights: [Highlight],
                   rubyMatch: EBookChapter.RubySearchMatch? = nil) {
        guard pages.indices.contains(index), let table = pages[index].table else { return }
        context.saveGState()
        defer { context.restoreGState() }
        drawTableGrid(table.fragment, in: context)
        drawHighlights(page: index, in: context, selection: selection, highlights: highlights, table: true)
        drawTableText(table.fragment, in: context)
        drawRubyMatch(rubyMatch, page: index, in: context)
    }

    @_spi(Reader) public func drawTablePreview(_ fragment: EBookTableLayout.Fragment, in context: CGContext) {
        context.saveGState()
        defer { context.restoreGState() }
        drawTableGrid(fragment, in: context, insetOuterBorder: true)
        drawTableText(fragment, in: context)
    }

    private func drawTableGrid(_ fragment: EBookTableLayout.Fragment, in context: CGContext,
                               insetOuterBorder: Bool = false) {
        let dark = configuration.appearance.theme == .dark
        let bounds = CGRect(x: 0, y: 0, width: fragment.width, height: fragment.height)
        let lineWidth: CGFloat = 0.65
        // Leave room for the outer stroke when the preview clip rounds down to a device pixel.
        let strokeBounds = bounds.insetBy(dx: lineWidth, dy: lineWidth)
        context.setFillColor(EBookTypography.background(configuration.appearance.theme))
        context.fill(bounds)
        let visible = context.boundingBoxOfClipPath.insetBy(dx: -1, dy: -1)
        for cell in fragment.cells where !cell.caption && cell.rect.intersects(visible) {
            if cell.header {
                context.setFillColor(CGColor(gray: dark ? 0.19 : 0.86, alpha: 0.48))
                context.fill(cell.rect)
            }
            context.setStrokeColor(CGColor(gray: dark ? 0.7 : 0.2, alpha: 0.45))
            context.setLineWidth(lineWidth)
            context.stroke(insetOuterBorder ? cell.rect.intersection(strokeBounds) : cell.rect)
        }
    }

    private func drawRubyMatch(_ match: EBookChapter.RubySearchMatch?, page: Int, in context: CGContext) {
        guard let match else { return }
        context.setFillColor(CGColor(red: 0.97, green: 0.77, blue: 0.19, alpha: 0.42))
        context.fill(rubySearchRects(for: match, onPage: page))
    }
}

extension EBookLayout {
    @_spi(Reader) public func drawFormula(_ item: EmbeddedFormula, in context: CGContext, scale: CGFloat) {
        drawFormulaFragment(item, in: context, scale: scale)
    }
}

@_spi(Reader) extension SystemPageRenderer: EBookNativeDrawing {
    public func draw(_ page: EBookNativePage, in context: CGContext) {
        if page.tableOnly {
            page.layout.drawTable(onPage: page.index, in: context, selection: page.selection,
                                  highlights: page.highlights, rubyMatch: page.rubyMatch)
        } else {
            page.layout.draw(page: page.index, in: context, selection: page.selection,
                             highlights: page.highlights, rubyMatch: page.rubyMatch, fillsPaper: page.fillsPaper)
        }
    }
}
