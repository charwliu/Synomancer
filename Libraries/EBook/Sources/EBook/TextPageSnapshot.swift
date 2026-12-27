import CoreGraphics
import Foundation
#if EBOOK_HB_ONLY
import EBookLayoutHB
#else
import EBookLayout
#endif
import enum GraphicsCore.FontError
import enum GraphicsCore.TextIndexError

/// One text page, including its already positioned glyphs and active markup.
@_spi(Reader) public struct EBookTextPageSnapshot: Sendable {
    package let surface: EBookArtworkSurface
    package let staticPaper: Bool
    package let captureID = UUID()
    package let staticContent: Bool
    public var crop: CGRect { surface.crop }
    public var pixelsPerPoint: CGFloat { surface.pixelsPerPoint }
    package let writingMode: EBookWritingMode
    public let spineIndex: Int
    public let pageIndex: Int
    public let pageStartCFI: String?
    /// Page-space table clip and fragment origin, before applying the optional page crop.
    public let tableViewport: EBookLayout.TableViewport?
    public let selectionRange: Range<Int>?
    public let selectionCFI: String?
    /// Selection and highlight rectangles are in viewport points. Highlights retain input order.
    public let selectionRects: [CGRect]
    public let highlightRects: [[CGRect]]

    /// Returns nil for content that requires the existing native drawing path.
    public init?(_ page: EBookNativePage, crop: CGRect? = nil, pixelsPerPoint: CGFloat = 1) throws {
        try self.init(page, crop: crop, pixelsPerPoint: pixelsPerPoint, pairedChapter: false)
    }

    /// Captures the page at its natural extent along the scroll axis.
    public init?(continuous page: EBookNativePage, pixelsPerPoint: CGFloat = 1) throws {
        guard page.isValid else { throw EBookError.invalidIndex }
        guard !page.tableOnly, page.layout.configuration.appearance.flow == .scrolled else { return nil }
        let crop = page.layout.continuousFrame(onPage: page.index, mode: page.layout.writingMode)
        try self.init(page, crop: crop, pixelsPerPoint: pixelsPerPoint)
    }

    /// Captures paginated vertical prose and pages with tables or inline artwork.
    public init?(paginatedInline page: EBookNativePage, pixelsPerPoint: CGFloat = 1) throws {
        guard page.isValid else { throw EBookError.invalidIndex }
        guard page.layout.configuration.appearance.flow == .paginated,
              page.layout.writingMode != .horizontal || page.layout.containsTableOrInlineArtwork(onPage: page.index) else { return nil }
        try self.init(page, pixelsPerPoint: pixelsPerPoint)
    }

    init?(_ page: EBookNativePage, crop: CGRect?, pixelsPerPoint: CGFloat, pairedChapter: Bool,
          spreadOrigin: CGPoint? = nil) throws {
        try Task.checkCancellation()
        guard page.isValid else { throw EBookError.invalidIndex }
        let layout = page.layout
        let bounds = CGRect(origin: .zero, size: layout.pages[page.index].size)
        let artworkBounds: CGRect
        if page.tableOnly {
            guard let table = layout.pages[page.index].table else { return nil }
            // The native scroll view moves the entire fragment inside its own clip.
            artworkBounds = CGRect(origin: table.frame.origin, size: CGSize(width: table.fragment.width,
                                                                           height: table.fragment.height))
        } else {
            artworkBounds = bounds
        }
        let viewport = try EBookArtworkSurface.Viewport(bounds: artworkBounds, crop: crop, pixelsPerPoint: pixelsPerPoint)
        // Both leaves of a spread are rasterized in the same outer viewport.
        let origin = spreadOrigin ?? viewport.crop.origin
        let pixels = CGAffineTransform(scaleX: pixelsPerPoint, y: pixelsPerPoint)
            .translatedBy(x: -origin.x, y: -origin.y)
        let capture: (artwork: EBookPageArtwork, selectedRects: [CGRect], highlightRects: [[CGRect]])
        do {
            capture = try layout.textArtwork(onPage: page.index, selection: page.selection,
                                             highlights: page.highlights, rubyMatch: page.rubyMatch,
                                             fillsPaper: page.fillsPaper && !page.tableOnly,
                                             pairedChapter: pairedChapter, tableContent: page.tableOnly ? artworkBounds : nil,
                                             tableViewport: page.tableViewport, screenTransform: pixels)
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
        staticContent = page.fillsPaper && !page.tableOnly && page.selection == nil
            && page.highlights.isEmpty && page.rubyMatch == nil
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
           !layout.tableSelectionRects(for: range, onPage: page.index).isEmpty {
            selectionRange = range
        } else {
            selectionRange = capture.selectedRects.isEmpty ? nil : page.selection
        }
        selectionCFI = selectionRange.flatMap(layout.chapter.selector)
        selectionRects = viewport.localRects(capture.selectedRects)
        highlightRects = capture.highlightRects.map(viewport.localRects)
    }
}
