import GraphicsCore
import Foundation
import EBookLayout

/// One text page, including its already positioned glyphs and active markup.
@_spi(Reader) public struct EBookTextPageSnapshot: Sendable {
    package let surface: EBookArtworkSurface
    package let staticCompanion: Bool
    package let staticPaper: Bool
    package let captureID = UUID()
    package let staticContent: Bool
    public var pageCrop: Rect2D { surface.crop }
    public var pixelsPerPoint: Double { surface.pixelsPerPoint }
    package let writingMode: EBookWritingMode
    public let spineIndex: Int
    public let pageIndex: Int
    public let pageStartCFI: String?
    /// Page-space table clip and fragment origin, before applying the optional page crop.
    public let tableViewport: EBookLayout.TableViewport?
    public let selectionRange: Range<Int>?
    public let selectionCFI: String?
    /// Selection and highlight rectangles are in viewport points. Highlights retain input order.
    public let selectionBoxes: [Rect2D]
    public let highlightBoxes: [[Rect2D]]

    /// Returns nil for content that requires the existing native drawing path.
    public init?(_ page: EBookNativePage, region crop: Rect2D? = nil, pixelsPerPoint: Double = 1) throws {
        try self.init(page, crop: crop, pixelsPerPoint: pixelsPerPoint, pairedChapter: false)
    }

    /// Captures the page at its natural extent along the scroll axis.
    public init?(continuous page: EBookNativePage, pixelsPerPoint: Double = 1) throws {
        guard page.isValid else { throw EBookError.invalidIndex }
        guard !page.tableOnly, page.layout.configuration.appearance.flow == .scrolled else { return nil }
        let crop = page.layout.continuousRegion(onPage: page.index)
        try self.init(page, region: crop, pixelsPerPoint: pixelsPerPoint)
    }

    /// Captures paginated vertical prose and pages with tables or inline artwork.
    public init?(paginatedInline page: EBookNativePage, pixelsPerPoint: Double = 1) throws {
        guard page.isValid else { throw EBookError.invalidIndex }
        guard page.layout.configuration.appearance.flow == .paginated,
              page.layout.writingMode != .horizontal || page.layout.containsTableOrInlineArtwork(onPage: page.index) else { return nil }
        try self.init(page, pixelsPerPoint: pixelsPerPoint)
    }

    package init?(_ page: EBookNativePage, crop: Rect2D?, pixelsPerPoint: Double, pairedChapter: Bool,
          spreadOrigin: Point2D? = nil, leafIndex: Int? = nil) throws {
        try Task.checkCancellation()
        guard page.isValid else { throw EBookError.invalidIndex }
        let layout = page.layout
        let bounds = Rect2D(origin: .zero, size: layout.pages[page.index].artworkSize)
        let artworkBounds: Rect2D
        if page.tableOnly {
            guard let table = layout.pages[page.index].table else { return nil }
            // The native scroll view moves the entire fragment inside its own clip.
            artworkBounds = table.contentBounds
        } else {
            artworkBounds = bounds
        }
        let viewport = try EBookArtworkSurface.Viewport(bounds: artworkBounds, crop: crop, pixelsPerPoint: pixelsPerPoint)
        // Both leaves of a spread are rasterized in the same outer viewport.
        let origin = spreadOrigin ?? viewport.crop.origin
        let pixels = Affine2D(a: pixelsPerPoint, b: 0, c: 0, d: pixelsPerPoint,
                              tx: -origin.x * pixelsPerPoint, ty: -origin.y * pixelsPerPoint)
        let capture: (artwork: EBookPageArtwork, selectedRects: [Rect2D], highlightBoxes: [[Rect2D]])
        do {
            capture = try layout.textArtwork(onPage: page.index, linkState: page.linkState, selection: page.selection,
                                             highlights: page.highlights, rubyMatch: page.rubyMatch,
                                             fillsPaper: page.fillsPaper && !page.tableOnly,
                                             pairedChapter: pairedChapter, tableContent: page.tableOnly ? artworkBounds : nil,
                                             tableViewport: page.tableViewport, screenTransform: pixels, leafIndex: leafIndex)
        } catch is EBookPageArtwork.ArtworkError {
            return nil
        } catch is TextIndexError {
            return nil
        } catch FontError.missingGlyph {
            return nil
        } catch EBookError.missingResource {
            return nil
        }
        try Task.checkCancellation()
        let unmarked = capture.artwork.body != nil && !page.tableOnly && page.selection == nil
            && page.highlights.isEmpty && page.rubyMatch == nil
        staticContent = page.fillsPaper && unmarked
        staticCompanion = !page.fillsPaper && unmarked && page.tableViewport == nil
        staticPaper = staticContent && page.tableViewport == nil
        surface = EBookArtworkSurface(artwork: capture.artwork, viewport: viewport)
        tableViewport = page.tableViewport
        writingMode = layout.writingMode
        spineIndex = layout.chapter.spineIndex
        pageIndex = page.index
        pageStartCFI = layout.logicalRange(onPage: page.index).flatMap {
            layout.chapter.pointSelector(at: $0.lowerBound, affinity: .after)
        }
        // Panning may hide a selection endpoint without changing its chapter or CFI.
        if capture.selectedRects.isEmpty, let range = page.selection,
           layout.pages[page.index].table?.needsScroll == true,
           layout.hasTableSelection(range, onPage: page.index) {
            selectionRange = range
        } else {
            selectionRange = capture.selectedRects.isEmpty ? nil : page.selection
        }
        selectionCFI = selectionRange.flatMap(layout.chapter.selector)
        selectionBoxes = viewport.localRects(capture.selectedRects)
        highlightBoxes = capture.highlightBoxes.map(viewport.localRects)
    }
}

/// Immutable display list for a magnified formula or a visible slice of a table.
@_spi(Reader) public struct EBookDetailSnapshot: Sendable {
    package let surface: EBookArtworkSurface

    public init(layout: EBookLayout, table: EBookTableLayout.Fragment, crop: Rect2D, pixelsPerPoint scale: Double) throws {
        let bounds = Rect2D(x: 0, y: 0, width: table.width, height: table.height)
        let viewport = try EBookArtworkSurface.Viewport(bounds: bounds, crop: crop, pixelsPerPoint: scale)
        let pixels = Affine2D(a: scale, b: 0, c: 0, d: scale,
                              tx: -viewport.crop.minX * scale, ty: -viewport.crop.minY * scale)
        let artwork = try layout.tableArtwork(table, crop: viewport.crop, pixels: pixels)
        surface = EBookArtworkSurface(artwork: artwork, viewport: viewport)
    }

    public init(layout: EBookLayout, formula: EBookLayout.EmbeddedFormula, pixelsPerPoint: Double) throws {
        let bounds = Rect2D(origin: .zero, size: formula.size)
        let viewport = try EBookArtworkSurface.Viewport(bounds: bounds, crop: nil, pixelsPerPoint: pixelsPerPoint)
        surface = try EBookArtworkSurface(artwork: layout.formulaArtwork(formula), viewport: viewport)
    }
}
