@_spi(PDFRendering) import PDFCore
@_spi(PDFRendering) import PDFRenderer
import MetalKit
import ObjectiveC
@_spi(Rendering) import GraphicsCore
import MVG
#if os(macOS)
import AppKit
public typealias PDFPlatformView = NSView
public typealias PDFEdgeInsets = NSEdgeInsets
#else
import UIKit
public typealias PDFPlatformView = UIView
public typealias PDFEdgeInsets = UIEdgeInsets
#endif

public enum PDFInterpolationQuality: Int, Sendable {
    case none, low, high
    fileprivate var sampling: PDFPageDrawing.ImageQuality {
        switch self {
        case .none: .none
        case .low: .low
        case .high: .high
        }
    }
}

public enum PDFDisplayDirection: Int, Sendable { case vertical, horizontal }

extension Notification.Name {
    public static let PDFViewAnnotationWillHit = Self("PDFViewAnnotationWillHit")
    public static let PDFViewAnnotationHit = Self("PDFViewAnnotationHit")
    public static let PDFViewCopyPermission = Self("PDFViewCopyPermission")
    public static let PDFViewPrintPermission = Self("PDFViewPrintPermission")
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
    @objc(PDFViewPerformFind:) optional func pdfViewPerformFind(_ sender: PDFView)
    @objc(PDFViewPerformGoToPage:) optional func pdfViewPerformGo(toPage sender: PDFView)
    #if os(macOS)
    @objc(PDFViewPerformPrint:) optional func pdfViewPerformPrint(_ sender: PDFView)
    @objc(PDFViewPrintJobTitle:) optional func pdfViewPrintJobTitle(_ sender: PDFView) -> String
    @objc(PDFViewWillChangeScaleFactor:toScale:)
    optional func pdfViewWillChangeScaleFactor(_ sender: PDFView, toScale proposed: CGFloat) -> CGFloat
    #else
    @objc(PDFViewParentViewController) optional func pdfViewParentViewController() -> UIViewController
    #endif
    @objc(PDFViewWillClickOnLink:withURL:) optional func pdfViewWillClick(onLink sender: PDFView, with url: URL)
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

/// Present completed native highlight pixels without participating in hit testing.
private final class SelectionSurface: PDFPlatformView {
    #if os(macOS)
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    #endif
}

// Keep the backing store viewport-sized even for long continuous documents.
private final class PageSurface: PDFPlatformView {
    weak var owner: PDFView?
    var postOnly = false

    #if os(macOS)
    private var papers = [CALayer]()

    // Keep solid sheets out of AppKit's bitmap backing store on the direct path.
    func updatePaper(_ frames: [CGRect], shadows: Bool) {
        guard let layer, !frames.isEmpty || !papers.isEmpty else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        while papers.count > frames.count { papers.removeLast().removeFromSuperlayer() }
        for (index, paper) in frames.enumerated() {
            let frame = convertToLayer(paper)
            if index == papers.count {
                let sheet = CALayer()
                sheet.backgroundColor = CGColor(gray: 1, alpha: 1)
                sheet.shadowRadius = 3
                sheet.shadowOffset = CGSize(width: 0, height: 1)
                layer.addSublayer(sheet)
                papers.append(sheet)
            }
            let sheet = papers[index]
            let sizeChanged = sheet.bounds.size != frame.size
            sheet.frame = frame
            if sizeChanged { sheet.shadowPath = CGPath(rect: sheet.bounds, transform: nil) }
            sheet.shadowOpacity = shadows ? 0.35 : 0
        }
    }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override var isFlipped: Bool { true }
    override func draw(_ dirtyRect: CGRect) {
        if let context = NSGraphicsContext.current?.cgContext { owner?.paint(dirtyRect, context, postOnly: postOnly) }
    }
    #else
    override func draw(_ rect: CGRect) {
        if let context = UIGraphicsGetCurrentContext() { owner?.paint(rect, context, postOnly: postOnly) }
    }
    #endif

    func invalidate(_ rect: CGRect) {
        setNeedsDisplay(rect)
    }
}

#if !os(macOS)
private final class PDFScroller: UIScrollView {
    weak var owner: PDFView?

    override func gestureRecognizerShouldBegin(_ gesture: UIGestureRecognizer) -> Bool {
        if gesture === panGestureRecognizer, let owner, owner.isUsingPageViewController {
            let horizontal = owner.displayDirection == .horizontal
            let velocity = panGestureRecognizer.velocity(in: self)
            let delta = horizontal ? velocity.x : velocity.y
            let cross = horizontal ? velocity.y : velocity.x
            if abs(delta) > abs(cross) {
                let offset = horizontal ? contentOffset.x : contentOffset.y
                let limit = horizontal ? contentSize.width - bounds.width : contentSize.height - bounds.height
                if delta > 0 ? offset <= 0 : offset >= limit { return false }
            }
        }
        return super.gestureRecognizerShouldBegin(gesture)
    }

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
    private let selectionSurface = SelectionSurface(frame: .zero)
    private let postSurface = PageSurface(frame: .zero)
    #if !os(macOS)
    private lazy var textSelectionPress = UILongPressGestureRecognizer(target: self, action: #selector(held(_:)))
    #endif
    private var selectionUpdateQueued = false
    private static let selectionResources = Result {
        try ResourceTable(scope: .zero, images: [], fonts: nil, maxImageBytes: 0)
    }

    // Only hosts overriding a PDFKit drawing hook use the compatibility post pass.
    private lazy var usesCompatibilityPostDrawing: Bool = {
        var selectors = [NSSelectorFromString("drawPagePost:toContext:")]
        #if os(macOS)
        selectors.append(NSSelectorFromString("drawPagePost:"))
        #endif
        return selectors.contains {
            class_getInstanceMethod(type(of: self), $0) != class_getInstanceMethod(PDFView.self, $0)
        }
    }()
    private(set) var metalSurface: PDFMetalSurface?
    private var screenRevisions = [PDFPage: PDFPage.ScreenRevision]()
    /// Editor-only link regions are presented with the page's Metal frame.
    @_spi(PDFRendering) public enum LinkRegionDisplay { case hidden, regions, destinations }
    @_spi(PDFRendering) public var linkRegionDisplay: LinkRegionDisplay = .hidden {
        didSet { if linkRegionDisplay != oldValue { updateMetal() } }
    }
    #if os(macOS)
    private let linkHoverSurface = SelectionSurface(frame: .zero)
    private var linkHoverTracking: NSTrackingArea?
    @_spi(PDFRendering) public var showsLinkHover = false {
        didSet {
            guard showsLinkHover != oldValue else { return }
            if showsLinkHover {
                let tracking = NSTrackingArea(rect: .zero, options: [
                    .inVisibleRect, .activeInKeyWindow, .mouseEnteredAndExited, .mouseMoved
                ], owner: self, userInfo: nil)
                addTrackingArea(tracking)
                linkHoverTracking = tracking
                refreshLinkHover()
            } else if let tracking = linkHoverTracking {
                removeTrackingArea(tracking)
                linkHoverTracking = nil
                showLinkHover(in: .zero)
            }
        }
    }
    #endif
    @_spi(PDFRendering) public var linkRegionTitle: ((PDFAnnotation, PDFDocument) -> String)?
    @_spi(PDFRendering) public private(set) weak var selectedLinkRegion: PDFAnnotation?
    private var linkRegionSelection: ScreenLinkRegion.Selection = .none
    @_spi(PDFRendering) public struct LinkRegionDraft {
        let page: PDFPage
        let bounds: CGRect
        let title: String?
        let resizeHandles: Bool

        public init(page: PDFPage, bounds: CGRect, title: String?, resizeHandles: Bool = false) {
            self.page = page
            self.bounds = bounds
            self.title = title
            self.resizeHandles = resizeHandles
        }
    }

    private struct LinkRegionMove {
        let source: PDFAnnotation
        let page: PDFPage
        let pageIndex: Int
        let annotationIndex: Int
        var bounds: CGRect
        var awaitingRevision: Bool
    }

    private var linkRegionMove: LinkRegionMove?
    private var draftLinkRegions: [LinkRegionDraft] = []

    @_spi(PDFRendering) public func showDraftLinkRegions(_ drafts: [LinkRegionDraft]) {
        draftLinkRegions = drafts
        updateLinkOverlays()
    }

    @_spi(PDFRendering) public func previewLinkRegion(_ annotation: PDFAnnotation, at bounds: CGRect,
                                                     awaitingRevision: Bool = false) {
        if var move = linkRegionMove, move.source === annotation {
            move.bounds = bounds
            move.awaitingRevision = awaitingRevision
            linkRegionMove = move
        } else {
            guard let document, let page = annotation.page, page.document === document,
                  let index = page.annotations.filter({ $0.type == "Link" }).firstIndex(where: { $0 === annotation })
            else { return }
            linkRegionMove = LinkRegionMove(source: annotation, page: page, pageIndex: document.index(for: page),
                                           annotationIndex: index, bounds: bounds, awaitingRevision: awaitingRevision)
        }
        updateLinkOverlays()
    }

    @_spi(PDFRendering) public func clearLinkRegionPreview(unlessAwaitingRevision: Bool = false) {
        guard let move = linkRegionMove, !unlessAwaitingRevision || !move.awaitingRevision else { return }
        linkRegionMove = nil
        updateLinkOverlays()
    }

    @_spi(PDFRendering) public func replacementForLinkRegion(in document: PDFDocument) -> PDFAnnotation? {
        guard let move = linkRegionMove, move.awaitingRevision, move.page.document !== document,
              let page = document.page(at: move.pageIndex) else { return nil }
        let links = page.annotations.filter { $0.type == "Link" }
        guard links.indices.contains(move.annotationIndex) else { return nil }
        let annotation = links[move.annotationIndex]
        let actual = annotation.bounds
        let expected = move.bounds
        guard abs(actual.minX - expected.minX) < 0.001, abs(actual.minY - expected.minY) < 0.001,
              abs(actual.maxX - expected.maxX) < 0.001, abs(actual.maxY - expected.maxY) < 0.001 else { return nil }
        return annotation
    }

    @_spi(PDFRendering) public func selectLinkRegion(_ annotation: PDFAnnotation?, resizeHandles: Bool = false) {
        let selection: ScreenLinkRegion.Selection = annotation == nil ? .none : (resizeHandles ? .resize : .outline)
        guard selectedLinkRegion !== annotation || linkRegionSelection != selection else { return }
        selectedLinkRegion = annotation
        linkRegionSelection = selection
        updateMetal(reusingScreenRevisions: true)
    }

    @_spi(PDFRendering) public func selectedLinkResizeHandle(at point: CGPoint, radius: CGFloat)
        -> (horizontal: Int, vertical: Int)? {
        guard linkRegionDisplay != .hidden, linkRegionSelection == .resize,
              let annotation = selectedLinkRegion, let page = annotation.page else { return nil }
        let rect = convert(annotation.bounds.intersection(page.bounds(for: displayBox)), from: page)
        guard !rect.isEmpty else { return nil }
        // Reserve the center for moving even when touch targets overlap on a short link.
        let center = rect.insetBy(dx: rect.width / 3, dy: rect.height / 3)
        guard !center.contains(point) else { return nil }
        var nearest: (horizontal: Int, vertical: Int)?
        var distance = radius
        for handle in ScreenLinkRegion.resizeHandles(in: rect, density: 1) {
            let hit = hypot(handle.center.x - point.x, handle.center.y - point.y)
            if hit <= distance {
                distance = hit
                nearest = (handle.horizontal, handle.vertical)
            }
        }
        return nearest
    }

    /// Legacy selectors retained for source compatibility. Screen presentation
    /// always uses Metal. Explicit draw(_:to:) remains available offscreen.
    open var supportsMetalPages: Bool { true }
    public enum PageDisplayBackend { case automatic, bitmap }
    public var pageDisplayBackend: PageDisplayBackend = .automatic
    #if os(macOS)
    private let scroll = NSScrollView(frame: .zero)
    public var backgroundColor: NSColor {
        get { scroll.backgroundColor }
        set { scroll.backgroundColor = newValue }
    }
    #else
    private let scroll = PDFScroller(frame: .zero)
    open override var backgroundColor: UIColor! {
        get { super.backgroundColor ?? .systemGray }
        set { super.backgroundColor = newValue ?? .systemGray }
    }
    #endif
    #if os(macOS)
    public var shouldAntiAlias = true {
        didSet { if shouldAntiAlias != oldValue { metalSurface?.reset(); updateMetal(); surface.invalidate(viewport) } }
    }

    /// Maximum device-space type size to represent by simplified glyph bounds.
    public var greekingThreshold: CGFloat = 0 {
        didSet { if greekingThreshold != oldValue { metalSurface?.reset(); updateMetal(); surface.invalidate(viewport) } }
    }
    #endif

    public var interpolationQuality: PDFInterpolationQuality = .high {
        didSet { if interpolationQuality != oldValue { metalSurface?.reset(); updateMetal(); surface.invalidate(viewport) } }
    }
    public var pageShadowsEnabled = true {
        didSet { if pageShadowsEnabled != oldValue { updatePaper(); surface.invalidate(viewport) } }
    }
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
            let movedLink = document.flatMap(replacementForLinkRegion(in:))
            let linkViewport = movedLink == nil ? nil : viewport.origin
            let previousPage = currentPage.flatMap { oldValue?.index(for: $0) }
            linkRegionMove = nil
            draftLinkRegions.removeAll()
            selectedLinkRegion = movedLink
            if movedLink == nil { linkRegionSelection = .none }
            metalSurface?.cancelAnnotationPresentation()
            metalSurface?.reset(for: document?.documentRef, keepingDrawable: movedLink != nil)
            screenRevisions.removeAll()
            clearMetalHighlight()
            detectedLinks.removeAll()
            let center = NotificationCenter.default
            if let oldValue {
                center.removeObserver(self, name: .PDFDocumentDidUnlock, object: oldValue)
            }
            if let document, document.isLocked {
                center.addObserver(self, selector: #selector(documentUnlocked(_:)),
                                   name: .PDFDocumentDidUnlock, object: document)
            }
            #if os(macOS)
            cancelPress()
            #else
            searchSession?.invalidateFoundResults()
            #endif
            removeOverlays(using: pageOverlayViewProvider)
            selectionAnchor = nil
            previous.removeAll()
            following.removeAll()
            currentSelection = nil
            highlightedSelections = nil
            currentPage = document?.page(at: linkViewport == nil ? 0 : (previousPage ?? 0))
            frames.removeAll(keepingCapacity: true)
            if let linkViewport {
                arrange(center: nil, keeping: linkViewport)
                post(.thumbnailLayoutChanged)
            } else {
                layoutDocumentView()
            }
            post(.PDFViewDocumentChanged)
            post(.PDFViewPageChanged)
        }
    }

    @objc private nonisolated func documentUnlocked(_ notification: Notification) {
        guard let source = notification.object as? PDFDocument else { return }
        let identity = ObjectIdentifier(source)
        if Thread.isMainThread {
            MainActor.assumeIsolated { refreshUnlockedDocument(identity) }
        } else {
            Task { @MainActor [weak self] in self?.refreshUnlockedDocument(identity) }
        }
    }

    private func refreshUnlockedDocument(_ identity: ObjectIdentifier) {
        guard let document, ObjectIdentifier(document) == identity, !document.isLocked else { return }
        NotificationCenter.default.removeObserver(self, name: .PDFDocumentDidUnlock, object: document)
        let previousPage = currentPage
        layoutDocumentView()
        if self.document === document && previousPage !== currentPage { post(.PDFViewPageChanged) }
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
    /// Keep mixed-size facing pages together at a common spine, including
    /// during continuous scrolling. Single cover and tail pages stay centered.
    public var alignsPagesAtSpine = false {
        didSet { if oldValue != alignsPagesAtSpine { layoutDocumentView() } }
    }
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
    public var maxScaleFactor: CGFloat = 100 {
        didSet {
            guard maxScaleFactor.isFinite, maxScaleFactor >= minScaleFactor else { maxScaleFactor = oldValue; return }
            if scaleFactor > maxScaleFactor { scaleFactor = maxScaleFactor }
        }
    }
    private var askingScaleDelegate = false
    private func adjustedScale(_ proposed: CGFloat) -> CGFloat {
        var result = proposed
        #if os(macOS)
        if !askingScaleDelegate {
            askingScaleDelegate = true
            defer { askingScaleDelegate = false }
            result = delegate?.pdfViewWillChangeScaleFactor?(self, toScale: proposed) ?? proposed
        }
        #endif
        guard result.isFinite, result > 0 else { return scale }
        return min(maxScaleFactor, max(minScaleFactor, result))
    }

    private var scale: CGFloat = 1
    public var scaleFactor: CGFloat {
        get { scale }
        set {
            guard !askingScaleDelegate, newValue.isFinite, newValue > 0 else { return }
            let next = adjustedScale(newValue)
            guard next != scale else { return }
            let anchor = centerDestination()
            if autoScales { autoScales = false }
            scale = next
            arrange(center: anchor, zoomOnly: true)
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
        postSurface.owner = self
        postSurface.postOnly = true
        postSurface.isHidden = !usesCompatibilityPostDrawing
        #if os(macOS)
        surface.wantsLayer = true
        surface.layer?.masksToBounds = true
        postSurface.wantsLayer = true
        selectionSurface.wantsLayer = true
        selectionSurface.layerContentsRedrawPolicy = .never
        #else
        selectionSurface.isOpaque = false
        selectionSurface.isUserInteractionEnabled = false
        postSurface.isOpaque = false
        postSurface.backgroundColor = .clear
        postSurface.isUserInteractionEnabled = false
        #endif
        canvas.addSubview(selectionSurface)
        #if os(macOS)
        linkHoverSurface.wantsLayer = true
        linkHoverSurface.layer?.backgroundColor = CGColor(red: 0.16, green: 0.61, blue: 0.94, alpha: 0.16)
        canvas.addSubview(linkHoverSurface)
        #endif
        canvas.addSubview(postSurface)
        scroll.frame = bounds
        addSubview(scroll)
        #if os(macOS)
        scroll.backgroundColor = .underPageBackgroundColor
        scroll.documentView = canvas
        scroll.contentView.postsBoundsChangedNotifications = true
        NotificationCenter.default.addObserver(self, selector: #selector(scrolled),
                                               name: NSView.boundsDidChangeNotification, object: scroll.contentView)
        #else
        backgroundColor = .systemGray
        scroll.backgroundColor = .clear
        surface.isOpaque = false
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
        canvas.addGestureRecognizer(textSelectionPress)
        prioritizeTextSelection(over: scroll.panGestureRecognizer)
        #endif
    }

    #if os(macOS)
    open override func layout() {
        super.layout()
        resizeViewport()
    }
    open override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        let center = NotificationCenter.default
        center.removeObserver(self, name: NSWindow.didResignKeyNotification, object: nil)
        if let window {
            center.addObserver(self, selector: #selector(clearLinkHover(_:)),
                               name: NSWindow.didResignKeyNotification, object: window)
        }
        refreshLinkHover()
        updateMetal()
        invalidateHighlights()
    }
    open override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        updateMetal()
        invalidateHighlights()
    }
    private var viewport: CGRect { scroll.contentView.bounds }
    #else
    open override func layoutSubviews() {
        super.layoutSubviews()
        resizeViewport()
    }
    weak var searchSession: PDFViewFindSession?
    private lazy var navigator = UIFindInteraction(sessionDelegate: self)
    public var findInteraction: UIFindInteraction { navigator }
    public var isFindInteractionEnabled = false {
        didSet {
            guard oldValue != isFindInteractionEnabled else { return }
            if isFindInteractionEnabled {
                addInteraction(findInteraction)
            } else {
                searchSession?.invalidateFoundResults()
                searchSession = nil
                findInteraction.dismissFindNavigator()
                removeInteraction(findInteraction)
            }
        }
    }

    func refreshSearch(on page: PDFPage? = nil) {
        if let page {
            if visiblePages.contains(where: { $0 === page }) { invalidateHighlights() }
        } else { invalidateHighlights() }
        findInteraction.updateResultCount()
    }

    private var paging: PDFPaging?
    public var isUsingPageViewController: Bool { paging != nil }

    open func usePageViewController(_ enable: Bool, withViewOptions options: [AnyHashable: Any]? = nil) {
        guard enable || paging != nil else { return }
        let anchor = centerDestination()
        paging?.detach(scroll)
        paging = enable ? PDFPaging(owner: self, options: options) : nil
        arrange(center: anchor)
        post(.thumbnailLayoutChanged)
    }

    open override func didMoveToWindow() {
        super.didMoveToWindow()
        updateMetal()
        paging?.updateParent()
    }

    func turnFrame(_ page: PDFPage) -> CGRect {
        let extent = rowExtent(for: page)
        guard extent.width > 0, extent.height > 0 else { return .zero }
        let zoom = autoScales ? adjustedScale(min(bounds.width / extent.width, bounds.height / extent.height)) : scale
        let paper = size(page)
        // Mirror the single-page row, including rounding and clamped initial scroll.
        let width = max(bounds.width, extent.width * zoom)
        let height = max(bounds.height, extent.height * zoom)
        let x = (width - extent.width * zoom) / 2 + (margins.left + (margins.left + margins.right) / 2) * zoom
        let y = (height - paper.height * zoom) / 2
        let frame = CGRect(x: x - min(width - bounds.width, max(0, x - margins.left * zoom)),
                           y: y - min(height - bounds.height, max(0, y - margins.top * zoom)),
                           width: paper.width * zoom, height: paper.height * zoom)
        return frame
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
            if let measured = columns.sizes[i] { return (i, measured) }
            guard let page = document?.page(at: i) else { return nil }
            return (i, size(page))
        }
    }

    // Store unscaled measurements. Continuous spreads share columns even
    // when consecutive pages have different crop boxes or quarter turns.
    private struct Columns {
        var sizes = [Int: CGSize]()
        var widest: CGFloat = 0
        var tallest: CGFloat = 0
        var trailing: CGFloat = 0
        var total: CGFloat = 0
    }
    private var columns = Columns()
    private var layoutMode: PDFDisplayMode {
        #if os(iOS)
        if paging != nil { return .singlePage }
        #endif
        return displayMode
    }

    private var horizontal: Bool { displayDirection == .horizontal && layoutMode == .singlePageContinuous }
    private var fixedSpread: Bool { layoutMode == .twoUpContinuous && (alignsPagesAtSpine || (document?.pageCount ?? 0) > 2) }

    private func measureColumns() {
        columns = Columns()
        guard layoutMode.isContinuous, let document else { return }
        for number in 0..<document.pageCount {
            guard let page = document.page(at: number) else { continue }
            let s = size(page)
            columns.sizes[number] = s
            columns.widest = max(columns.widest, s.width)
            columns.tallest = max(columns.tallest, s.height)
            columns.total += s.width
            if number > 0 && number.isMultiple(of: 2) == displaysAsBook {
                columns.trailing = max(columns.trailing, s.width)
            }
        }
    }

    private func rowExtent(_ pages: [(Int, CGSize)]) -> CGSize {
        guard !pages.isEmpty else { return .zero }
        let m = margins
        let x = m.left + m.right, y = m.top + m.bottom
        let height = pages.map { $0.1.height }.max() ?? 0
        // PDFKit rounds the complete row before zooming. Continuous row
        // heights keep fractional points so long documents do not drift.
        if fixedSpread {
            if alignsPagesAtSpine {
                return CGSize(width: 2 * columns.widest + x, height: height + y)
            }
            // First column centered in the widest slot, last column
            // ending at the outer edge of the widest trailing page.
            return CGSize(width: ceil(columns.widest * 1.5 + columns.trailing / 2 + 2 * x), height: height + y)
        }
        if layoutMode.isContinuous && pages.count == 1 {
            let width = horizontal ? columns.total + CGFloat(document?.pageCount ?? 0) * x : columns.widest + x
            return CGSize(width: ceil(width), height: height + y)
        }
        let width = pages.reduce(CGFloat.zero) { $0 + $1.1.width }
        // Facing pages share a one-point seam at the spine.
        return CGSize(width: ceil(width + CGFloat(pages.count + 1) * x - CGFloat(pages.count - 1)),
                      height: ceil(height + 2 * y))
    }

    private func rowExtent(for page: PDFPage) -> CGSize {
        guard let document, page.document === document,
              let range = layoutMode.pageStops(pageCount: document.pageCount, displaysAsBook: displaysAsBook)
                .pages(containing: document.index(for: page)) else { return .zero }
        return rowExtent(row(range))
    }

    @objc(rowSizeForPage:) open func rowSize(for page: PDFPage) -> CGSize {
        let extent = rowExtent(for: page)
        return CGSize(width: extent.width * scale, height: extent.height * scale)
    }

    public var scaleFactorForSizeToFit: CGFloat {
        guard let currentPage else { return 1 }
        let extent = rowExtent(for: currentPage)
        guard extent.width > 0, extent.height > 0 else { return 1 }
        let x = bounds.width / extent.width
        let y = bounds.height / extent.height
        let fit: CGFloat
        if horizontal { fit = bounds.height / max(1, ceil(columns.tallest + margins.top + margins.bottom)) }
        else { fit = layoutMode.isContinuous ? x : min(x, y) }
        return min(maxScaleFactor, max(minScaleFactor, fit))
    }

    open func layoutDocumentView() {
        arrange(center: nil, keepViewportIfUnchanged: true)
        post(.thumbnailLayoutChanged)
    }

    private func arrange(center: PDFDestination?, zoomOnly: Bool = false, keeping origin: CGPoint? = nil,
                         keepViewportIfUnchanged: Bool = false) {
        guard !positioning else { return }
        positioning = true
        let oldScale = scale
        let oldOrigin = keepViewportIfUnchanged && layoutMode.isContinuous ? viewport.origin : nil
        let oldPageFrame = frames[index]
        let oldExtent = canvas.bounds.size

        let count = document?.pageCount ?? 0
        if currentPage?.document !== document { currentPage = document?.page(at: 0) }
        #if os(iOS)
        paging?.update(scroll)
        #endif
        // Pure zoom changes placement, not the unscaled crop boxes. Document,
        // box, rotation and spread changes still go through layoutDocumentView.
        if !zoomOnly || columns.sizes.count != count { measureColumns() }
        if autoScales { scale = adjustedScale(scaleFactorForSizeToFit) }
        let stops = layoutMode.pageStops(pageCount: count, displaysAsBook: displaysAsBook)
        let selected = stops.stop(for: index)
        let m = margins
        let vertical = !horizontal
        var cursor: CGFloat = 0
        var across: CGFloat = 0
        frames.removeAll(keepingCapacity: true)
        let gap = m.left + m.right
        let rows = layoutMode.isContinuous || stops.count == 0 ? 0..<stops.count : selected..<(selected + 1)
        for number in rows {
            let stop = horizontal && displaysRTL ? stops.count - number - 1 : number
            guard let range = stops.pages(inRow: stop) else { continue }
            let pages = row(range)
            let extent = rowExtent(pages)
            let width = (horizontal ? (pages.first?.1.width ?? 0) + gap : extent.width) * scale
            let height = extent.height * scale
            let top = (vertical ? cursor : 0) + height / 2
            var x = (vertical ? 0 : cursor) + m.left * scale
            if !layoutMode.isContinuous { x += gap * scale / 2 }
            for (position, pair) in pages.enumerated() {
                let (i, size) = pair
                let w = size.width * scale, h = size.height * scale
                if fixedSpread && alignsPagesAtSpine {
                    let spine = (m.left + columns.widest) * scale
                    let onLeft = position == 0
                    x = spine - (pages.count == 1 ? w / 2 : (onLeft ? w : 0))
                } else if fixedSpread {
                    let column: CGFloat = pages.count == 1 ? 0.5 : CGFloat(displaysRTL ? 1 - position : position)
                    let middle = (column + 0.5) * columns.widest + column * gap + m.left
                    x = (displaysRTL ? width - middle * scale : middle * scale) - w / 2
                } else if vertical && layoutMode.isContinuous && pages.count == 1 {
                    x += (columns.widest - size.width) * scale / 2
                }
                frames[i] = CGRect(x: x, y: top - h / 2, width: w, height: h)
                x += w + (gap - 1) * scale
            }
            cursor += vertical ? height : width
            across = max(across, vertical ? width : height)
        }
        let extent = CGSize(width: max(viewport.width, vertical ? across : cursor),
                            height: max(viewport.height, vertical ? cursor : across))
        let dx = vertical ? (extent.width - across) / 2 : 0
        for i in Array(frames.keys) {
            guard let frame = frames[i] else { continue }
            let dy = horizontal || !layoutMode.isContinuous ? extent.height / 2 - frame.midY : 0
            frames[i] = frame.offsetBy(dx: dx, dy: dy)
        }
        canvas.frame = CGRect(origin: .zero, size: extent)
        #if !os(macOS)
        scroll.contentSize = extent
        scroll.isScrollEnabled = paging == nil || extent.width > viewport.width || extent.height > viewport.height
        #endif
        if let origin {
            move(to: origin)
        } else if let oldOrigin, let oldPageFrame, oldPageFrame == frames[index],
                  oldExtent == extent, oldScale == scale {
            move(to: oldOrigin)
        } else if let center, let page = center.page, let point = canvasPoint(center.point, on: page) {
            move(to: CGPoint(x: point.x - viewport.width / 2, y: point.y - viewport.height / 2))
        } else if let target = frames[index] {
            move(to: CGPoint(x: target.minX - m.left * scale, y: target.minY - m.top * scale))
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
        refreshVisible(reusingScreenRevisions: true)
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

    private func refreshVisible(reusingScreenRevisions: Bool = false) {
        if surface.frame != viewport {
            surface.frame = viewport
            surface.bounds = viewport
            surface.invalidate(viewport)
        }
        postSurface.frame = viewport
        postSurface.bounds = viewport
        let old = visiblePages
        visiblePages = frames.keys.filter { frames[$0]!.intersects(viewport) }.sorted().compactMap { document?.page(at: $0) }
        updateMetal(reusingScreenRevisions: reusingScreenRevisions)
        updateOverlays()
        invalidateHighlights()
        #if os(macOS)
        refreshLinkHover()
        #endif
        if visiblePages != old {
            detectedLinks = detectedLinks.filter { visiblePages.contains($0.key) }
            post(.PDFViewVisiblePagesChanged)
        }
    }

    private func updatePaper() {
        #if os(macOS)
        surface.updatePaper(visiblePages.compactMap { page in
            guard let index = document?.index(for: page) else { return nil }
            return frames[index]
        }, shadows: pageShadowsEnabled)
        #endif
    }

    private func updateMetal(reusingScreenRevisions: Bool = false) {
        defer { updatePaper() }
        if reusingScreenRevisions {
            screenRevisions = screenRevisions.filter { visiblePages.contains($0.key) }
        } else {
            screenRevisions.removeAll(keepingCapacity: true)
        }
        guard let window, let document, let reference = document.documentRef,
              !viewport.isEmpty, let first = visiblePages.first, let base = first.screenBase else { metalSurface?.reset(); return }
        #if os(macOS)
        let nativeScale = window.backingScaleFactor
        #else
        let nativeScale = window.screen.scale
        #endif
        let density = ScreenPage.density(nativeScale, for: viewport.size)
        let size = CGSize(width: (viewport.width * density).rounded(), height: (viewport.height * density).rounded())
        guard size.width > 0, size.height > 0 else { metalSurface?.reset(); return }
        var pages = [ScreenPage]()
        for page in visiblePages {
            let index = document.index(for: page)
            guard let frame = frames[index] else { continue }
            // Only scroll callbacks reuse the serialized live marks. Explicit
            // annotation, document and layout updates redraw from the live page.
            let snapshot = screenRevisions[page] ?? (try? page.screenRevision())
            if let snapshot { screenRevisions[page] = snapshot }
            guard var item = ScreenPage(page: page, number: index + 1, box: displayBox, frame: frame,
                                        viewport: viewport, density: density, snapshot: snapshot) else { continue }
            if linkRegionDisplay != .hidden {
                item.linkRegions = page.annotations.filter { $0.type == "Link" }.enumerated().compactMap { index, annotation in
                    guard annotation.shouldDisplay, let region = normalizedLinkBounds(annotation.bounds, on: page)
                    else { return nil }
                    let title = linkRegionDisplay == .destinations ? linkRegionTitle?(annotation, document) : nil
                    let selection = annotation === selectedLinkRegion ? linkRegionSelection : .none
                    return ScreenLinkRegion(rect: region, title: title, density: density,
                                            selection: selection, annotationIndex: index)
                }
            }
            pages.append(item)
        }
        guard !pages.isEmpty else { metalSurface?.reset(); return }
        if metalSurface == nil, let device = MTLCreateSystemDefaultDevice() {
            let view = PDFMetalSurface(device: device)
            view.changed = { [weak self] in
                guard let self else { return }
                self.updatePaper()
                self.surface.invalidate(self.viewport)
            }
            #if os(macOS)
            canvas.addSubview(view, positioned: .below, relativeTo: selectionSurface)
            #else
            canvas.insertSubview(view, belowSubview: selectionSurface)
            #endif
            metalSurface = view
        }
        metalSurface?.frame = viewport
        updateLinkOverlays(redraw: false)
        // Task inherits the display options. Each option change resets the
        // document renderer so an old scene cannot satisfy a new sampling mode.
        func submit() {
            metalSurface?.update(document: reference, base: base, pages: pages, size: size,
                                 continuousColumn: layoutMode == .singlePageContinuous && !horizontal) { number in
                guard self.layoutMode == .singlePageContinuous, !self.horizontal,
                      let frame = self.frames[number - 1], !frame.intersects(self.viewport),
                      let page = document.page(at: number - 1), page.screenBase?.document === base.document else {
                    return nil
                }
                return ScreenPage(page: page, number: number, box: self.displayBox,
                                  frame: frame, viewport: frame, density: density)
            }
        }
        PDFPageDrawing.$imageQuality.withValue(interpolationQuality.sampling) {
            #if os(macOS)
            PDFPageDrawing.$shouldAntiAlias.withValue(shouldAntiAlias) {
                PDFPageDrawing.$greekingThreshold.withValue(greekingThreshold) { submit() }
            }
            #else
            submit()
            #endif
        }
    }

    private func normalizedLinkBounds(_ bounds: CGRect, on page: PDFPage) -> CGRect? {
        guard let document, let frame = frames[document.index(for: page)], let map = matrix(page) else { return nil }
        let area = bounds.applying(map).intersection(frame)
        guard !area.isEmpty, !frame.isEmpty else { return nil }
        return CGRect(x: (area.minX - frame.minX) / frame.width, y: (area.minY - frame.minY) / frame.height,
                      width: area.width / frame.width, height: area.height / frame.height)
    }

    private func updateLinkOverlays(redraw: Bool = true) {
        guard let metalSurface else { return }
        guard linkRegionDisplay != .hidden, let document, let window else {
            metalSurface.setLinkOverlays(ScreenLinkOverlays(), redraw: redraw)
            return
        }
        #if os(macOS)
        let nativeScale = window.backingScaleFactor
        #else
        let nativeScale = window.screen.scale
        #endif
        let density = ScreenPage.density(nativeScale, for: viewport.size)
        let replacement = linkRegionMove.flatMap { move -> ScreenLinkOverlays.Replacement? in
            guard let rect = normalizedLinkBounds(move.bounds, on: move.page) else { return nil }
            return .init(page: move.pageIndex + 1, annotationIndex: move.annotationIndex, rect: rect)
        }
        let drafts = draftLinkRegions.compactMap { draft -> ScreenLinkOverlays.Draft? in
            guard let rect = normalizedLinkBounds(draft.bounds, on: draft.page) else { return nil }
            return .init(page: document.index(for: draft.page) + 1,
                         region: ScreenLinkRegion(rect: rect, title: draft.title, density: density,
                                                  selection: draft.resizeHandles ? .resize : .outline))
        }
        metalSurface.setLinkOverlays(.init(replacement: replacement, drafts: drafts), redraw: redraw)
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
        guard let document, let i = layoutMode.pageStops(pageCount: document.pageCount,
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
        if zoom.isFinite && zoom > 0 && zoom != kPDFDestinationUnspecifiedValue && zoom != scale { scaleFactor = zoom }
        if !layoutMode.isContinuous || frames[index] == nil { layoutDocumentView() }
        guard let frame = frames[index] else { return }
        positioning = true
        let origin = CGPoint(x: frame.minX - margins.left * scale, y: frame.minY - margins.top * scale)
        move(to: point.flatMap { canvasPoint($0, on: page) } ?? origin)
        positioning = false
        refreshVisible()
        if changed { post(.PDFViewPageChanged) }
        post(.PDFViewChangedHistory)
    }

    open func go(to page: PDFPage) { navigate(page, point: nil) }
    open func go(to destination: PDFDestination) {
        guard let page = destination.page else { return }
        let point = destination.point
        let omitted = kPDFDestinationUnspecifiedValue
        guard point.x.isFinite, point.y.isFinite else { return }
        // Resolve XYZ in page space before applying rotation or changing zoom.
        // A missing x can be the vertical scroll axis on a quarter-turned page.
        let prior = currentDestination?.point ?? CGPoint(x: page.bounds(for: displayBox).minX,
                                                       y: page.bounds(for: displayBox).maxY)
        let landing = CGPoint(x: point.x == omitted ? prior.x : point.x,
                              y: point.y == omitted ? prior.y : point.y)
        navigate(page, point: landing, zoom: destination.zoom)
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
    @objc open func zoomIn(_ sender: Any?) { scaleFactor = scale * 1.1892 }
    @objc open func zoomOut(_ sender: Any?) { scaleFactor = scale / 1.1892 }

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
        case .find: delegate?.pdfViewPerformFind?(self)
        case .goToPage: delegate?.pdfViewPerformGo?(toPage: self)
        #if os(macOS)
        case .print:
            if document?.allowsPrinting == false { post(.PDFViewPrintPermission) }
            else { delegate?.pdfViewPerformPrint?(self) }
        #endif
        default: break
        }
    }

    /// Detect web links on demand without changing page annotations or saved data.
    public var enableDataDetectors = false {
        didSet {
            guard !enableDataDetectors else { return }
            detectedLinks.removeAll()
        }
    }

    private struct WebLinks {
        let source: PDFPageRef
        let matches: [NSTextCheckingResult]
        var targets = [NSRange: PDFAnnotation]()
    }
    private var detectedLinks = [PDFPage: WebLinks]()
    private static let webDetector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue)

    private func detectedLink(on page: PDFPage, at point: CGPoint) -> PDFAnnotation? {
        guard enableDataDetectors, page.displaysAnnotations, document?.allowsCopying == true,
              visiblePages.contains(page), let source = page.pageRef else { return nil }
        if detectedLinks[page]?.source !== source {
            guard let detector = Self.webDetector, let text = page.string else { return nil }
            let matches = detector.matches(in: text, range: NSRange(location: 0, length: text.utf16.count))
                .filter { $0.url.map(PDFReadingLink.allowed) == true }
            detectedLinks[page] = WebLinks(source: source, matches: matches)
        }
        guard let matches = detectedLinks[page]?.matches, !matches.isEmpty else { return nil }
        let index = page.characterIndex(at: point)
        guard index != NSNotFound, let match = matches.first(where: { NSLocationInRange(index, $0.range) }),
              let url = match.url else { return nil }
        if let link = detectedLinks[page]?.targets[match.range] { return link }
        let link = page.temporaryLink(for: match.range, url: url)
        detectedLinks[page]?.targets[match.range] = link
        return link
    }

    private func hitTarget(on page: PDFPage, at point: CGPoint) -> PDFAnnotation? {
        page.annotation(at: point) ?? detectedLink(on: page, at: point)
    }

    open func areaOfInterest(for cursorLocation: CGPoint) -> PDFAreaOfInterest {
        guard bounds.contains(cursorLocation), let page = page(for: cursorLocation, nearest: false) else { return [] }
        let p = convert(cursorLocation, to: page)
        var area = page.areas(at: .init(x: p.x, y: p.y))
        if area.contains(.textArea), !area.contains(.annotationArea), detectedLink(on: page, at: p) != nil {
            area.formUnion([.annotationArea, .linkArea])
        }
        return area
    }

    #if os(macOS)
    private func showLinkHover(in frame: CGRect) {
        guard linkHoverSurface.frame != frame else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        linkHoverSurface.frame = frame
        CATransaction.commit()
    }

    @objc private func clearLinkHover(_ notification: Notification? = nil) {
        showLinkHover(in: .zero)
    }

    private func refreshLinkHover(at windowPoint: CGPoint? = nil) {
        guard showsLinkHover else { return }
        guard let window, window.isKeyWindow, !isHiddenOrHasHiddenAncestor, !isInMarkupMode else {
            clearLinkHover()
            return
        }
        let location = windowPoint ?? window.mouseLocationOutsideOfEventStream
        let point = convert(location, from: nil as NSView?)
        let clip = scroll.contentView
        guard visibleRect.contains(point), clip.visibleRect.contains(clip.convert(location, from: nil)),
              let page = page(for: point, nearest: false), page.displaysAnnotations,
              let link = hitTarget(on: page, at: convert(point, to: page)),
              link.type == "Link", link.shouldDisplay, link.action != nil, let map = matrix(page) else {
            clearLinkHover()
            return
        }
        let bounds = link.bounds.intersection(page.bounds(for: displayBox))
        showLinkHover(in: bounds.isEmpty ? .zero : bounds.applying(map))
    }

    open override func mouseEntered(with event: NSEvent) {
        if event.trackingArea === linkHoverTracking { refreshLinkHover(at: event.locationInWindow) }
        super.mouseEntered(with: event)
    }

    open override func mouseMoved(with event: NSEvent) {
        refreshLinkHover(at: event.locationInWindow)
        super.mouseMoved(with: event)
    }

    open override func mouseExited(with event: NSEvent) {
        if event.trackingArea === linkHoverTracking { clearLinkHover() }
        super.mouseExited(with: event)
    }

    open func areaOfInterest(forMouse event: NSEvent) -> PDFAreaOfInterest {
        areaOfInterest(for: convert(event.locationInWindow, from: nil as NSView?))
    }

    open func setCursorFor(_ area: PDFAreaOfInterest) {
        if area.contains(.popupArea) { NSCursor.arrow.set() }
        else if area.contains(.iconArea) { NSCursor.openHand.set() }
        else if !area.isDisjoint(with: [.linkArea, .controlArea, .imageArea]) { NSCursor.pointingHand.set() }
        else if !area.isDisjoint(with: [.textArea, .textFieldArea]) { NSCursor.iBeam.set() }
        else { NSCursor.arrow.set() }
    }
    #else
    open func areaOfInterest(forMouse event: UIEvent) -> PDFAreaOfInterest {
        guard let touch = event.allTouches?.first(where: { $0.view?.isDescendant(of: self) == true }) else { return [] }
        return areaOfInterest(for: touch.location(in: self))
    }
    #endif

    private var selectionAnchor: (PDFPage, CGPoint, PDFSelectionGranularity)?

    private func reportHit(_ name: Notification.Name, mark: PDFAnnotation, page: PDFPage) -> Bool {
        guard let document, page.document === document else { return false }
        let detectedRange = detectedLinks[page]?.targets.first { $0.value === mark }?.key
        NotificationCenter.default.post(name: name, object: self,
                                        userInfo: ["PDFAnnotation": mark, "PDFPage": page])
        if let detectedRange {
            guard let links = detectedLinks[page], links.source === page.pageRef,
                  links.targets[detectedRange] === mark,
                  let url = links.matches.first(where: { $0.range == detectedRange })?.url,
                  mark.url == url else { return false }
        }
        // Observers can synchronously close the document or remove the target.
        return self.document === document && page.document === document && mark.page === page
            && page.displaysAnnotations && mark.shouldDisplay && !isInMarkupMode
    }

    private func canActivate(_ mark: PDFAnnotation) -> Bool {
        mark.action != nil && (mark.type == "Link" ||
            (mark.type == "Widget" && mark.widgetControlType == .pushButtonControl && !mark.isReadOnly))
    }

    private func activate(at location: CGPoint, clicks: Int) {
        guard !isInMarkupMode, let page = page(for: location, nearest: false) else { return }
        let point = convert(location, to: page)
        if page.displaysAnnotations, let annotation = hitTarget(on: page, at: point), annotation.shouldDisplay {
            guard reportHit(.PDFViewAnnotationWillHit, mark: annotation, page: page) else { return }
            #if os(macOS)
            pendingHit = annotation
            if canActivate(annotation) {
                pressed = annotation
                updatePress(annotation, inside: true)
                return
            }
            #else
            guard reportHit(.PDFViewAnnotationHit, mark: annotation, page: page) else { return }
            if canActivate(annotation), let action = annotation.action {
                perform(action)
                return
            }
            #endif
        }
        if document?.allowsCopying == true {
            let granularity: PDFSelectionGranularity = clicks >= 3 ? .line : (clicks == 2 ? .word : .character)
            selectionAnchor = (page, point, granularity)
            switch granularity {
            case .line: currentSelection = page.selectionForLine(at: point)
            case .word: currentSelection = page.selectionForWord(at: point)
            case .character: clearSelection()
            }
        }
    }

    private func extendSelection(to point: CGPoint) {
        guard !isInMarkupMode, let (first, start, granularity) = selectionAnchor,
              let page = page(for: point, nearest: true), let document, document.allowsCopying else { return }
        currentSelection = document.selection(from: first, at: start, to: page, at: convert(point, to: page),
                                              with: granularity)
    }

    #if os(macOS)
    open override var acceptsFirstResponder: Bool { true }

    open override func printView(_ sender: Any?) {
        print(with: .shared, autoRotate: true)
    }

    open func print(with printInfo: NSPrintInfo, autoRotate: Bool) {
        print(with: printInfo, autoRotate: autoRotate, pageScaling: .pageScaleNone)
    }

    open func print(with printInfo: NSPrintInfo, autoRotate: Bool, pageScaling: PDFPrintScalingMode) {
        guard let document else { return }
        guard document.allowsPrinting else { post(.PDFViewPrintPermission); return }
        guard let operation = document.printOperation(for: printInfo, scalingMode: pageScaling,
                                                      autoRotate: autoRotate) else { return }
        if let title = delegate?.pdfViewPrintJobTitle?(self) { operation.jobTitle = title }
        guard document === self.document else { return }
        operation.printPanel.options.insert(.showsPageRange)
        operation.run()
    }

    @available(macOS, deprecated: 10.12, message: "Use document?.unlock(withPassword:) instead")
    @IBAction open func takePasswordFrom(_ sender: Any) {
        guard let field = sender as? NSControl else { return }
        document?.unlock(withPassword: field.stringValue)
    }

    @available(macOS, deprecated: 10.12, message: "Set backgroundColor directly")
    @IBAction open func takeBackgroundColorFrom(_ sender: Any) {
        if let well = sender as? NSColorWell { backgroundColor = well.color }
        else if let panel = sender as? NSColorPanel { backgroundColor = panel.color }
    }

    private var registeredFileDrop = false
    public var acceptsDraggedFiles = false {
        didSet {
            guard oldValue != acceptsDraggedFiles else { return }
            let types = registeredDraggedTypes
            if acceptsDraggedFiles {
                registeredFileDrop = !types.contains(.fileURL)
                if registeredFileDrop { registerForDraggedTypes(types + [.fileURL]) }
            } else if registeredFileDrop {
                unregisterDraggedTypes()
                let remaining = types.filter { $0 != .fileURL }
                if !remaining.isEmpty { registerForDraggedTypes(remaining) }
                registeredFileDrop = false
            }
        }
    }

    @available(macOS, deprecated: 10.13, renamed: "acceptsDraggedFiles")
    public var allowsDragging: Bool {
        get { acceptsDraggedFiles }
        set { acceptsDraggedFiles = newValue }
    }

    private func droppedPDF(_ sender: NSDraggingInfo) -> URL? {
        guard acceptsDraggedFiles, sender.draggingSourceOperationMask.contains(.copy),
              let items = sender.draggingPasteboard.pasteboardItems, items.count == 1,
              let value = items[0].string(forType: .fileURL),
              let url = URL(string: value), url.isFileURL,
              url.pathExtension.lowercased() == "pdf" else { return nil }
        return url
    }

    open override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        droppedPDF(sender) == nil ? [] : .copy
    }

    open override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
        draggingEntered(sender)
    }

    open override func prepareForDragOperation(_ sender: NSDraggingInfo) -> Bool {
        droppedPDF(sender) != nil
    }

    open override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        guard let url = droppedPDF(sender), let replacement = PDFDocument(url: url) else { return false }
        document = replacement
        return true
    }

    private var pendingHit: PDFAnnotation?
    private var pressed: PDFAnnotation?

    private func updatePress(_ mark: PDFAnnotation, inside: Bool) {
        guard mark.isHighlighted != inside else { return }
        mark.isHighlighted = inside
        if let page = mark.page, page.document === document, let frame = frames[document?.index(for: page) ?? -1] {
            updateMetal()
            surface.invalidate(frame)
        }
    }

    private func cancelPress() {
        if let pressed { updatePress(pressed, inside: false) }
        pressed = nil
        pendingHit = nil
    }

    private func insidePress(_ mark: PDFAnnotation, event: NSEvent) -> Bool {
        let location = convert(event.locationInWindow, from: nil as NSView?)
        guard !isInMarkupMode, bounds.contains(location), let page = page(for: location, nearest: false),
              mark.page === page, page.displaysAnnotations, mark.shouldDisplay else { return false }
        return hitTarget(on: page, at: convert(location, to: page)) === mark
    }

    open override func mouseDown(with event: NSEvent) {
        cancelPress()
        selectionAnchor = nil
        window?.makeFirstResponder(self)
        activate(at: convert(event.locationInWindow, from: nil as NSView?), clicks: event.clickCount)
    }

    open override func mouseDragged(with event: NSEvent) {
        if let pressed {
            updatePress(pressed, inside: insidePress(pressed, event: event))
            return
        }
        guard selectionAnchor != nil else { return }
        canvas.autoscroll(with: event)
        extendSelection(to: convert(event.locationInWindow, from: nil as NSView?))
    }

    open override func mouseUp(with event: NSEvent) {
        selectionAnchor = nil
        let target = pendingHit
        let actionable = pressed != nil
        cancelPress()
        guard let target, let page = target.page, insidePress(target, event: event),
              reportHit(.PDFViewAnnotationHit, mark: target, page: page) else { return }
        if actionable, canActivate(target), let action = target.action { perform(action) }
    }
    #else
    @_spi(PDFRendering) public func prioritizeTextSelection(over gesture: UIGestureRecognizer) {
        gesture.require(toFail: textSelectionPress)
    }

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
            selectionAnchor = (page, start, .word)
        case .changed: extendSelection(to: point)
        default: selectionAnchor = nil
        }
    }
    #endif

    public var currentSelection: PDFSelection? {
        didSet {
            invalidateHighlights()
            post(.PDFViewSelectionChanged)
        }
    }
    public var highlightedSelections: [PDFSelection]? { didSet { invalidateHighlights() } }
    open func setCurrentSelection(_ selection: PDFSelection?, animate: Bool) {
        currentSelection = selection?.copy() as? PDFSelection
    }
    open func clearSelection() { currentSelection = nil }
    @objc open func scrollSelectionToVisible(_ sender: Any?) { if let selection = currentSelection { go(to: selection) } }
    #if os(macOS)
    open override func selectAll(_ sender: Any?) { currentSelection = document?.selectionForEntireDocument }
    @objc open func copy(_ sender: Any?) {
        guard let document else { return }
        guard document.allowsCopying else { post(.PDFViewCopyPermission); return }
        guard let string = currentSelection?.string else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(string, forType: .string)
    }
    #else
    open override func selectAll(_ sender: Any?) { currentSelection = document?.selectionForEntireDocument }
    open override func copy(_ sender: Any?) {
        guard let document else { return }
        guard document.allowsCopying else { post(.PDFViewCopyPermission); return }
        guard let string = currentSelection?.string else { return }
        UIPasteboard.general.string = string
    }
    #endif

    @_spi(PDFRendering) public func finishAfterAnnotationPresentation(on page: PDFPage, _ completion: @escaping () -> Void) {
        guard let document, page.document === document else { return }
        metalSurface?.finishAfterPresentation(of: document.index(for: page) + 1, completion)
    }

    open func annotationsChanged(on page: PDFPage) {
        guard let document, page.document === document else { return }
        updateMetal()
        if let frame = frames[document.index(for: page)] { surface.invalidate(frame) }
        NotificationCenter.default.post(name: .thumbnailPageChanged, object: self, userInfo: ["page": page])
    }

    #if os(macOS)
    open func draw(_ page: PDFPage) {
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        drawContent(page, to: context)
    }

    @objc(drawPagePost:) open func drawPagePost(_ page: PDFPage) {
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        drawHighlights(page, to: context)
    }
    #endif

    open func draw(_ page: PDFPage, to context: CGContext) {
        #if os(macOS)
        if type(of: self) != PDFView.self {
            return PDFPageDrawing.withCurrentContext(context) { draw(page) }
        }
        #endif
        drawContent(page, to: context)
    }

    private func drawContent(_ page: PDFPage, to context: CGContext) {
        PDFPageDrawing.$imageQuality.withValue(interpolationQuality.sampling) {
            #if os(macOS)
            PDFPageDrawing.$shouldAntiAlias.withValue(shouldAntiAlias) {
                PDFPageDrawing.$greekingThreshold.withValue(greekingThreshold) {
                    page.draw(with: displayBox, to: context)
                }
            }
            #else
            page.draw(with: displayBox, to: context)
            #endif
        }
    }

    /// Post-page content uses view coordinates, including the current scroll offset.
    @objc(drawPagePost:toContext:) open func drawPagePost(_ page: PDFPage, to context: CGContext) {
        #if os(macOS)
        if type(of: self) != PDFView.self {
            return PDFPageDrawing.withCurrentContext(context) { drawPagePost(page) }
        }
        #endif
        drawHighlights(page, to: context)
    }

    private func selections(on page: PDFPage) -> [PDFSelection] {
        #if os(iOS)
        let found = searchSession?.results.highlights(on: page) ?? []
        #else
        let found = [PDFSelection]()
        #endif
        return found + (highlightedSelections ?? []) + (currentSelection.map { [$0] } ?? [])
    }

    private func invalidateHighlights() {
        if usesCompatibilityPostDrawing {
            postSurface.invalidate(viewport)
            return
        }
        guard !selectionUpdateQueued else { return }
        selectionUpdateQueued = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.selectionUpdateQueued = false
            self.updateMetalHighlights()
        }
    }

    private func clearMetalHighlight() {
        let layer: CALayer? = selectionSurface.layer
        layer?.contents = nil
    }

    private struct Highlight {
        let path: [PathElement2D]
        let ink: SRGBA
        let clip: CGRect
        let bounds: CGRect
    }

    private func highlights(on page: PDFPage, clippedTo clip: CGRect,
                            project: (Point2D) throws -> Point2D) -> [Highlight] {
        guard !clip.isEmpty, let sRGB = CGColorSpace(name: CGColorSpace.sRGB) else { return [] }
        return selections(on: page).compactMap { selection in
            let fill = selection.color ?? PDFAnnotationColor.systemBlue.withAlphaComponent(0.3)
            guard let rgb = fill.cgColor.converted(to: sRGB, intent: .defaultIntent, options: nil)?.components,
                  rgb.count == 4, rgb[3] > 0,
                  let ink = try? SRGBA(rgb[0], rgb[1], rgb[2], rgb[3]) else { return nil }
            var path: [PathElement2D] = []
            var bounds: CGRect = .null
            for quad in selection.highlightQuads(on: page) {
                guard let points = try? quad.vertices.map(project), let first = points.first else { continue }
                let left = points.reduce(first.x) { min($0, $1.x) }, right = points.reduce(first.x) { max($0, $1.x) }
                let top = points.reduce(first.y) { min($0, $1.y) }, bottom = points.reduce(first.y) { max($0, $1.y) }
                let region = CGRect(x: left, y: top, width: right - left, height: bottom - top).intersection(clip)
                guard !region.isEmpty else { continue }
                bounds = bounds.union(region)
                path.append(.move(first))
                path.append(contentsOf: points.dropFirst().map(PathElement2D.line))
                path.append(.close)
            }
            return path.isEmpty ? nil : Highlight(path: path, ink: ink, clip: clip, bounds: bounds)
        }
    }

    private static func rasterHighlights(_ highlights: [Highlight], scale: CGFloat, yUp: Bool)
        throws -> (image: CGImage, frame: CGRect, density: CGFloat)? {
        let area = highlights.reduce(CGRect.null) { $0.union($1.bounds) }
        guard !area.isEmpty, !area.isInfinite else { return nil }
        let density = min(scale, 4094 / max(area.width, area.height))
        let left = floor(area.minX * density), low = floor(area.minY * density)
        let right = ceil(area.maxX * density), high = ceil(area.maxY * density)
        let width = right - left, height = high - low
        guard (1...4096).contains(width), (1...4096).contains(height) else { return nil }
        let frame = CGRect(x: left / density, y: low / density, width: width / density, height: height / density)

        let recorder = try MVGRecorder(bounds: PDFGeometry.rect(area), resources: selectionResources.get())
        for highlight in highlights {
            let clip = PathBuffer2D()
            clip.rectangle(try PDFGeometry.rect(highlight.clip.intersection(frame)))
            try recorder.save()
            try recorder.clip(clip.elements, rule: .nonZero)
            try recorder.draw(path: highlight.path, paint: GraphicsCore.Paint(fill: .solid(highlight.ink)))
            try recorder.restore()
        }
        let transform = Affine2D(a: density, b: 0, c: 0, d: yUp ? -density : density,
                                 tx: -left, ty: yUp ? high : -low)
        let pixels = try PDFMetalDocument.rasterArtwork(recorder.finish(), pageToPixels: transform,
                                                       width: Int(width), height: Int(height))
        return (try PDFPlatformImage.make(pixels, interpolate: false), frame, density)
    }

    private func updateMetalHighlights() {
        guard let window, let document, !viewport.isEmpty else {
            clearMetalHighlight()
            return
        }
        let artwork = visiblePages.flatMap { page -> [Highlight] in
            guard let frame = frames[document.index(for: page)], let matrix = matrix(page),
                  let map = try? PDFGeometry.transform(matrix) else { return [] }
            return highlights(on: page, clippedTo: frame.intersection(viewport)) {
                try Geometry64.apply(map, to: $0)
            }
        }
        #if os(macOS)
        let nativeScale = window.backingScaleFactor
        #else
        let nativeScale = window.screen.scale
        #endif
        guard let tile = try? Self.rasterHighlights(artwork, scale: nativeScale, yUp: false) else {
            clearMetalHighlight()
            return
        }

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        selectionSurface.frame = tile.frame
        let layer: CALayer? = selectionSurface.layer
        layer?.contents = tile.image
        layer?.contentsScale = tile.density
    }

    private func drawHighlights(_ page: PDFPage, to context: CGContext) {
        guard let map = try? PDFGeometry.transform(context.userSpaceToDeviceSpaceTransform),
              let inverse = try? PDFGeometry.transform(Geometry64.inverse(map)) else { return }

        // Preserve the caller's clip and compositing state. Project into device
        // pixels once so scaled, flipped and rotated contexts share the screen rasterizer.
        context.saveGState()
        defer { context.restoreGState() }
        context.concatenate(inverse)
        context.interpolationQuality = .none
        let clip = context.boundingBoxOfClipPath.integral
        for highlight in highlights(on: page, clippedTo: clip, project: {
            let point = convert(CGPoint(x: $0.x, y: $0.y), from: page)
            return try Geometry64.apply(map, to: Point2D(x: point.x, y: point.y))
        }) {
            // Composite each selection separately so the caller's opacity also
            // applies separately where highlighted and current selections overlap.
            if let tile = try? Self.rasterHighlights([highlight], scale: 1, yUp: true) {
                context.draw(tile.image, in: tile.frame)
            }
        }
    }

    fileprivate func paint(_ dirty: CGRect, _ context: CGContext, postOnly: Bool) {
        guard let document else { return }
        for page in visiblePages {
            guard let frame = frames[document.index(for: page)] else { continue }
            let footprint = pageShadowsEnabled ? frame.insetBy(dx: -6, dy: -6) : frame
            guard footprint.intersects(dirty) else { continue }
            #if os(macOS)
            // A direct bitmap draw has neither the paper layers nor the Metal
            // drawable. Composite it once on the base surface.
            let bitmap = window == nil && context.data != nil
            if postOnly ? bitmap : !bitmap { continue }
            #endif
            context.saveGState()
            context.clip(to: dirty)
            if !postOnly {
                context.saveGState()
                if pageShadowsEnabled {
                    context.setShadow(offset: CGSize(width: 0, height: 1), blur: 3,
                                      color: CGColor(gray: 0, alpha: 0.35))
                }
                context.setFillColor(gray: 1, alpha: 1)
                context.fill(frame)
                context.restoreGState()
                #if os(macOS)
                context.saveGState()
                context.clip(to: frame)
                context.translateBy(x: frame.minX, y: frame.maxY)
                context.scaleBy(x: scale, y: -scale)
                draw(page, to: context)
                context.restoreGState()
                #else
                context.restoreGState()
                continue
                #endif
            }
            context.clip(to: frame)
            let origin = canvas.convert(CGPoint.zero, from: self)
            let x = canvas.convert(CGPoint(x: 1, y: 0), from: self)
            let y = canvas.convert(CGPoint(x: 0, y: 1), from: self)
            context.concatenate(CGAffineTransform(a: x.x - origin.x, b: x.y - origin.y,
                c: y.x - origin.x, d: y.y - origin.y, tx: origin.x, ty: origin.y))
            drawPagePost(page, to: context)
            context.restoreGState()
        }
    }
}
