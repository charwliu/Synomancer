import PDFCore
import PDFRenderer
#if os(macOS)
import AppKit
public typealias PDFPlatformView = NSView
public typealias PDFEdgeInsets = NSEdgeInsets
#else
import UIKit
public typealias PDFPlatformView = UIView
public typealias PDFEdgeInsets = UIEdgeInsets
#endif

public enum PDFDisplayDirection: Int, Sendable { case vertical, horizontal }

extension Notification.Name {
    public static let PDFViewDocumentChanged = Self("PDFViewChangedDocument")
    public static let PDFViewPageChanged = Self("PDFViewChangedPage")
    public static let PDFViewVisiblePagesChanged = Self("PDFViewVisiblePagesChanged")
    public static let PDFViewDisplayModeChanged = Self("PDFViewDisplayModeChanged")
    public static let PDFViewDisplayBoxChanged = Self("PDFViewDisplayBoxChanged")
    public static let PDFViewScaleChanged = Self("PDFViewScaleChanged")
    public static let PDFViewSelectionChanged = Self("PDFViewSelectionChanged")
    public static let PDFViewChangedHistory = Self("PDFViewChangedHistory")
}

@MainActor @objc public protocol PDFViewDelegate: NSObjectProtocol {
    @objc(PDFViewOpenPDF:forRemoteGoToAction:)
    optional func pdfViewOpenPDF(_ sender: PDFView, forRemoteGoToAction action: PDFActionRemoteGoTo)
    @objc optional func pdfViewWillClick(onLink sender: PDFView, with url: URL)
}

@MainActor @objc public protocol PDFPageOverlayViewProvider: NSObjectProtocol {
    func pdfView(_ view: PDFView, overlayViewFor page: PDFPage) -> PDFPlatformView?
    @objc optional func pdfView(_ view: PDFView, willDisplayOverlayView overlay: PDFPlatformView, for page: PDFPage)
    @objc optional func pdfView(_ view: PDFView, willEndDisplayingOverlayView overlay: PDFPlatformView, for page: PDFPage)
}

private final class PageCanvas: PDFPlatformView {
    #if os(macOS)
    override var isFlipped: Bool { true }
    #endif
}

// Keep the backing store viewport-sized even for long continuous documents.
private final class PageSurface: PDFPlatformView {
    weak var owner: PDFView?

    #if os(macOS)
    override var isFlipped: Bool { true }
    override func draw(_ dirtyRect: CGRect) {
        if let context = NSGraphicsContext.current?.cgContext { owner?.paint(dirtyRect, context) }
    }
    #else
    override func draw(_ rect: CGRect) {
        if let context = UIGraphicsGetCurrentContext() { owner?.paint(rect, context) }
    }
    #endif

    func invalidate(_ rect: CGRect) {
        setNeedsDisplay(rect)
    }
}

#if !os(macOS)
private final class PDFScroller: UIScrollView {
    weak var owner: PDFView?
    override func layoutSubviews() {
        super.layoutSubviews()
        owner?.scrolled()
    }
}
#endif

/// A native, subclassable host for the same page model and Metal drawing
/// driver used by the reader. Canvas coordinates increase downwards.
@MainActor open class PDFView: PDFPlatformView {
    private let canvas = PageCanvas(frame: .zero)
    private let surface = PageSurface(frame: .zero)
    #if os(macOS)
    private let scroll = NSScrollView(frame: .zero)
    public var backgroundColor: NSColor {
        get { scroll.backgroundColor }
        set { scroll.backgroundColor = newValue }
    }
    #else
    private let scroll = PDFScroller(frame: .zero)
    #endif
    public var documentView: PDFPlatformView? { canvas }
    public weak var delegate: PDFViewDelegate?
    public weak var pageOverlayViewProvider: PDFPageOverlayViewProvider? {
        didSet {
            guard oldValue !== pageOverlayViewProvider else { return }
            removeOverlays(using: oldValue)
            updateOverlays()
        }
    }
    private var overlays = [PDFPage: PDFPlatformView]()
    private var frames = [Int: CGRect]()
    private var positioning = false
    private var lastSize = CGSize.zero
    private var previous = [PDFDestination]()
    private var following = [PDFDestination]()
    public private(set) var currentPage: PDFPage?
    public private(set) var visiblePages = [PDFPage]()
    public var document: PDFDocument? {
        didSet {
            guard oldValue !== document else { return }
            removeOverlays(using: pageOverlayViewProvider)
            selectionAnchor = nil
            previous.removeAll()
            following.removeAll()
            currentSelection = nil
            highlightedSelections = nil
            currentPage = document?.page(at: 0)
            layoutDocumentView()
            post(.PDFViewDocumentChanged)
            post(.PDFViewPageChanged)
        }
    }
    public var displayMode: PDFDisplayMode = .singlePageContinuous {
        didSet { if oldValue != displayMode { layoutDocumentView(); post(.PDFViewDisplayModeChanged) } }
    }
    public var displayDirection: PDFDisplayDirection = .vertical {
        didSet { if oldValue != displayDirection { layoutDocumentView() } }
    }
    public var displayBox: PDFDisplayBox = .cropBox {
        didSet { if oldValue != displayBox { layoutDocumentView(); post(.PDFViewDisplayBoxChanged) } }
    }
    public var displaysPageBreaks = true { didSet { if oldValue != displaysPageBreaks { layoutDocumentView() } } }
    public var displaysAsBook = false { didSet { if oldValue != displaysAsBook { layoutDocumentView() } } }
    public var displaysRTL = false { didSet { if oldValue != displaysRTL { layoutDocumentView() } } }
    public var pageBreakMargins = PDFEdgeInsets(top: 4.75, left: 4, bottom: 4.75, right: 4) {
        didSet { layoutDocumentView() }
    }
    public var isInMarkupMode = false
    public var autoScales = false { didSet { if autoScales && !oldValue { layoutDocumentView() } } }
    public var minScaleFactor: CGFloat = 0.1 {
        didSet {
            guard minScaleFactor.isFinite, minScaleFactor > 0, minScaleFactor <= maxScaleFactor else {
                minScaleFactor = oldValue
                return
            }
            if scaleFactor < minScaleFactor { scaleFactor = minScaleFactor }
        }
    }
    public var maxScaleFactor: CGFloat = 20 {
        didSet {
            guard maxScaleFactor.isFinite, maxScaleFactor >= minScaleFactor else { maxScaleFactor = oldValue; return }
            if scaleFactor > maxScaleFactor { scaleFactor = maxScaleFactor }
        }
    }
    private var scale: CGFloat = 1
    public var scaleFactor: CGFloat {
        get { scale }
        set {
            guard newValue.isFinite, newValue > 0 else { return }
            let next = min(maxScaleFactor, max(minScaleFactor, newValue))
            guard next != scale else { return }
            let anchor = centerDestination()
            if autoScales { autoScales = false }
            scale = next
            arrange(center: anchor)
            post(.PDFViewScaleChanged)
        }
    }

    public override init(frame: CGRect) {
        super.init(frame: frame)
        configure()
    }

    public required init?(coder: NSCoder) {
        super.init(coder: coder)
        configure()
    }

    private func configure() {
        PDFMetalDocument.installPageDrawing()
        surface.owner = self
        canvas.addSubview(surface)
        scroll.frame = bounds
        addSubview(scroll)
        #if os(macOS)
        scroll.backgroundColor = .windowBackgroundColor
        scroll.documentView = canvas
        scroll.contentView.postsBoundsChangedNotifications = true
        NotificationCenter.default.addObserver(self, selector: #selector(scrolled),
                                               name: NSView.boundsDidChangeNotification, object: scroll.contentView)
        #else
        surface.backgroundColor = .clear
        surface.isUserInteractionEnabled = false
        canvas.backgroundColor = .clear
        canvas.isOpaque = false
        scroll.owner = self
        scroll.addSubview(canvas)
        let tap = UITapGestureRecognizer(target: self, action: #selector(tapped(_:)))
        let double = UITapGestureRecognizer(target: self, action: #selector(tapped(_:)))
        double.numberOfTapsRequired = 2
        tap.require(toFail: double)
        canvas.addGestureRecognizer(tap)
        canvas.addGestureRecognizer(double)
        canvas.addGestureRecognizer(UILongPressGestureRecognizer(target: self, action: #selector(held(_:))))
        #endif
    }

    #if os(macOS)
    open override func layout() {
        super.layout()
        resizeViewport()
    }
    private var viewport: CGRect { scroll.contentView.bounds }
    #else
    open override func layoutSubviews() {
        super.layoutSubviews()
        resizeViewport()
    }
    private var viewport: CGRect { scroll.bounds }
    #endif

    private func post(_ name: Notification.Name) { NotificationCenter.default.post(name: name, object: self) }

    private func resizeViewport() {
        guard lastSize != bounds.size else { return }
        let anchor = centerDestination()
        lastSize = bounds.size
        scroll.frame = bounds
        arrange(center: anchor)
    }

    private var index: Int {
        guard let currentPage, let document, currentPage.document === document else { return 0 }
        return document.index(for: currentPage)
    }

    private var margins: PDFEdgeInsets { displaysPageBreaks ? pageBreakMargins : PDFEdgeInsets() }
    private func size(_ page: PDFPage) -> CGSize {
        page.bounds(for: displayBox).applying(page.transform(for: displayBox)).size
    }

    private func row(_ pages: ClosedRange<Int>) -> [(Int, CGSize)] {
        let order = displaysRTL ? Array(pages.reversed()) : Array(pages)
        return order.compactMap { i in
            guard let page = document?.page(at: i) else { return nil }
            return (i, size(page))
        }
    }

    public var scaleFactorForSizeToFit: CGFloat {
        guard let document, let range = displayMode.pageStops(pageCount: document.pageCount,
                displaysAsBook: displaysAsBook).pages(containing: index) else { return 1 }
        let sizes = row(range).map { $0.1 }
        let width = sizes.reduce(CGFloat.zero) { $0 + $1.width }
        let height = sizes.map { $0.height }.max() ?? 0
        guard width > 0, height > 0 else { return 1 }
        let m = margins
        let x = (bounds.width - CGFloat(sizes.count) * (m.left + m.right)) / width
        let y = (bounds.height - m.top - m.bottom) / height
        let fit = displayMode.isContinuous ? (displayDirection == .vertical ? x : y) : min(x, y)
        return min(maxScaleFactor, max(minScaleFactor, fit))
    }

    open func layoutDocumentView() {
        arrange(center: nil)
        post(.thumbnailLayoutChanged)
    }

    private func arrange(center: PDFDestination?) {
        guard !positioning else { return }
        positioning = true
        let oldScale = scale
        if autoScales { scale = scaleFactorForSizeToFit }
        let count = document?.pageCount ?? 0
        if currentPage?.document !== document { currentPage = document?.page(at: 0) }
        let stops = displayMode.pageStops(pageCount: count, displaysAsBook: displaysAsBook)
        let selected = stops.stop(for: index)
        let m = margins
        let vertical = displayDirection == .vertical
        var cursor: CGFloat = 0
        var across: CGFloat = 0
        frames.removeAll(keepingCapacity: true)
        for number in 0..<stops.count where displayMode.isContinuous || number == selected {
            let stop = !vertical && displaysRTL && displayMode.isContinuous ? stops.count - number - 1 : number
            guard let range = stops.pages(inRow: stop) else { continue }
            let pages = row(range)
            let height = (pages.map { $0.1.height }.max() ?? 0) * scale
            var x = m.left
            let y = (vertical ? cursor : 0) + m.top
            for (i, size) in pages {
                let w = size.width * scale, h = size.height * scale
                frames[i] = CGRect(x: (vertical ? 0 : cursor) + x, y: y + (height - h) / 2, width: w, height: h)
                x += w + m.left + m.right
            }
            let width = x - m.left
            let total = height + m.top + m.bottom
            cursor += vertical ? total : width
            across = max(across, vertical ? width : total)
        }
        let extent = CGSize(width: max(viewport.width, vertical ? across : cursor),
                            height: max(viewport.height, vertical ? cursor : across))
        // Center each spread as a unit, retaining the relative placement of unequal pages.
        if displayMode.isContinuous || stops.count > 0 {
            for i in Array(frames.keys) {
                guard let range = stops.pages(containing: i), i == range.lowerBound else { continue }
                let boxes = range.compactMap { frames[$0] }
                let outer = boxes.reduce(CGRect.null) { $0.union($1) }
                guard !outer.isNull else { continue }
                let dx = vertical || !displayMode.isContinuous ? extent.width / 2 - outer.midX : 0
                let dy = !vertical || !displayMode.isContinuous ? extent.height / 2 - outer.midY : 0
                for j in range { frames[j] = frames[j]?.offsetBy(dx: dx, dy: dy) }
            }
        }
        canvas.frame = CGRect(origin: .zero, size: extent)
        #if !os(macOS)
        scroll.contentSize = extent
        #endif
        if let center, let page = center.page, let point = canvasPoint(center.point, on: page) {
            move(to: CGPoint(x: point.x - viewport.width / 2, y: point.y - viewport.height / 2))
        } else if let target = frames[index] {
            move(to: CGPoint(x: target.minX - m.left, y: target.minY - m.top))
        } else { move(to: .zero) }
        positioning = false
        refreshVisible()
        surface.invalidate(viewport)
        if oldScale != scale { post(.PDFViewScaleChanged) }
    }

    private func move(to point: CGPoint) {
        let origin = CGPoint(x: max(0, min(point.x, canvas.bounds.width - viewport.width)),
                             y: max(0, min(point.y, canvas.bounds.height - viewport.height)))
        #if os(macOS)
        scroll.contentView.scroll(to: origin)
        scroll.reflectScrolledClipView(scroll.contentView)
        #else
        scroll.contentOffset = origin
        #endif
    }

    @objc fileprivate func scrolled() {
        guard !positioning else { return }
        refreshVisible()
        if let page = visiblePages.max(by: { visibleArea($0) < visibleArea($1) }), page !== currentPage,
           visibleArea(page) > (currentPage.map(visibleArea) ?? 0) {
            currentPage = page
            post(.PDFViewPageChanged)
        }
    }

    private func visibleArea(_ page: PDFPage) -> CGFloat {
        guard let frame = frames[document?.index(for: page) ?? -1] else { return 0 }
        let r = frame.intersection(viewport)
        return r.width * r.height
    }

    private func refreshVisible() {
        if surface.frame != viewport {
            surface.frame = viewport
            surface.bounds = viewport
            surface.invalidate(viewport)
        }
        let old = visiblePages
        visiblePages = frames.keys.filter { frames[$0]!.intersects(viewport) }.sorted().compactMap { document?.page(at: $0) }
        updateOverlays()
        if visiblePages != old { post(.PDFViewVisiblePagesChanged) }
    }

    private func removeOverlays(using provider: PDFPageOverlayViewProvider?) {
        let old = overlays
        overlays.removeAll()
        for (page, overlay) in old {
            provider?.pdfView?(self, willEndDisplayingOverlayView: overlay, for: page)
            overlay.removeFromSuperview()
        }
    }

    private func updateOverlays() {
        for (page, overlay) in overlays where !visiblePages.contains(page) {
            overlays.removeValue(forKey: page)
            pageOverlayViewProvider?.pdfView?(self, willEndDisplayingOverlayView: overlay, for: page)
            overlay.removeFromSuperview()
        }
        guard let provider = pageOverlayViewProvider, let document else { return }
        for page in visiblePages {
            guard let frame = frames[document.index(for: page)] else { continue }
            if let overlay = overlays[page] { overlay.frame = frame; continue }
            guard let overlay = provider.pdfView(self, overlayViewFor: page) else { continue }
            overlay.frame = frame
            overlays[page] = overlay
            canvas.addSubview(overlay)
            provider.pdfView?(self, willDisplayOverlayView: overlay, for: page)
        }
    }

    private func matrix(_ page: PDFPage) -> CGAffineTransform? {
        guard let document, page.document === document, let frame = frames[document.index(for: page)] else { return nil }
        return page.transform(for: displayBox).concatenating(
            CGAffineTransform(a: scale, b: 0, c: 0, d: -scale, tx: frame.minX, ty: frame.maxY))
    }

    private func canvasPoint(_ point: CGPoint, on page: PDFPage) -> CGPoint? {
        matrix(page).map { point.applying($0) }
    }

    open func convert(_ point: CGPoint, from page: PDFPage) -> CGPoint {
        guard let p = canvasPoint(point, on: page) else { return .zero }
        return canvas.convert(p, to: self)
    }

    open func convert(_ point: CGPoint, to page: PDFPage) -> CGPoint {
        guard let t = matrix(page) else { return .zero }
        return canvas.convert(point, from: self).applying(t.inverted())
    }

    open func convert(_ rect: CGRect, from page: PDFPage) -> CGRect {
        guard let t = matrix(page) else { return .null }
        return canvas.convert(rect.applying(t), to: self)
    }

    open func convert(_ rect: CGRect, to page: PDFPage) -> CGRect {
        guard let t = matrix(page) else { return .null }
        return canvas.convert(rect, from: self).applying(t.inverted())
    }

    open func page(for point: CGPoint, nearest: Bool) -> PDFPage? {
        let p = canvas.convert(point, from: self)
        var best: (Int, CGFloat)?
        for (index, rect) in frames {
            if rect.contains(p) { return document?.page(at: index) }
            guard nearest else { continue }
            let distance = hypot(max(rect.minX - p.x, p.x - rect.maxX, 0), max(rect.minY - p.y, p.y - rect.maxY, 0))
            if best == nil || distance < best!.1 || (distance == best!.1 && index < best!.0) { best = (index, distance) }
        }
        return best.flatMap { document?.page(at: $0.0) }
    }

    private func destination(at point: CGPoint) -> PDFDestination? {
        guard let currentPage, let transform = matrix(currentPage) else { return nil }
        let result = PDFDestination(page: currentPage, at: point.applying(transform.inverted()))
        result.zoom = scale
        return result
    }

    private func centerDestination() -> PDFDestination? {
        destination(at: CGPoint(x: viewport.midX, y: viewport.midY))
    }
    public var currentDestination: PDFDestination? { destination(at: viewport.origin) }
    public var canGoBack: Bool { !previous.isEmpty }
    public var canGoForward: Bool { !following.isEmpty }
    public var canGoToFirstPage: Bool { canGoToPreviousPage }
    public var canGoToLastPage: Bool { canGoToNextPage }
    public var canGoToNextPage: Bool { adjacent(true) != nil }
    public var canGoToPreviousPage: Bool { adjacent(false) != nil }

    private func adjacent(_ forward: Bool) -> PDFPage? {
        guard let document, let i = displayMode.pageStops(pageCount: document.pageCount,
            displaysAsBook: displaysAsBook).nextPage(from: index, forward: forward) else { return nil }
        return document.page(at: i)
    }

    @objc open func goToFirstPage(_ sender: Any?) { if let p = document?.page(at: 0) { go(to: p) } }
    @objc open func goToLastPage(_ sender: Any?) {
        if let doc = document, let p = doc.page(at: doc.pageCount - 1) { go(to: p) }
    }
    @objc open func goToNextPage(_ sender: Any?) { if let p = adjacent(true) { go(to: p) } }
    @objc open func goToPreviousPage(_ sender: Any?) { if let p = adjacent(false) { go(to: p) } }

    private func navigate(_ page: PDFPage, point: CGPoint?, zoom: CGFloat = 0, remember: Bool = true) {
        guard let document, page.document === document else { return }
        let changed = currentPage !== page
        if remember, let old = currentDestination, changed || point != nil {
            previous.append(old)
            following.removeAll()
        }
        currentPage = page
        if zoom.isFinite && zoom > 0 && zoom != scale { scaleFactor = zoom }
        if !displayMode.isContinuous || frames[index] == nil { layoutDocumentView() }
        guard let frame = frames[index] else { return }
        positioning = true
        let origin = CGPoint(x: frame.minX - margins.left, y: frame.minY - margins.top)
        move(to: point.flatMap { canvasPoint($0, on: page) } ?? origin)
        positioning = false
        refreshVisible()
        if changed { post(.PDFViewPageChanged) }
        post(.PDFViewChangedHistory)
    }

    open func go(to page: PDFPage) { navigate(page, point: nil) }
    open func go(to destination: PDFDestination) {
        if let page = destination.page { navigate(page, point: destination.point, zoom: destination.zoom) }
    }
    open func go(to rect: CGRect, on page: PDFPage) {
        guard !rect.isNull, !rect.isInfinite else { return }
        navigate(page, point: nil)
        guard let transform = matrix(page) else { return }
        let target = rect.applying(transform)
        if !viewport.contains(target) {
            move(to: CGPoint(x: target.midX - viewport.width / 2, y: target.midY - viewport.height / 2))
            refreshVisible()
        }
    }
    open func go(to selection: PDFSelection) {
        guard let page = selection.pages.first else { return }
        go(to: selection.bounds(for: page), on: page)
    }

    @objc open func goBack(_ sender: Any?) {
        guard let target = previous.popLast(), let page = target.page else { return }
        if let loc = currentDestination { following.append(loc) }
        navigate(page, point: target.point, zoom: target.zoom, remember: false)
    }

    @objc open func goForward(_ sender: Any?) {
        guard let target = following.popLast(), let page = target.page else { return }
        if let loc = currentDestination { previous.append(loc) }
        navigate(page, point: target.point, zoom: target.zoom, remember: false)
    }

    public var canZoomIn: Bool { scale < maxScaleFactor }
    public var canZoomOut: Bool { scale > minScaleFactor }
    @objc open func zoomIn(_ sender: Any?) { scaleFactor = scale * 1.2 }
    @objc open func zoomOut(_ sender: Any?) { scaleFactor = scale / 1.2 }

    open func perform(_ action: PDFAction) {
        if let target = action as? PDFActionGoTo { go(to: target.destination) }
        if let url = (action as? PDFActionURL)?.url { delegate?.pdfViewWillClick?(onLink: self, with: url) }
        if let reset = action as? PDFActionResetForm {
            if let document, let pages = try? document.resetForm(reset) {
                for index in pages {
                    if let page = document.page(at: index) { annotationsChanged(on: page) }
                }
            }
            return
        }
        if let remote = action as? PDFActionRemoteGoTo {
            delegate?.pdfViewOpenPDF?(self, forRemoteGoToAction: remote)
            return
        }
        guard let named = action as? PDFActionNamed else { return }
        switch named.name {
        case .firstPage: goToFirstPage(nil)
        case .lastPage: goToLastPage(nil)
        case .nextPage: goToNextPage(nil)
        case .previousPage: goToPreviousPage(nil)
        case .goBack: goBack(nil)
        case .goForward: goForward(nil)
        case .zoomIn: zoomIn(nil)
        case .zoomOut: zoomOut(nil)
        default: break
        }
    }

    private var selectionAnchor: (PDFPage, CGPoint)?

    private func activate(at location: CGPoint, clicks: Int) {
        guard !isInMarkupMode, let page = page(for: location, nearest: false) else { return }
        let point = convert(location, to: page)
        if let annotation = page.annotation(at: point),
           annotation.type == "Link" || (annotation.type == "Widget" && annotation.widgetControlType == .pushButtonControl && !annotation.isReadOnly),
           annotation.shouldDisplay, let action = annotation.action {
            perform(action)
        } else if document?.allowsCopying == true {
            if clicks >= 3 { currentSelection = page.selectionForLine(at: point) }
            else if clicks == 2 { currentSelection = page.selectionForWord(at: point) }
            else {
                clearSelection()
                selectionAnchor = (page, point)
            }
        }
    }

    private func extendSelection(to point: CGPoint) {
        guard !isInMarkupMode, let (first, start) = selectionAnchor,
              let page = page(for: point, nearest: true), let document, document.allowsCopying,
              let match = document.selection(from: first, at: start, to: page, at: convert(point, to: page)) else { return }
        currentSelection = match
    }

    #if os(macOS)
    open override var acceptsFirstResponder: Bool { true }

    open override func mouseDown(with event: NSEvent) {
        selectionAnchor = nil
        window?.makeFirstResponder(self)
        activate(at: convert(event.locationInWindow, from: nil as NSView?), clicks: event.clickCount)
    }

    open override func mouseDragged(with event: NSEvent) {
        guard selectionAnchor != nil else { return }
        canvas.autoscroll(with: event)
        extendSelection(to: convert(event.locationInWindow, from: nil as NSView?))
    }

    open override func mouseUp(with event: NSEvent) { selectionAnchor = nil }
    #else
    @objc private func tapped(_ gesture: UITapGestureRecognizer) {
        activate(at: gesture.location(in: self), clicks: gesture.numberOfTapsRequired)
        selectionAnchor = nil
    }

    @objc private func held(_ gesture: UILongPressGestureRecognizer) {
        let point = gesture.location(in: self)
        switch gesture.state {
        case .began:
            guard !isInMarkupMode, document?.allowsCopying == true,
                  let page = page(for: point, nearest: false) else { return }
            let start = convert(point, to: page)
            currentSelection = page.selectionForWord(at: start)
            selectionAnchor = (page, start)
        case .changed: extendSelection(to: point)
        default: selectionAnchor = nil
        }
    }
    #endif

    public var currentSelection: PDFSelection? {
        didSet {
            surface.invalidate(viewport)
            post(.PDFViewSelectionChanged)
        }
    }
    public var highlightedSelections: [PDFSelection]? { didSet { surface.invalidate(viewport) } }
    open func setCurrentSelection(_ selection: PDFSelection?, animate: Bool) { currentSelection = selection }
    open func clearSelection() { currentSelection = nil }
    @objc open func scrollSelectionToVisible(_ sender: Any?) { if let selection = currentSelection { go(to: selection) } }
    #if os(macOS)
    open override func selectAll(_ sender: Any?) { currentSelection = document?.selectionForEntireDocument }
    @objc open func copy(_ sender: Any?) {
        guard document?.allowsCopying == true, let string = currentSelection?.string else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(string, forType: .string)
    }
    #else
    open override func selectAll(_ sender: Any?) { currentSelection = document?.selectionForEntireDocument }
    open override func copy(_ sender: Any?) {
        guard document?.allowsCopying == true, let string = currentSelection?.string else { return }
        UIPasteboard.general.string = string
    }
    #endif

    open func annotationsChanged(on page: PDFPage) {
        guard let document, page.document === document else { return }
        if let frame = frames[document.index(for: page)] { surface.invalidate(frame) }
        NotificationCenter.default.post(name: .thumbnailPageChanged, object: self, userInfo: ["page": page])
    }

    open func draw(_ page: PDFPage, to context: CGContext) {
        page.draw(with: displayBox, to: context)
    }

    fileprivate func paint(_ dirty: CGRect, _ context: CGContext) {
        guard let document else { return }
        for page in visiblePages {
            guard let frame = frames[document.index(for: page)], frame.intersects(dirty) else { continue }
            context.saveGState()
            context.clip(to: frame.intersection(dirty))
            context.setFillColor(gray: 1, alpha: 1)
            context.fill(frame)
            context.translateBy(x: frame.minX, y: frame.maxY)
            context.scaleBy(x: scale, y: -scale)
            draw(page, to: context)
            page.transform(context, for: displayBox)
            let selections = (highlightedSelections ?? []) + (currentSelection.map { [$0] } ?? [])
            for selection in selections where selection.pages.contains(page) {
                context.setFillColor((selection.color ?? .systemBlue).withAlphaComponent(0.3).cgColor)
                for line in selection.selectionsByLine() where line.pages.contains(page) {
                    context.fill(line.bounds(for: page))
                }
            }
            context.restoreGState()
        }
    }
}
