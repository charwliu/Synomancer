import Foundation
import PDFKit
import SwiftUI
#if os(macOS)
import AppKit
#else
import UIKit
#endif

enum ReaderPDFPageLookup: Equatable {
    case page(Int)
    case matches([Int])
    case invalid

    static func resolve(_ input: String, labels: [String?], physicalOnly: Bool = false) -> Self {
        let query = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return .invalid }
        if !physicalOnly {
            let exact = labels.indices.filter { labels[$0] == query }
            let matches = exact.isEmpty
                ? labels.indices.filter { labels[$0]?.compare(query, options: .caseInsensitive) == .orderedSame }
                : exact
            if matches.count == 1, let index = matches.first { return .page(index) }
            if !matches.isEmpty { return .matches(matches) }
        }
        guard let number = Int(query), number > 0, number <= labels.count else { return .invalid }
        return .page(number - 1)
    }
}

struct ReaderPDFJumpHistory {
    enum Direction { case backward, forward }

    struct Viewport: Equatable {
        struct ScrollPosition: Equatable {
            let offset: CGPoint
            let size: CGSize
            let scale: CGFloat
            let layout: PDFDisplayMode
            let fingerprint: String

            func hasSameGeometry(as other: Self) -> Bool {
                fingerprint == other.fingerprint && layout == other.layout
                    && abs(size.width - other.size.width) < 0.001 && abs(size.height - other.size.height) < 0.001
                    && abs(scale - other.scale) < 0.001
            }

            func isNear(_ other: Self) -> Bool {
                abs(offset.x - other.offset.x) < 1 && abs(offset.y - other.offset.y) < 1
            }
        }

        let pageID: String
        let point: CGPoint?
        var scroll: ScrollPosition? = nil
        var scale: CGFloat? = nil

        func isNear(_ other: Self) -> Bool {
            guard pageID == other.pageID else { return false }
            if let scale, let otherScale = other.scale, abs(scale - otherScale) > 0.001 { return false }
            if let scroll, let otherScroll = other.scroll, scroll.hasSameGeometry(as: otherScroll) {
                return scroll.isNear(otherScroll)
            }
            guard let point, let otherPoint = other.point else { return true }
            return abs(point.x - otherPoint.x) < 1 && abs(point.y - otherPoint.y) < 1
        }
    }

    private static let limit = 100
    private var backward: [Viewport] = []
    private var forward: [Viewport] = []

    var canGoBack: Bool { !backward.isEmpty }
    var canGoForward: Bool { !forward.isEmpty }

    mutating func record(from origin: Viewport, to destination: Viewport) {
        guard !origin.isNear(destination) else { return }
        Self.append(origin, to: &backward)
        forward.removeAll()
    }

    func target(for direction: Direction) -> Viewport? {
        direction == .backward ? backward.last : forward.last
    }

    @discardableResult
    mutating func confirm(_ direction: Direction, from origin: Viewport, to target: Viewport) -> Bool {
        guard self.target(for: direction) == target else { return false }
        switch direction {
        case .backward:
            backward.removeLast()
            Self.append(origin, to: &forward)
        case .forward:
            forward.removeLast()
            Self.append(origin, to: &backward)
        }
        return true
    }

    mutating func retainPages(_ pageIDs: [String]) {
        let retained = Set(pageIDs)
        backward.removeAll { !retained.contains($0.pageID) }
        forward.removeAll { !retained.contains($0.pageID) }
    }

    private static func append(_ viewport: Viewport, to locations: inout [Viewport]) {
        if locations.count == limit { locations.removeFirst() }
        locations.append(viewport)
    }
}

@MainActor
final class ReaderPDFNavigationInput {
    private var lastAction: ContinuousClock.Instant?
    private var scrollPosition: ReaderPDFJumpHistory.Viewport.ScrollPosition?
    private var allowsPageLayoutChange = false

    func begin(at position: ReaderPDFJumpHistory.Viewport.ScrollPosition?, explicitPageChange: Bool = false) {
        let sameGeometry = position.map { scrollPosition?.hasSameGeometry(as: $0) == true } == true
        if !isRecent() || !sameGeometry { scrollPosition = position }
        allowsPageLayoutChange = explicitPageChange
        lastAction = .now
    }

    func reset() {
        lastAction = nil
        scrollPosition = nil
        allowsPageLayoutChange = false
    }

    func isRecent(allowingMomentum: Bool = false) -> Bool {
        guard let lastAction else { return false }
        return allowingMomentum || lastAction.duration(to: .now) < .milliseconds(500)
    }

    func canReportPageChange(at position: ReaderPDFJumpHistory.Viewport.ScrollPosition?,
                             allowingMomentum: Bool) -> Bool {
        guard isRecent(allowingMomentum: allowingMomentum) else { return false }
        if allowsPageLayoutChange { return true }
        guard let position else { return scrollPosition == nil }
        return scrollPosition?.hasSameGeometry(as: position) == true
    }

    func captureScroll(in view: ReaderPDFNavigationView, pageIDs: [String], fingerprint: String,
                       allowingMomentum: Bool) -> ReaderLocation? {
        guard let document = view.document, let page = view.readingFocusPage, page.document === document,
              let point = view.readingPagePoint(on: page),
              let position = view.readingScrollPosition(fingerprint: fingerprint) else { return nil }
        let index = document.index(for: page)
        guard pageIDs.indices.contains(index), consumeScroll(to: position, allowingMomentum: allowingMomentum) else { return nil }
        return ReaderLocation(pageIndex: index, pdfPageID: pageIDs[index],
                              progression: Double(index + 1) / Double(document.pageCount), pdfPagePoint: point)
    }

    func consumeScroll(to position: ReaderPDFJumpHistory.Viewport.ScrollPosition, allowingMomentum: Bool) -> Bool {
        guard isRecent(allowingMomentum: allowingMomentum), let prior = scrollPosition else { return false }
        guard prior.hasSameGeometry(as: position) else {
            scrollPosition = nil
            return false
        }
        guard !prior.isNear(position) else { return false }
        scrollPosition = position
        return true
    }
}

#if os(macOS)
private typealias ReaderPDFOCRHighlightHost = NSView
private typealias ReaderPDFNativeScrollView = NSScrollView
#else
private typealias ReaderPDFOCRHighlightHost = UIView
private typealias ReaderPDFNativeScrollView = UIScrollView
#endif

@MainActor
private final class ReaderPDFOCRHighlightView: ReaderPDFOCRHighlightHost {
    private var regions: [CGRect] = []
    private var selecting = false
    private var handles: [CGRect] = []

    func setRegions(_ regions: [CGRect], selecting: Bool, handles: [CGRect]) {
        guard self.regions != regions || self.selecting != selecting || self.handles != handles else { return }
        self.handles = handles
        self.regions = regions
        self.selecting = selecting
        #if os(macOS)
        needsDisplay = true
        #else
        setNeedsDisplay()
        #endif
    }

    #if os(macOS)
    override func hitTest(_ point: CGPoint) -> NSView? { nil }
    #endif

    override func draw(_ dirtyRect: CGRect) {
        #if os(macOS)
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        #else
        guard let context = UIGraphicsGetCurrentContext() else { return }
        #endif
        let fill = selecting ? CGColor(red: 0.15, green: 0.51, blue: 0.94, alpha: 0.24)
            : CGColor(red: 1, green: 0.77, blue: 0.12, alpha: 0.23)
        let stroke = selecting ? CGColor(red: 0.05, green: 0.39, blue: 0.85, alpha: 0.9)
            : CGColor(red: 0.8, green: 0.55, blue: 0, alpha: 0.9)
        context.setFillColor(fill)
        context.setStrokeColor(stroke)
        for rect in regions {
            context.fill(rect)
            context.stroke(rect, width: 1)
        }
        context.setFillColor(stroke)
        for handle in handles {
            context.fill(handle)
            let cap = handle.height > handle.width
                ? CGPoint(x: handle.midX, y: handle.maxY)
                : CGPoint(x: handle.maxX, y: handle.midY)
            context.fillEllipse(in: CGRect(x: cap.x - 4, y: cap.y - 4, width: 8, height: 8))
        }
    }
}

@MainActor
final class ReaderPDFNavigationView: PDFView {
    static let readingViewportDidChange = Notification.Name("ReaderPDFReadingViewportDidChange")
    typealias RecognizedWordCompletion = @MainActor (ReaderPDFOCRWordSelection?) -> Void
    typealias RecognizedWordFinder = @MainActor (PDFPage, CGPoint, @escaping RecognizedWordCompletion) -> Bool
    private final class LinkDelegate: NSObject, PDFViewDelegate {
        nonisolated func pdfViewWillClick(onLink sender: PDFView, with url: URL) {
            guard let view = sender as? ReaderPDFNavigationView, Thread.isMainThread else { return }
            MainActor.assumeIsolated { view.openWebLink(url) }
        }
    }

    var followInternalLink: ((PDFDestination) -> Void)?
    var openExternalLink: ((URL) -> Void)?
    var translateSelection: (() -> Void)?
    var readAloud: ((ReaderPDFSpeech.Origin) -> Void)?
    var addSelectionToNote: (() -> Void)?
    var canFindRecognizedWord: ((PDFPage, CGPoint) -> Bool)?
    var findRecognizedWord: RecognizedWordFinder?
    var ocrSelectionPage: ((Int) -> ReaderPDFOCRSelection.Page?)?
    var loadOCRSelectionPages: (([Int]) async throws -> Void)?
    var highlightRecognizedWord: (() -> Void)?
    var selectsReaderWords = false {
        didSet { if !selectsReaderWords { clearOCRSelection() } }
    }
    private var readerWord: ReaderPDFWordSelection?
    private var holdsReaderWord = false
    #if os(iOS)
    private var nativeMenuReadingOrigin = ReaderPDFSpeech.Origin.fromSelection
    private static let nativeReadingMenu = "NativePDFReading"
    private static let ocrWordPressMenu = "OCRWordPress"
    #endif
    private(set) var fitMode: ReaderPDFFitMode?
    private var fitNeedsUpdate = false
    private(set) var isFitting = false
    // PDFView implements the scale-factor delegate selector itself and forwards it to its delegate.
    private let linkDelegate = LinkDelegate()
    private var isAppNavigation = false
    enum ReadingRestoreResult {
        case visible, unavailable, cancelled
    }

    struct FittedDestination {
        enum Axis: Equatable {
            case both
            case width(top: CGFloat)
            case height(left: CGFloat)
        }

        let region: CGRect
        var axis: Axis = .both

        var focus: CGPoint {
            switch axis {
            case .both: CGPoint(x: region.midX, y: region.midY)
            case .width(let top): CGPoint(x: region.midX, y: top)
            case .height(let left): CGPoint(x: left, y: region.midY)
            }
        }

        var inside: CGPoint {
            let point = focus
            switch axis {
            case .both: return point
            case .width: return CGPoint(x: point.x, y: point.y - 1)
            case .height: return CGPoint(x: point.x + 1, y: point.y)
            }
        }
    }

    enum ReadingTarget {
        case page(PDFPage, region: CGRect? = nil)
        case destination(PDFDestination, page: PDFPage)
        case fitted(FittedDestination, page: PDFPage)
        case history(ReaderPDFJumpHistory.Viewport, page: PDFPage, fingerprint: String)

        var page: PDFPage {
            switch self {
            case .page(let page, _), .destination(_, let page), .fitted(_, let page), .history(_, let page, _): page
            }
        }
    }

    func readingTarget(for destination: PDFDestination, from outline: PDFOutline? = nil) -> ReadingTarget? {
        guard let document, let page = destination.page, page.document === document else { return nil }
        let authored = ReaderPDFAuthoredDestinations(document)
        let fit = if let outline {
            authored.fit(for: outline, to: page)
        } else {
            visiblePages.lazy.compactMap { authored.fit(for: destination, on: $0) }.first
        }
        if let fit, let fitted = fittedDestination(fit, on: page) { return .fitted(fitted, page: page) }
        return .destination(destination, page: page)
    }

    private func fittedDestination(_ fit: ReaderPDFAuthoredDestinations.Fit, on page: PDFPage) -> FittedDestination? {
        let visible = page.bounds(for: displayBox)
        let crop = page.bounds(for: .cropBox).intersection(visible)
        func region(_ content: Bool) -> CGRect {
            content ? ReaderPDFAuthoredDestinations.markedBounds(on: page, in: crop) ?? crop : crop
        }
        func coordinate(_ authored: CGFloat?, current: CGFloat?, limits: ClosedRange<CGFloat>, fallback: CGFloat) -> CGFloat {
            let old = current.flatMap { $0.isFinite && $0 != kPDFDestinationUnspecifiedValue ? $0 : nil }
            return min(limits.upperBound, max(limits.lowerBound, authored ?? old ?? fallback))
        }
        let target: FittedDestination
        switch fit {
        case .rectangle(let rectangle):
            target = .init(region: rectangle.intersection(visible))
        case .page(let content):
            target = .init(region: region(content))
        case .width(let top, let content):
            guard !crop.isEmpty else { return nil }
            let box = region(content)
            let y = coordinate(top, current: currentDestination?.point.y, limits: crop.minY...crop.maxY, fallback: box.maxY)
            target = .init(region: box, axis: .width(top: y))
        case .height(let left, let content):
            guard !crop.isEmpty else { return nil }
            let box = region(content)
            let x = coordinate(left, current: currentDestination?.point.x, limits: crop.minX...crop.maxX, fallback: box.minX)
            target = .init(region: box, axis: .height(left: x))
        }
        return target.region.isEmpty ? nil : target
    }

    private struct ReadingRestore {
        let id = UUID()
        let target: ReadingTarget
        let document: PDFDocument
        let canProceed: (() -> Bool)?
        let followsFit: Bool
        let finish: (ReadingRestoreResult) -> Void
    }

    private var pendingRestore: ReadingRestore?
    private var restoreTask: Task<Void, Never>?
    private var confirmedReadingPoint: (page: PDFPage, point: ReaderPDFPagePoint)?
    private var readingViewportIsActive = true
    var isRestoringReadingPage: Bool { pendingRestore != nil }
    private var observesPositionScroll = false
    private var positionUpdateScheduled = false
    private weak var positionScrollView: ReaderPDFNativeScrollView?
    private var nativeVerticalIndicator = false
    #if os(iOS)
    private var positionScrollObservations: [NSKeyValueObservation] = []
    #endif
    private var ocrCitation: [ReaderAIPDFCitation.ResolvedOCRPage] = []
    private struct OCRDrag {
        let id = UUID()
        let document: PDFDocument
        var anchor: ReaderPDFOCRSelection.Endpoint
        let anchorPoint: CGPoint?
        let preview: ReaderPDFOCRSelection?
        var point: CGPoint
        var page: Int
        var location: CGPoint
        var endpoint: ReaderPDFOCRSelection.Endpoint?
        var isTracking = true
    }

    private var ocrSelection: (document: PDFDocument, value: ReaderPDFOCRSelection)?
    private var ocrDrag: OCRDrag?
    private var ocrDragLoad: Task<Void, Never>?
    private var ocrEdgeScroll: Task<Void, Never>?
    private var recognizedWordRequest: UUID?
    private lazy var ocrHighlightView: ReaderPDFOCRHighlightView = {
        let overlay = ReaderPDFOCRHighlightView(frame: .zero)
        #if os(iOS)
        overlay.isUserInteractionEnabled = false
        overlay.backgroundColor = .clear
        #endif
        return overlay
    }()
    #if os(iOS)
    private weak var observedPinch: UIPinchGestureRecognizer?
    private var pinchStart: (pageScale: CGFloat, gestureScale: CGFloat)?
    private var pinchAnchor: (page: PDFPage, point: CGPoint)?
    private let fallbackPinch = UIPinchGestureRecognizer()
    private lazy var recognizedWordMenu = UIEditMenuInteraction(delegate: self)
    #endif

    override init(frame: CGRect) {
        super.init(frame: frame)
        delegate = linkDelegate
        NotificationCenter.default.addObserver(self, selector: #selector(updateOCRCitation),
                                               name: .PDFViewVisiblePagesChanged, object: self)
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        delegate = linkDelegate
        NotificationCenter.default.addObserver(self, selector: #selector(updateOCRCitation),
                                               name: .PDFViewVisiblePagesChanged, object: self)
    }

    var selectedReaderWord: String? {
        if let selectedOCRText { return selectedOCRText.text }
        guard let document, !document.isLocked, document.allowsCopying,
              let readerWord, readerWord.matches(currentSelection) else { return nil }
        return readerWord.text
    }

    var selectedOCRText: ReaderPDFOCRSelection? {
        guard let document, !document.isLocked, document.allowsCopying,
              ocrSelection?.document === document else { return nil }
        return ocrSelection?.value
    }

    var isSelectingOCR: Bool { ocrDrag != nil }

    private var wordNeedingMenuOverride: String? {
        guard selectedOCRText == nil, let word = selectedReaderWord, currentSelection?.string != word else { return nil }
        return word
    }

    private func isLookupTitle(_ title: String) -> Bool {
        ["Look Up", "查询", "查詢", "查找", "調べる"].contains { title.hasPrefix($0) }
    }

    func selectReaderWord(at point: CGPoint, holding: Bool = false) -> Bool {
        #if os(iOS)
        if holding, let selected = selectedOCRText, let document, let page = page(for: point, nearest: false),
           selected.contains(convert(point, to: page), on: document.index(for: page)) {
            presentOCREditMenu(at: point)
            return true
        }
        #endif
        clearOCRSelection()
        guard selectsReaderWords, !isInMarkupMode, let page = page(for: point, nearest: false) else { return false }
        let location = convert(point, to: page)
        if let annotation = page.annotation(at: location), annotation.type == "Link" || annotation.type == "Widget" {
            return false
        }
        if canFindRecognizedWord?(page, location) == true, requestRecognizedWord(on: page, at: location, holding: holding) {
            return true
        }
        if let word = ReaderPDFWordSelection.chineseWord(at: location, on: page) {
            readerWord = word
            holdsReaderWord = holding
            setCurrentSelection(word.selection, animate: false)
            return true
        }
        return false
    }

    func canSelectRecognizedWord(at point: CGPoint) -> Bool {
        guard selectsReaderWords, !isInMarkupMode, let document, !document.isLocked, document.allowsCopying,
              let page = page(for: point, nearest: false) else { return false }
        let location = convert(point, to: page)
        if let annotation = page.annotation(at: location), annotation.type == "Link" || annotation.type == "Widget" {
            return false
        }
        return canFindRecognizedWord?(page, location) == true
    }

    private func requestRecognizedWord(on page: PDFPage, at location: CGPoint, holding: Bool) -> Bool {
        guard let document, !document.isLocked, document.allowsCopying, let findRecognizedWord else { return false }
        let request = UUID()
        recognizedWordRequest = request
        holdsReaderWord = holding
        let accepted = findRecognizedWord(page, location) { [weak self, weak page] word in
            guard let self, recognizedWordRequest == request else { return }
            recognizedWordRequest = nil
            guard let page, page.document === self.document, selectsReaderWords,
                  currentPage === page || visiblePages.contains(where: { $0 === page }), let word else { return }
            readerWord = nil
            clearSelection()
            ocrCitation.removeAll()
            guard let document = self.document else { return }
            ocrSelection = (document, .init(word: word, page: document.index(for: page)))
            ocrSelectionChanged()
            presentOCREditMenu(at: convert(location, from: page), wordPress: holding)
        }
        if !accepted {
            recognizedWordRequest = nil
            holdsReaderWord = false
        }
        return accepted
    }

    func clearOCRSelection() {
        recognizedWordRequest = nil
        ocrDragLoad?.cancel()
        ocrDragLoad = nil
        ocrEdgeScroll?.cancel()
        ocrEdgeScroll = nil
        let changed = ocrSelection != nil || ocrDrag != nil
        ocrSelection = nil
        ocrDrag = nil
        #if os(iOS)
        if changed { recognizedWordMenu.dismissMenu() }
        #endif
        if changed { ocrSelectionChanged() }
    }

    func ocrDragOrigin(at point: CGPoint) -> ReaderPDFOCRSelection.Endpoint? {
        guard selectsReaderWords, !isInMarkupMode, let document, !document.isLocked, document.allowsCopying,
              let page = page(for: point, nearest: false) else { return nil }
        let location = convert(point, to: page)
        if let annotation = page.annotation(at: location), annotation.type == "Link" || annotation.type == "Widget" {
            return nil
        }
        let index = document.index(for: page)
        return ocrSelectionPage?(index)?.endpoint(on: index, at: location, requiresGlyph: true)
    }

    func beginOCRDrag(anchor: ReaderPDFOCRSelection.Endpoint, at point: CGPoint, preservingSelection: Bool = false) {
        guard selectsReaderWords, !isInMarkupMode, let document, !document.isLocked, document.allowsCopying else { return }
        let preview = preservingSelection ? selectedOCRText : nil
        clearOCRSelection()
        readerWord = nil
        ocrCitation.removeAll()
        clearSelection()
        let layout = ocrSelectionPage?(anchor.page)
        let caret = layout?.caret(for: anchor, after: preview?.end == anchor)
            ?? layout?.caret(for: anchor, after: true)
        let anchorPoint = caret.map { CGPoint(x: $0.midX, y: $0.midY) }
        ocrDrag = OCRDrag(document: document, anchor: anchor, anchorPoint: anchorPoint, preview: preview, point: point,
                          page: anchor.page, location: .zero)
        ocrSelectionChanged()
        moveOCRDrag(to: point)
        scheduleOCREdgeScroll()
    }

    func moveOCRDrag(to point: CGPoint) {
        guard var drag = ocrDrag, drag.isTracking, drag.document === document else { return }
        let clamped = CGPoint(x: max(bounds.minX + 1, min(point.x, bounds.maxX - 1)),
                              y: max(bounds.minY + 1, min(point.y, bounds.maxY - 1)))
        guard let page = page(for: clamped, nearest: true), page.document === drag.document else { return }
        drag.point = point
        drag.page = drag.document.index(for: page)
        drag.location = convert(clamped, to: page)
        ocrDrag = drag
        updateOCRDrag()
    }

    func endOCRDrag() {
        guard var drag = ocrDrag else { return }
        drag.isTracking = false
        ocrDrag = drag
        ocrEdgeScroll?.cancel()
        ocrEdgeScroll = nil
        // If the release occurred while OCR was running, finish against that exact
        // page and point after the reads complete.
        if ocrDragLoad == nil { finishOCRDrag() }
    }

    private func updateOCRDrag() {
        guard var drag = ocrDrag, drag.document === document, let ocrSelectionPage else { return }
        let indices = min(drag.anchor.page, drag.page)...max(drag.anchor.page, drag.page)
        let pages = Dictionary(uniqueKeysWithValues: indices.compactMap { index in
            ocrSelectionPage(index).map { (index, $0) }
        })
        let missing = indices.filter { pages[$0]?.complete != true }
        if !missing.isEmpty {
            drag.endpoint = nil
            ocrDrag = drag
            if ocrSelection != nil {
                ocrSelection = nil
                ocrSelectionChanged()
            }
            guard ocrDragLoad == nil else { return }
            guard let loadOCRSelectionPages else {
                finishOCRDrag()
                return
            }
            let id = drag.id
            ocrDragLoad = Task { [weak self] in
                do { try await loadOCRSelectionPages(missing) }
                catch {
                    guard let self, ocrDrag?.id == id, !Task.isCancelled else { return }
                    ocrDragLoad = nil
                    finishOCRDrag()
                    return
                }
                guard let self, ocrDrag?.id == id, !Task.isCancelled else { return }
                ocrDragLoad = nil
                updateOCRDrag()
            }
            return
        }
        ocrDragLoad?.cancel()
        ocrDragLoad = nil
        let priorAnchor = drag.anchor
        if let page = pages[priorAnchor.page], !page.lines.contains(where: { $0.id == priorAnchor.line }),
           let point = drag.anchorPoint,
           let updated = page.endpoint(on: priorAnchor.page, at: point, requiresGlyph: false) {
            drag.anchor = updated
        }
        let endpoint = pages[drag.page]?.endpoint(on: drag.page, at: drag.location, requiresGlyph: false)
        if drag.endpoint != endpoint || drag.anchor != priorAnchor {
            drag.endpoint = endpoint
            ocrDrag = drag
            if let endpoint, let selection = ReaderPDFOCRSelection(from: drag.anchor, to: endpoint, pages: pages) {
                ocrSelection = (drag.document, selection)
            } else {
                ocrSelection = nil
            }
            ocrSelectionChanged()
        } else {
            updateOCRCitation()
        }
        if !drag.isTracking { finishOCRDrag() }
    }

    private func finishOCRDrag() {
        guard let drag = ocrDrag else { return }
        ocrDrag = nil
        ocrEdgeScroll?.cancel()
        ocrEdgeScroll = nil
        ocrSelectionChanged()
        if selectedOCRText != nil { presentOCREditMenu(at: drag.point) }
    }

    private func ocrSelectionChanged() {
        updateOCRCitation()
        NotificationCenter.default.post(name: .PDFViewSelectionChanged, object: self)
    }

    private func presentOCREditMenu(at point: CGPoint, wordPress: Bool = false) {
        #if os(iOS)
        if recognizedWordMenu.view == nil { addInteraction(recognizedWordMenu) }
        let identifier = wordPress ? Self.ocrWordPressMenu as NSString : nil
        recognizedWordMenu.presentEditMenu(with: UIEditMenuConfiguration(identifier: identifier, sourcePoint: point))
        #endif
    }

    #if os(iOS)
    private func ocrHandleRects(_ selection: ReaderPDFOCRSelection)
        -> [(end: Bool, rect: CGRect)] {
        guard let document else { return [] }
        return [false, true].compactMap { after in
            let endpoint = after ? selection.end : selection.start
            guard let page = document.page(at: endpoint.page),
                  let caret = ocrSelectionPage?(endpoint.page)?.caret(for: endpoint, after: after) else { return nil }
            let rect = convert(caret, from: page).standardized
            return (after, rect.insetBy(dx: rect.width < 2 ? -1 : 0, dy: rect.height < 2 ? -1 : 0))
        }
    }

    func ocrHandle(at point: CGPoint) -> Bool? {
        guard let selection = selectedOCRText else { return nil }
        return ocrHandleRects(selection).filter { $0.rect.insetBy(dx: -17, dy: -17).contains(point) }.min {
            hypot($0.rect.midX - point.x, $0.rect.midY - point.y) < hypot($1.rect.midX - point.x, $1.rect.midY - point.y)
        }?.end
    }

    func dragOCRHandle(end: Bool, to point: CGPoint) {
        guard let selection = selectedOCRText else { return }
        beginOCRDrag(anchor: end ? selection.start : selection.end, at: point, preservingSelection: true)
    }
    #endif

    private func scheduleOCREdgeScroll() {
        guard ocrDrag?.isTracking == true else { return }
        ocrEdgeScroll = Task { [weak self] in
            var lastTurn = ContinuousClock.now
            while !Task.isCancelled {
                do { try await Task.sleep(for: .milliseconds(50)) } catch { return }
                guard let self, let drag = ocrDrag, drag.isTracking, drag.document === document else { return }
                let orientation = displayDirection
                let horizontal = orientation == .horizontal
                #if os(macOS)
                let inverted = !isFlipped
                #else
                let inverted = false
                #endif
                let value = horizontal ? drag.point.x - bounds.minX
                    : (inverted ? bounds.maxY - drag.point.y : drag.point.y - bounds.minY)
                let limit = horizontal ? bounds.width : bounds.height
                let edge = min(28, limit * 0.12)
                let direction: CGFloat = value < edge ? -1 : (value > limit - edge ? 1 : 0)
                guard direction != 0 else { continue }
                if displayMode == .singlePageContinuous || displayMode == .twoUpContinuous {
                    scrollOCRSelection(by: direction * 18, horizontally: horizontal)
                } else if lastTurn.duration(to: .now) >= .milliseconds(510) {
                    lastTurn = .now
                    if direction < 0 { goToPreviousPage(nil) }
                    else { goToNextPage(nil) }
                }
                moveOCRDrag(to: drag.point)
            }
        }
    }

    private func scrollOCRSelection(by amount: CGFloat, horizontally: Bool) {
        guard let scrollView else { return }
        #if os(macOS)
        let clip = scrollView.contentView
        let dy = clip.isFlipped ? amount : -amount
        let desired = clip.bounds.offsetBy(dx: horizontally ? amount : 0, dy: horizontally ? 0 : dy)
        clip.scroll(to: clip.constrainBoundsRect(desired).origin)
        scrollView.reflectScrolledClipView(clip)
        #else
        let inset = scrollView.adjustedContentInset
        let origin = scrollView.contentOffset
        let x = max(-inset.left, min(origin.x + amount, scrollView.contentSize.width - scrollView.bounds.width + inset.right))
        let y = max(-inset.top, min(origin.y + amount, scrollView.contentSize.height - scrollView.bounds.height + inset.bottom))
        scrollView.setContentOffset(CGPoint(x: horizontally ? x : origin.x, y: horizontally ? origin.y : y), animated: false)
        #endif
    }

    func releaseReaderWord() { holdsReaderWord = false }

    func updateReaderWord() {
        if currentSelection?.string?.isEmpty == false {
            if isSelectingOCR || (holdsReaderWord && selectedOCRText != nil) {
                clearSelection()
                return
            }
            if recognizedWordRequest == nil || !holdsReaderWord { clearOCRSelection() }
        }
        guard let readerWord, !readerWord.matches(currentSelection) else { return }
        if holdsReaderWord, selectsReaderWords, readerWord.selection.pages.first?.document === document {
            setCurrentSelection(readerWord.selection, animate: false)
        } else {
            self.readerWord = nil
        }
    }

    override func copy(_ sender: Any?) {
        guard let word = selectedReaderWord else { super.copy(sender); return }
        #if os(macOS)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(word, forType: .string)
        #else
        UIPasteboard.general.string = word
        #endif
    }

    func showOCRHighlights(_ pages: [ReaderAIPDFCitation.ResolvedOCRPage]) {
        ocrCitation = pages
        updateOCRCitation()
    }

    func showCitationText(_ selection: PDFSelection) {
        setCurrentSelection(nil, animate: false)
        selection.color = .systemYellow.withAlphaComponent(0.45)
        highlightedSelections = [selection]
    }

    func clearPassageHighlights() {
        if highlightedSelections != nil { highlightedSelections = nil }
        guard !ocrCitation.isEmpty else { return }
        ocrCitation.removeAll()
        updateOCRCitation()
    }

    @objc func updateOCRCitation() {
        let active = selectedOCRText ?? ocrDrag?.preview
        guard let host = documentView else {
            ocrHighlightView.removeFromSuperview()
            return
        }
        let rects: [CGRect]
        if let active {
            rects = ocrRects(for: active, visibleOnly: true)
        } else {
            var visible = Set(visiblePages)
            if let currentPage { visible.insert(currentPage) }
            rects = ocrCitation.filter { $0.page.document === document && visible.contains($0.page) }.flatMap { citation in
                citation.regions.map { convert($0, from: citation.page) }
            }
        }
        #if os(iOS)
        let handles = selectedOCRText.map { selection in
            ocrHandleRects(selection).map { $0.rect }.filter { $0.intersects(bounds) }
        } ?? []
        #else
        let handles: [CGRect] = []
        #endif
        let hostRects = rects.map { host.convert($0, from: self) }
        let hostHandles = handles.map { host.convert($0, from: self) }
        let frame = (hostRects + hostHandles).reduce(CGRect.null) { $0.union($1) }.insetBy(dx: -6, dy: -6)
        guard !frame.isNull, !frame.isEmpty, !frame.isInfinite else {
            ocrHighlightView.removeFromSuperview()
            return
        }
        let overlay = ocrHighlightView
        if overlay.frame != frame { overlay.frame = frame }
        if overlay.superview !== host {
            overlay.removeFromSuperview()
            #if os(macOS)
            host.addSubview(overlay, positioned: .above, relativeTo: nil)
            #else
            host.addSubview(overlay)
            #endif
        }
        overlay.setRegions(hostRects.map { overlay.convert($0, from: host) }, selecting: active != nil,
                           handles: hostHandles.map { overlay.convert($0, from: host) })
    }

    private func ocrRects(for selection: ReaderPDFOCRSelection, visibleOnly: Bool) -> [CGRect] {
        guard let document else { return [] }
        let visible = Set(visiblePages.map { document.index(for: $0) })
        return selection.fragments.flatMap { fragment -> [CGRect] in
            guard !visibleOnly || visible.contains(fragment.page) || currentPage.map({ document.index(for: $0) }) == fragment.page,
                  let page = document.page(at: fragment.page) else { return [] }
            return fragment.regions.map { convert($0, from: page) }
        }
    }

    var visibleOCRSelectionBounds: CGRect? {
        guard let selection = selectedOCRText else { return nil }
        let visible = ocrRects(for: selection, visibleOnly: true).map { $0.intersection(bounds) }.filter { !$0.isEmpty }
        return visible.first
    }

    private var offersSelectionTranslation: Bool {
        guard translateSelection != nil, let document, !document.isLocked, document.allowsCopying else { return false }
        if selectedOCRText != nil { return true }
        guard let text = currentSelection?.string else { return false }
        return !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    #if os(macOS)
    override func menu(for event: NSEvent) -> NSMenu? {
        let point = convert(event.locationInWindow, from: nil)
        let page = page(for: point, nearest: false)
        let pagePoint = page.map { convert(point, to: $0) }
        if let active = selectedOCRText, let page, let pagePoint, let document,
           active.contains(pagePoint, on: document.index(for: page)) {
            let menu = NSMenu()
            menu.autoenablesItems = false
            func add(_ title: String, action: Selector) {
                menu.addItem(withTitle: title, action: action, keyEquivalent: "").target = self
            }
            add(String(localized: "Copy"), action: #selector(copy(_:)))
            add(String(localized: "Look Up"), action: #selector(lookUpReaderWord))
            if offersSelectionTranslation { add(String(localized: "Translate Selection"), action: #selector(translateSelectedPDFText)) }
            if highlightRecognizedWord != nil { add(String(localized: "Highlight"), action: #selector(markRecognizedWord)) }
            if addSelectionToNote != nil {
                add(String(localized: "Add to Note"), action: #selector(saveSelectionToNote))
            }
            if readAloud != nil {
                addReadingAction(String(localized: "Read Selection"), origin: .selection, to: menu)
                addReadingAction(String(localized: "Read from Here"), origin: .fromSelection, to: menu)
            }
            return menu
        }
        let inSelection = if let page, let pagePoint {
            currentSelection?.selectionsByLine().contains { $0.bounds(for: page).contains(pagePoint) } == true
        } else { false }
        let menu = super.menu(for: event) ?? NSMenu()
        if inSelection, let word = wordNeedingMenuOverride {
            if let item = menu.items.first(where: { isLookupTitle($0.title) }) {
                item.title = String(localized: "Look Up “\(word)”")
                item.target = self
                item.action = #selector(lookUpReaderWord)
            }
            if let item = menu.items.first(where: { $0.action == #selector(copy(_:)) }) {
                item.target = self
            }
        }
        if inSelection, addSelectionToNote != nil {
            let item = menu.addItem(withTitle: String(localized: "Add to Note"), action: #selector(saveSelectionToNote), keyEquivalent: "")
            item.target = self
        }
        if offersSelectionTranslation, let command = menu.items.first(where: { ReaderPDFTranslation.isSystemTranslationTitle($0.title) }) {
            command.action = #selector(translateSelectedPDFText)
            command.target = self
        }
        if readAloud != nil, let document, !document.isLocked, document.allowsCopying, let page, let pagePoint {
            if inSelection {
                addReadingAction(String(localized: "Read Selection"), origin: .selection, to: menu)
            }
            let origin: ReaderPDFSpeech.Origin = inSelection ? .fromSelection
                : .point(page: document.index(for: page), point: pagePoint)
            addReadingAction(String(localized: "Read from Here"), origin: origin, to: menu)
        }
        guard !menu.items.isEmpty else { return nil }
        return menu
    }

    private func addReadingAction(_ title: String, origin: ReaderPDFSpeech.Origin, to menu: NSMenu) {
        let item = menu.addItem(withTitle: title, action: #selector(performReadingAction(_:)), keyEquivalent: "")
        item.target = self
        item.representedObject = origin
    }

    @objc private func performReadingAction(_ item: NSMenuItem) {
        if let origin = item.representedObject as? ReaderPDFSpeech.Origin { readAloud?(origin) }
    }

    @objc private func lookUpReaderWord() {
        guard let word = selectedReaderWord else { return }
        let rect: CGRect
        if let visibleOCRSelectionBounds {
            rect = visibleOCRSelectionBounds
        } else if let selection = currentSelection, let page = selection.pages.first {
            rect = convert(selection.bounds(for: page), from: page)
        } else {
            return
        }
        let bounds = rect.intersection(self.bounds)
        guard !bounds.isNull, !bounds.isEmpty else { return }
        showDefinition(for: NSAttributedString(string: word), at: CGPoint(x: bounds.minX, y: bounds.midY))
    }
    #elseif os(iOS)
    func containsNativeSelection(at point: CGPoint) -> Bool {
        guard let page = page(for: point, nearest: false) else { return false }
        let location = convert(point, to: page)
        return currentSelection?.selectionsByLine().contains { $0.bounds(for: page).contains(location) } == true
    }

    func presentNativeReadingMenu(at point: CGPoint, existingSelection: Bool) {
        guard selectsReaderWords, readAloud != nil, selectedOCRText == nil, let document,
              let page = page(for: point, nearest: false), containsNativeSelection(at: point) else { return }
        nativeMenuReadingOrigin = existingSelection ? .fromSelection
            : .point(page: document.index(for: page), point: convert(point, to: page))
        if recognizedWordMenu.view == nil { addInteraction(recognizedWordMenu) }
        recognizedWordMenu.presentEditMenu(with: .init(identifier: Self.nativeReadingMenu as NSString, sourcePoint: point))
    }

    func updateSelectionMenu(_ builder: any UIMenuBuilder) {
        guard builder.system == .context, let document, !document.isLocked, document.allowsCopying,
              currentSelection?.string?.isEmpty == false else { return }
        if wordNeedingMenuOverride != nil {
            builder.replaceChildren(ofMenu: .standardEdit) { children in
                children.map { element in
                    guard let command = element as? UICommand, command.action == #selector(UIResponderStandardEditActions.copy(_:))
                    else { return element }
                    return UIAction(title: command.title, image: command.image) { [weak self] _ in self?.copy(nil) }
                }
            }
        }
        builder.replaceChildren(ofMenu: .lookup) { children in
            var updated = children.map { element -> UIMenuElement in
                if let word = self.wordNeedingMenuOverride, self.isLookupTitle(element.title) {
                    return UIAction(title: String(localized: "Look Up “\(word)”"), image: element.image) { [weak self] _ in
                        self?.lookUpReaderWord()
                    }
                }
                guard self.offersSelectionTranslation, let command = element as? UICommand,
                      ReaderPDFTranslation.isSystemTranslationTitle(command.title) else { return element }
                let action = UIAction(title: command.title, image: command.image) { [weak self] _ in
                    self?.translateSelectedPDFText()
                }
                action.attributes = command.attributes
                return action
            }
            if self.readAloud != nil {
                updated.append(UIAction(title: String(localized: "Read Selection"), image: UIImage(systemName: "text.cursor")) {
                    [weak self] _ in self?.readAloud?(.selection)
                })
                updated.append(UIAction(title: String(localized: "Read from Here"), image: UIImage(systemName: "play")) {
                    [weak self] _ in self?.readAloud?(.fromSelection)
                })
            }
            if self.addSelectionToNote != nil {
                updated.append(UIAction(title: String(localized: "Add to Note"), image: UIImage(systemName: "note.text")) {
                    [weak self] _ in self?.saveSelectionToNote()
                })
            }
            return updated
        }
    }

    private func lookUpReaderWord() {
        guard let word = selectedReaderWord else { return }
        var responder = next
        while let current = responder {
            if let controller = current as? UIViewController {
                controller.present(UIReferenceLibraryViewController(term: word), animated: true)
                return
            }
            responder = current.next
        }
    }
    #endif

    @objc private func translateSelectedPDFText() {
        if offersSelectionTranslation { translateSelection?() }
    }

    @objc private func saveSelectionToNote() { addSelectionToNote?() }
    @objc private func markRecognizedWord() {
        if selectedOCRText != nil { highlightRecognizedWord?() }
    }

    func prepareNavigation(_ update: () -> Void) {
        let previous = isAppNavigation
        isAppNavigation = true
        defer { isAppNavigation = previous }
        update()
    }

    func changeReadingLayout(to mode: PDFDisplayMode, finished: @escaping () -> Void) {
        let page = readingFocusPage
        let anchor = page.flatMap { readingPagePoint(on: $0) }
        prepareNavigation { applyReaderPageLayout(mode) }
        refreshFit(preservingReadingPoint: false)
        restoreReadingPoint(anchor, on: page, finished: finished)
    }

    private func restoreReadingPoint(_ anchor: ReaderPDFPagePoint?, on page: PDFPage?, followsFit: Bool = false,
                                     finished: @escaping () -> Void = {}) {
        // An in-flight navigation or adjustment keeps its original target.
        guard pendingRestore == nil, let page, let anchor,
              let region = readingRegion(for: anchor, on: page),
              !isReadingPageVisible(page, region: region) else {
            finished()
            return
        }
        restoreReadingTarget(.page(page, region: region), followsFit: followsFit) { [weak self] result in
            if result == .visible { self?.confirmedReadingPoint = (page, anchor) }
            finished()
        }
    }

    func setReadingViewportActive(_ active: Bool) {
        readingViewportIsActive = active
        if active { scheduleRestoreIfLaidOut() }
    }

    func restoreReadingPage(_ page: PDFPage, region: CGRect? = nil, canProceed: (() -> Bool)? = nil,
                            finished: @escaping (ReadingRestoreResult) -> Void) {
        restoreReadingTarget(.page(page, region: region), canProceed: canProceed, finished: finished)
    }

    func restoreReadingTarget(_ target: ReadingTarget, canProceed: (() -> Bool)? = nil, notifyOnReplacement: Bool = true,
                              followsFit: Bool = false, finished: @escaping (ReadingRestoreResult) -> Void) {
        cancelReadingRestore(notify: notifyOnReplacement)
        guard let document, target.page.document === document else {
            finished(.unavailable)
            return
        }
        pendingRestore = ReadingRestore(target: target, document: document, canProceed: canProceed,
                                        followsFit: followsFit, finish: finished)
        scheduleRestoreIfLaidOut()
    }

    func cancelReadingRestore(notify: Bool = true) {
        confirmedReadingPoint = nil
        let restore = pendingRestore
        pendingRestore = nil
        restoreTask?.cancel()
        restoreTask = nil
        if notify { restore?.finish(.cancelled) }
    }

    func isReadingPageVisible(_ page: PDFPage, region: CGRect? = nil) -> Bool {
        guard let visible = visibleReadingRect(on: page) else { return false }
        let paper = page.bounds(for: displayBox)
        let target = region.map { $0.intersection(paper) } ?? paper
        return !target.isEmpty && !convert(target, from: page).intersection(visible).isEmpty
    }

    var hasReachedReadingEnd: Bool {
        guard let document, document.pageCount > 0, let last = document.page(at: document.pageCount - 1),
              let viewport = visibleReadingRect(on: last) else { return false }
        let paper = convert(last.bounds(for: displayBox), from: last).standardized
        guard !paper.intersection(viewport).isEmpty else { return false }
        if displayMode.readerIsContinuous {
            if let scrollView {
                let axis = positionScrollAxis(in: scrollView)
                if axis.hasTravel { return axis.isAtEnd(positionScrollOffset(in: scrollView)) }
            }
            return viewport.contains(paper)
        }
        return paper.contains(CGPoint(x: viewport.midX, y: viewport.midY))
            || viewport.contains(CGPoint(x: paper.midX, y: paper.midY))
    }

    func readingPagePoint(on page: PDFPage) -> ReaderPDFPagePoint? {
        guard let visible = visibleReadingRect(on: page) else { return nil }
        let paper = visible.intersection(convert(page.bounds(for: displayBox), from: page))
        guard !paper.isEmpty else { return nil }
        let point = convert(CGPoint(x: paper.midX, y: paper.midY), to: page)
        return .init(x: point.x, y: point.y, displayBox: displayBox.rawValue)
    }

    var visibleSpeechPages: [ReaderPDFSpeech.VisiblePage] {
        guard window != nil, let document else { return [] }
        let viewport = readingViewport
        guard !viewport.isEmpty else { return [] }
        return visiblePages.compactMap { page in
            guard page.document === document else { return nil }
            let region = convert(viewport, to: page).intersection(page.bounds(for: displayBox))
            guard !region.isEmpty else { return nil }
            return .init(index: document.index(for: page), region: region)
        }
    }

    var readingFocusPage: PDFPage? {
        let viewport = readingViewport
        if !viewport.isEmpty, let page = page(for: CGPoint(x: viewport.midX, y: viewport.midY), nearest: false) { return page }
        return currentPage
    }

    func readingRegion(for anchor: ReaderPDFPagePoint, on page: PDFPage) -> CGRect? {
        let point = CGPoint(x: anchor.x, y: anchor.y)
        guard anchor.x.isFinite, anchor.y.isFinite, let sourceBox = PDFDisplayBox(rawValue: anchor.displayBox),
              page.bounds(for: sourceBox).contains(point), page.bounds(for: displayBox).contains(point) else { return nil }
        return readingRegion(around: point, on: page)
    }

    private func visibleReadingRect(on page: PDFPage) -> CGRect? {
        guard window != nil, let document, page.document === document,
              visiblePages.contains(where: { $0 === page }) else { return nil }
        return readingViewport
    }

    private var readingViewport: CGRect {
        #if os(macOS)
        let content = scrollView?.contentView
        return visibleRect.intersection(content.map { convert($0.bounds, from: $0) } ?? bounds)
        #else
        return bounds.intersection(scrollView.map { convert($0.bounds, from: $0) } ?? bounds)
        #endif
    }

    private func scheduleRestoreIfLaidOut() {
        guard window != nil, !bounds.isEmpty else { return }
        guard let restore = pendingRestore, restoreTask == nil else { return }
        restoreTask = Task { [weak self] in
            await Task.yield()
            for (attempt, delay) in [32, 96, 192, 384].enumerated() {
                guard let self, self.pendingRestore?.id == restore.id, !Task.isCancelled else { return }
                guard self.document === restore.document else {
                    self.finishReadingRestore(restore, result: .cancelled)
                    return
                }
                guard self.window != nil, !self.bounds.isEmpty, self.canProceed(with: restore) else {
                    self.restoreTask = nil
                    return
                }
                self.layoutReadingViewport()
                if attempt == 0 || !self.isReadingTargetVisible(restore.target) {
                    self.revealReadingTarget(restore.target)
                }
                // PDFKit can leave visiblePages empty for several layout passes after a document swap.
                do { try await Task.sleep(for: .milliseconds(delay)) }
                catch { return }
                guard self.pendingRestore?.id == restore.id, !Task.isCancelled else { return }
                guard self.canProceed(with: restore) else {
                    self.restoreTask = nil
                    return
                }
                self.layoutReadingViewport()
                if self.document === restore.document, self.isReadingTargetVisible(restore.target) {
                    self.finishReadingRestore(restore, result: .visible)
                    return
                }
            }
            self?.finishReadingRestore(restore, result: .unavailable)
        }
    }

    private func revealReadingTarget(_ target: ReadingTarget) {
        let page = target.page
        switch target {
        case .page(_, let region):
            if let region {
                if !isReadingPageVisible(page) { go(toReaderPage: page) }
                prepareNavigation { go(to: region, on: page) }
            } else {
                go(toReaderPage: page)
            }
        case .destination(let destination, _):
            prepareNavigation {
                if let zoom = destinationZoom(destination) { applyNavigationScale(zoom) }
                go(to: destination)
            }
        case .fitted(let fit, _):
            guard let zoom = fittedScale(fit, on: page) else { return }
            prepareNavigation {
                applyNavigationScale(zoom)
                let focus = fit.focus
                go(to: fit.axis == .both ? fit.region : CGRect(x: focus.x - 1, y: focus.y - 1, width: 2, height: 2),
                   on: page)
                layoutReadingViewport()
                scrollToFittedDestination(fit, on: page)
            }
        case .history(let viewport, _, let fingerprint):
            if let scale = viewport.scale.flatMap(navigationScale), abs(scaleFactor - scale) > 0.001 {
                prepareNavigation { applyNavigationScale(scale) }
                layoutReadingViewport()
            }
            if let scroll = viewport.scroll, restoreScroll(scroll, fingerprint: fingerprint) { return }
            if let point = viewport.point.flatMap({ readingPoint($0, on: page) }) {
                prepareNavigation { go(to: PDFDestination(page: page, at: point)) }
            } else {
                go(toReaderPage: page)
            }
        }
    }

    private func isReadingTargetVisible(_ target: ReadingTarget) -> Bool {
        let page = target.page
        switch target {
        case .page(_, let region):
            return isReadingPageVisible(page, region: region)
        case .destination(let destination, _):
            if let zoom = destinationZoom(destination), abs(scaleFactor - zoom) > 0.001 { return false }
            return isReadingPageVisible(page, region: readingRegion(around: destination.point, on: page))
        case .fitted(let fit, _):
            guard let zoom = fittedScale(fit, on: page), abs(scaleFactor - zoom) < 0.001,
                  let viewport = visibleReadingRect(on: page) else { return false }
            let region = convert(fit.region, from: page).standardized
            if fit.axis != .both {
                return viewport.insetBy(dx: -1, dy: -1).contains(convert(fit.focus, from: page))
            }
            if region.width > viewport.width + 1 || region.height > viewport.height + 1 {
                return viewport.contains(CGPoint(x: region.midX, y: region.midY))
            }
            return viewport.insetBy(dx: -1, dy: -1).contains(region)
        case .history(let viewport, _, let fingerprint):
            if let saved = viewport.scroll, let current = scrollPosition(fingerprint: fingerprint),
               current.hasSameGeometry(as: saved) {
                return current.isNear(saved) && isReadingPageVisible(page)
            }
            return isReadingPageVisible(page, region: viewport.point.flatMap { readingRegion(around: $0, on: page) })
        }
    }

    private func destinationZoom(_ destination: PDFDestination) -> CGFloat? {
        navigationScale(destination.zoom)
    }

    private func navigationScale(_ zoom: CGFloat) -> CGFloat? {
        guard zoom.isFinite, zoom > 0, zoom != kPDFDestinationUnspecifiedValue else { return nil }
        return min(maxScaleFactor, max(minScaleFactor, zoom))
    }

    private func applyNavigationScale(_ zoom: CGFloat) {
        beginManualZoom()
        if autoScales { autoScales = false }
        if abs(scaleFactor - zoom) > 0.001 { scaleFactor = zoom }
    }

    private func fittedScale(_ fit: FittedDestination, on page: PDFPage) -> CGFloat? {
        let viewport = fitViewportSize
        let rectangle = fit.region
        let size = page.rotation.isMultiple(of: 180) ? rectangle.size : CGSize(width: rectangle.height, height: rectangle.width)
        guard viewport.width > 0, viewport.height > 0, size.width > 0, size.height > 0 else { return nil }
        let width = viewport.width / size.width
        let height = viewport.height / size.height
        let scale = switch fit.axis {
        case .both: min(width, height)
        case .width: width
        case .height: height
        }
        return navigationScale(scale)
    }

    private func scrollToFittedDestination(_ fit: FittedDestination, on page: PDFPage) {
        guard let scrollView else { return }
        #if os(macOS)
        let viewport = scrollView.contentView
        #else
        let viewport = scrollView
        #endif
        let point = viewport.convert(convert(fit.focus, from: page), from: self)
        let inside = viewport.convert(convert(fit.inside, from: page), from: self)
        func offset(_ edge: CGFloat, _ inside: CGFloat, extent: CGFloat) -> CGFloat {
            let delta = inside - edge
            if abs(delta) < 0.001 { return edge - extent / 2 }
            return delta > 0 ? edge : edge - extent
        }
        let size = viewport.bounds.size
        let origin = CGPoint(x: offset(point.x, inside.x, extent: size.width), y: offset(point.y, inside.y, extent: size.height))
        #if os(macOS)
        viewport.scroll(to: viewport.constrainBoundsRect(CGRect(origin: origin, size: size)).origin)
        scrollView.reflectScrolledClipView(viewport)
        #else
        let inset = scrollView.adjustedContentInset
        let maximumX = max(-inset.left, scrollView.contentSize.width - size.width + inset.right)
        let maximumY = max(-inset.top, scrollView.contentSize.height - size.height + inset.bottom)
        scrollView.setContentOffset(CGPoint(x: min(maximumX, max(-inset.left, origin.x)),
                                            y: min(maximumY, max(-inset.top, origin.y))), animated: false)
        #endif
    }

    private func readingPoint(_ point: CGPoint, on page: PDFPage) -> CGPoint? {
        let bounds = page.bounds(for: displayBox)
        let unspecified = kPDFDestinationUnspecifiedValue
        let x = point.x.isFinite && point.x != unspecified ? min(max(point.x, bounds.minX), bounds.maxX) : unspecified
        let y = point.y.isFinite && point.y != unspecified ? min(max(point.y, bounds.minY), bounds.maxY) : unspecified
        return x == unspecified && y == unspecified ? nil : CGPoint(x: x, y: y)
    }

    private func readingRegion(around point: CGPoint, on page: PDFPage) -> CGRect? {
        guard let point = readingPoint(point, on: page) else { return nil }
        let bounds = page.bounds(for: displayBox)
        let slack = 2 / max(scaleFactor, 0.01)
        let x = point.x == kPDFDestinationUnspecifiedValue ? bounds.minX...bounds.maxX : (point.x - slack)...(point.x + slack)
        let y = point.y == kPDFDestinationUnspecifiedValue ? bounds.minY...bounds.maxY : (point.y - slack)...(point.y + slack)
        return CGRect(x: x.lowerBound, y: y.lowerBound, width: x.upperBound - x.lowerBound, height: y.upperBound - y.lowerBound)
    }

    private func canProceed(with restore: ReadingRestore) -> Bool {
        guard let canProceed = restore.canProceed else { return true }
        return readingViewportIsActive && canProceed()
    }

    private func layoutReadingViewport() {
        #if os(macOS)
        layoutSubtreeIfNeeded()
        #else
        layoutIfNeeded()
        #endif
    }

    private func finishReadingRestore(_ restore: ReadingRestore, result: ReadingRestoreResult) {
        guard pendingRestore?.id == restore.id else { return }
        pendingRestore = nil
        restoreTask = nil
        if result == .visible, let point = readingPagePoint(on: restore.target.page) {
            confirmedReadingPoint = (restore.target.page, point)
        }
        restore.finish(result)
    }

    func fit(_ mode: ReaderPDFFitMode) {
        fitMode = mode
        if mode == .page, let page = currentPage { go(toReaderPage: page) }
        else { refreshFit() }
    }

    func beginManualZoom() {
        fitMode = nil
        confirmedReadingPoint = nil
        if pendingRestore?.followsFit == true { cancelReadingRestore(notify: false) }
    }

    func requestFitUpdate() {
        guard fitMode != nil, !fitNeedsUpdate, !isFitting else { return }
        fitNeedsUpdate = true
        Task { [weak self] in
            guard let self else { return }
            fitNeedsUpdate = false
            refreshFit()
        }
    }

    func refreshFit(preservingReadingPoint: Bool = true) {
        guard !isFitting, let page = currentPage, let scale = fittedScale(for: page) else { return }
        guard autoScales || abs(scale - scaleFactor) > 0.0001 else { return }
        let readingPoint: (page: PDFPage, point: ReaderPDFPagePoint)?
        if preservingReadingPoint && pendingRestore == nil {
            // A short page reached by a jump can stay visible above PDFKit's current page.
            if let confirmedReadingPoint, confirmedReadingPoint.page.document === document {
                readingPoint = confirmedReadingPoint
            } else {
                readingPoint = readingPagePoint(on: page).map { (page, $0) }
            }
        } else {
            readingPoint = nil
        }
        isFitting = true
        defer { isFitting = false }
        let destination = currentDestination
        prepareNavigation {
            autoScales = false
            scaleFactor = scale
            if currentPage !== page {
                if let destination, destination.page === page {
                    go(to: PDFDestination(page: page, at: destination.point))
                }
                if currentPage !== page { go(to: page) }
            }
        }
        if let readingPoint {
            layoutReadingViewport()
            restoreReadingPoint(readingPoint.point, on: readingPoint.page, followsFit: true)
        }
    }

    func go(toReaderPage page: PDFPage) {
        guard !isFitting, let scale = fittedScale(for: page) else {
            prepareNavigation { go(to: page) }
            return
        }
        isFitting = true
        defer { isFitting = false }
        prepareNavigation {
            if autoScales || abs(scale - scaleFactor) > 0.0001 {
                autoScales = false
                scaleFactor = scale
            }
            go(to: page)
        }
    }

    func fittedScale(for page: PDFPage) -> CGFloat? {
        guard let factor = fitMode?.factor(current: scaleFactor, row: rowSize(for: page), viewport: fitViewportSize)
        else { return nil }
        return min(maxScaleFactor, max(minScaleFactor, factor))
    }

    private var fitViewportSize: CGSize {
        #if os(macOS)
        if let clip = scrollView?.contentView { return convert(clip.bounds, from: clip).size }
        #else
        if let scrollView { return convert(scrollView.bounds, from: scrollView).size }
        #endif
        return bounds.size
    }

    override func zoomIn(_ sender: Any?) {
        beginManualZoom()
        super.zoomIn(sender)
    }

    override func zoomOut(_ sender: Any?) {
        beginManualZoom()
        super.zoomOut(sender)
    }

    override func perform(_ action: PDFAction) {
        switch action {
        case let link as PDFActionGoTo:
            go(to: link.destination)
        case let link as PDFActionURL:
            openWebLink(link.url)
        case let named as PDFActionNamed:
            switch named.name {
            case .nextPage, .previousPage, .firstPage, .lastPage, .goBack, .goForward, .zoomIn, .zoomOut:
                // Recreate the permitted navigation action without carrying a document's chained actions.
                if named.name == .zoomIn || named.name == .zoomOut { beginManualZoom() }
                super.perform(PDFActionNamed(name: named.name))
            default:
                break
            }
        default:
            break
        }
    }

    override func go(to destination: PDFDestination) {
        guard let document, let target = destination.page, target.document === document,
              (0..<document.pageCount).contains(document.index(for: target)) else { return }
        if follow(destination) { return }
        super.go(to: destination)
    }

    private func openWebLink(_ url: URL?) {
        guard !isAppNavigation, let url, ReaderExternalLink.isWebURL(url) else { return }
        openExternalLink?(url)
    }

    func observePositionScroll(_ enabled: Bool) {
        observesPositionScroll = enabled
        bindPositionScroll()
    }

    private func bindPositionScroll() {
        let next = observesPositionScroll ? scrollView : nil
        if positionScrollView !== next {
            #if os(macOS)
            if let previous = positionScrollView {
                NotificationCenter.default.removeObserver(self, name: NSView.boundsDidChangeNotification, object: previous.contentView)
                previous.hasVerticalScroller = nativeVerticalIndicator
            }
            #else
            positionScrollObservations.removeAll()
            positionScrollView?.showsVerticalScrollIndicator = nativeVerticalIndicator
            #endif
            positionScrollView = next
            if let next {
                #if os(macOS)
                nativeVerticalIndicator = next.hasVerticalScroller
                next.hasVerticalScroller = false
                next.contentView.postsBoundsChangedNotifications = true
                NotificationCenter.default.addObserver(self, selector: #selector(positionBoundsChanged),
                                                       name: NSView.boundsDidChangeNotification, object: next.contentView)
                #else
                nativeVerticalIndicator = next.showsVerticalScrollIndicator
                next.showsVerticalScrollIndicator = false
                positionScrollObservations = [
                    next.observe(\.contentOffset) { [weak self] _, _ in self?.positionScrollChangedFromUIKit() },
                    next.observe(\.contentSize) { [weak self] _, _ in self?.positionScrollChangedFromUIKit() }
                ]
                #endif
            }
        }
        schedulePositionUpdate()
    }

    #if os(macOS)
    @objc private func positionBoundsChanged() { schedulePositionUpdate() }
    #else
    private nonisolated func positionScrollChangedFromUIKit() {
        if Thread.isMainThread { MainActor.assumeIsolated { schedulePositionUpdate() } }
        else { Task { @MainActor [weak self] in self?.schedulePositionUpdate() } }
    }
    #endif

    private func schedulePositionUpdate() {
        guard observesPositionScroll, !positionUpdateScheduled else { return }
        positionUpdateScheduled = true
        Task { [weak self] in
            guard let self else { return }
            positionUpdateScheduled = false
            guard observesPositionScroll else { return }
            NotificationCenter.default.post(name: Self.readingViewportDidChange, object: self)
        }
    }

    var positionScrollMetrics: ReaderPDFScrollMetrics? {
        guard displayMode.readerIsContinuous, let scrollView else { return nil }
        let axis = positionScrollAxis(in: scrollView)
        guard axis.hasTravel else { return nil }
        return .init(fraction: axis.position(from: positionScrollOffset(in: scrollView)), visibleFraction: axis.visibleFraction)
    }

    private func positionScrollOffset(in scrollView: ReaderPDFNativeScrollView) -> CGFloat {
        #if os(macOS)
        scrollView.contentView.bounds.minY
        #else
        scrollView.contentOffset.y
        #endif
    }

    func scrollToPositionFraction(_ fraction: Double) {
        guard displayMode.readerIsContinuous, let scrollView,
              let y = positionScrollAxis(in: scrollView).offset(at: fraction) else { return }
        #if os(macOS)
        let clip = scrollView.contentView
        guard abs(clip.bounds.minY - y) > 0.25 else { return }
        let target = CGPoint(x: clip.bounds.minX, y: y)
        clip.scroll(to: target)
        scrollView.reflectScrolledClipView(clip)
        #else
        guard abs(scrollView.contentOffset.y - y) > 0.25 else { return }
        scrollView.setContentOffset(CGPoint(x: scrollView.contentOffset.x, y: y), animated: false)
        #endif
        schedulePositionUpdate()
    }

    private func positionScrollAxis(in scrollView: ReaderPDFNativeScrollView) -> ReaderPDFScrollAxis {
        #if os(macOS)
        let clip = scrollView.contentView
        let bounds = clip.bounds
        let document = clip.documentRect
        var low = bounds
        var high = bounds
        low.origin.y = document.minY
        high.origin.y = max(document.minY, document.maxY - bounds.height)
        let lower = clip.constrainBoundsRect(low).minY
        let upper = clip.constrainBoundsRect(high).minY
        return .init(start: clip.isFlipped ? lower : upper, end: clip.isFlipped ? upper : lower, viewport: bounds.height)
        #else
        let inset = scrollView.adjustedContentInset
        let viewport = scrollView.bounds.height
        return .init(start: -inset.top, end: max(-inset.top, scrollView.contentSize.height - viewport + inset.bottom),
                     viewport: viewport)
        #endif
    }

    func scrollPosition(fingerprint: String) -> ReaderPDFJumpHistory.Viewport.ScrollPosition? {
        guard displayMode.readerIsContinuous else { return nil }
        return readingScrollPosition(fingerprint: fingerprint)
    }

    func readingScrollPosition(fingerprint: String) -> ReaderPDFJumpHistory.Viewport.ScrollPosition? {
        guard let scrollView else { return nil }
        #if os(macOS)
        let viewport = scrollView.contentView.bounds
        let offset = viewport.origin
        #else
        let viewport = scrollView.bounds
        let offset = scrollView.contentOffset
        #endif
        return .init(offset: offset, size: viewport.size, scale: scaleFactor, layout: displayMode, fingerprint: fingerprint)
    }

    func restoreScroll(_ position: ReaderPDFJumpHistory.Viewport.ScrollPosition, fingerprint: String) -> Bool {
        guard let current = scrollPosition(fingerprint: fingerprint), let scrollView,
              current.hasSameGeometry(as: position) else { return false }
        #if os(macOS)
        scrollView.contentView.scroll(to: position.offset)
        scrollView.reflectScrolledClipView(scrollView.contentView)
        #else
        scrollView.setContentOffset(position.offset, animated: false)
        #endif
        return true
    }

    #if os(macOS)
    private var scrollView: NSScrollView? { documentView?.enclosingScrollView }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        scheduleRestoreIfLaidOut()
    }

    override func layout() {
        super.layout()
        bindPositionScroll()
        updateOCRCitation()
        scheduleRestoreIfLaidOut()
        requestFitUpdate()
    }
    #else
    var extendsUnderSystemBars = false

    override var safeAreaInsets: UIEdgeInsets {
        let insets = super.safeAreaInsets
        // PDFKit uses these insets when calculating automatic zoom.
        guard extendsUnderSystemBars else { return insets }
        return UIEdgeInsets(top: 0, left: insets.left, bottom: 0, right: insets.right)
    }

    var hasScrollMomentum: Bool { enclosingScrollView(where: { $0.isDecelerating }) != nil }
    var isZoomingReadingViewport: Bool { pinchStart != nil || scrollView?.isZooming == true }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        scheduleRestoreIfLaidOut()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        if extendsUnderSystemBars, let scrollView, scrollView.contentInsetAdjustmentBehavior != .never {
            scrollView.contentInsetAdjustmentBehavior = .never
        }
        bindPositionScroll()
        updateOCRCitation()
        scheduleRestoreIfLaidOut()
        requestFitUpdate()
        observeReadingPinch()
    }

    private func observeReadingPinch() {
        if fallbackPinch.state == .began || fallbackPinch.state == .changed { return }
        let native = nativeReadingPinch()
        if fallbackPinch.view == nil { addGestureRecognizer(fallbackPinch) }
        fallbackPinch.isEnabled = document != nil && native == nil
        let pinch = native ?? (fallbackPinch.isEnabled ? fallbackPinch : nil)
        guard observedPinch !== pinch else { return }
        observedPinch?.removeTarget(self, action: #selector(keepPinchZoom(_:)))
        pinchStart = nil
        pinchAnchor = nil
        observedPinch = pinch
        pinch?.addTarget(self, action: #selector(keepPinchZoom(_:)))
    }

    private func nativeReadingPinch() -> UIPinchGestureRecognizer? {
        if let pinch = scrollView?.pinchGestureRecognizer, pinch.isEnabled { return pinch }
        var candidate = documentView ?? self
        while true {
            if let pinch = candidate.gestureRecognizers?.compactMap({ $0 as? UIPinchGestureRecognizer })
                .first(where: { $0 !== fallbackPinch && $0.isEnabled }) { return pinch }
            guard candidate !== self, let parent = candidate.superview else { return nil }
            candidate = parent
        }
    }

    @objc private func keepPinchZoom(_ pinch: UIPinchGestureRecognizer) {
        switch pinch.state {
        case .began:
            pinchStart = (scaleFactor, pinch.scale)
            if pinch === fallbackPinch {
                let focus = pinch.location(in: self)
                pinchAnchor = page(for: focus, nearest: true).map { (page: $0, point: convert(focus, to: $0)) }
            }
            beginManualZoom()
            autoScales = false
        case .changed where pinch === fallbackPinch:
            if let scale = readingPinchScale(pinch) { applyFallbackPinch(scale, at: pinch.location(in: self)) }
        case .ended:
            let scale = readingPinchScale(pinch)
            if let scale, pinch === fallbackPinch { applyFallbackPinch(scale, at: pinch.location(in: self)) }
            pinchStart = nil
            pinchAnchor = nil
            guard let scale, pinch !== fallbackPinch else { return }
            let document = document
            // Commit the final scale after the native recognizer finishes updating PDFView.
            Task { [weak self, weak pinch] in
                guard let self, let pinch, observedPinch === pinch,
                      self.document === document,
                      pinch.state == .possible || pinch.state == .ended else { return }
                if abs(scaleFactor - scale) > 0.0001 { scaleFactor = scale }
            }
        case .cancelled, .failed:
            pinchStart = nil
            pinchAnchor = nil
        default:
            break
        }
    }

    private func readingPinchScale(_ pinch: UIPinchGestureRecognizer) -> CGFloat? {
        guard let start = pinchStart, start.gestureScale > 0 else { return nil }
        let scale = start.pageScale * pinch.scale / start.gestureScale
        guard scale.isFinite else { return nil }
        return min(maxScaleFactor, max(minScaleFactor, scale))
    }

    private func applyFallbackPinch(_ scale: CGFloat, at focus: CGPoint) {
        guard abs(scaleFactor - scale) > 0.0001 else { return }
        scaleFactor = scale
        guard let anchor = pinchAnchor, let scrollView else { return }
        let displayed = convert(anchor.point, from: anchor.page)
        let origin = scrollView.contentOffset
        let inset = scrollView.adjustedContentInset
        let maxX = max(-inset.left, scrollView.contentSize.width - scrollView.bounds.width + inset.right)
        let maxY = max(-inset.top, scrollView.contentSize.height - scrollView.bounds.height + inset.bottom)
        let x = min(maxX, max(-inset.left, origin.x + displayed.x - focus.x))
        let y = min(maxY, max(-inset.top, origin.y + displayed.y - focus.y))
        scrollView.setContentOffset(CGPoint(x: x, y: y), animated: false)
    }

    private var scrollView: UIScrollView? { enclosingScrollView(where: { _ in true }) }

    private func enclosingScrollView(where matches: (UIScrollView) -> Bool) -> UIScrollView? {
        var view = documentView
        while let current = view, current !== self {
            if let scroll = current as? UIScrollView, matches(scroll) { return scroll }
            view = current.superview
        }
        return nil
    }
    #endif

    private func follow(_ destination: PDFDestination) -> Bool {
        guard !isAppNavigation, let followInternalLink, let document,
              destination.page?.document === document else { return false }
        followInternalLink(destination)
        return true
    }
}

#if os(iOS)
extension ReaderPDFNavigationView: @preconcurrency UIEditMenuInteractionDelegate {
    func editMenuInteraction(_ interaction: UIEditMenuInteraction, menuFor configuration: UIEditMenuConfiguration,
                             suggestedActions: [UIMenuElement]) -> UIMenu? {
        if (configuration.identifier as? String) == Self.nativeReadingMenu {
            guard currentSelection?.string?.isEmpty == false else { return nil }
            let origin = nativeMenuReadingOrigin
            let fromHere = String(localized: "Read from Here")
            let selected = String(localized: "Read Selection")
            func withoutReadingActions(_ action: UIMenuElement) -> UIMenuElement? {
                guard action.title != fromHere, action.title != selected else { return nil }
                guard let menu = action as? UIMenu else { return action }
                let children = menu.children.compactMap(withoutReadingActions)
                return children.isEmpty ? nil : menu.replacingChildren(children)
            }
            var actions = suggestedActions.compactMap(withoutReadingActions)
            actions.append(UIAction(title: fromHere, image: UIImage(systemName: "play")) {
                [weak self] _ in self?.readAloud?(origin)
            })
            actions.append(UIAction(title: selected, image: UIImage(systemName: "text.cursor")) {
                [weak self] _ in self?.readAloud?(.selection)
            })
            return UIMenu(children: actions)
        }
        guard let selection = selectedOCRText else { return nil }
        var actions: [UIMenuElement] = [
            UIAction(title: String(localized: "Copy"), image: UIImage(systemName: "doc.on.doc")) { [weak self] _ in self?.copy(nil) },
            UIAction(title: String(localized: "Look Up"), image: UIImage(systemName: "character.book.closed")) {
                [weak self] _ in self?.lookUpReaderWord()
            },
        ]
        if offersSelectionTranslation {
            actions.append(UIAction(title: String(localized: "Translate Selection"), image: UIImage(systemName: "translate")) {
                [weak self] _ in self?.translateSelectedPDFText()
            })
        }
        if highlightRecognizedWord != nil {
            actions.append(UIAction(title: String(localized: "Highlight"), image: UIImage(systemName: "highlighter")) {
                [weak self] _ in self?.markRecognizedWord()
            })
        }
        if addSelectionToNote != nil {
            actions.append(UIAction(title: String(localized: "Add to Note"), image: UIImage(systemName: "note.text")) {
                [weak self] _ in self?.saveSelectionToNote()
            })
        }
        if readAloud != nil {
            let fromWordHit = (configuration.identifier as? String) == Self.ocrWordPressMenu
            let start = (fromWordHit ? selection.wordHit : nil) ?? selection.start
            actions.append(UIAction(title: String(localized: "Read Selection"), image: UIImage(systemName: "text.cursor")) {
                [weak self] _ in self?.readAloud?(.selection)
            })
            actions.append(UIAction(title: String(localized: "Read from Here"), image: UIImage(systemName: "play")) {
                [weak self] _ in self?.readAloud?(.recognized(page: start.page, line: start.line, offset: start.offset))
            })
        }
        return UIMenu(children: actions)
    }

    func editMenuInteraction(_ interaction: UIEditMenuInteraction, targetRectFor configuration: UIEditMenuConfiguration) -> CGRect {
        if (configuration.identifier as? String) == Self.nativeReadingMenu, let selection = currentSelection,
           let page = page(for: configuration.sourcePoint, nearest: false) {
            return convert(selection.bounds(for: page), from: page).intersection(bounds)
        }
        return visibleOCRSelectionBounds ?? .null
    }
}
#endif

struct ReaderPDFPageJumpView: View {
    let labels: [String?]
    let onGo: (Int) -> Void
    @Environment(\.dismiss) private var dismiss
    @FocusState private var isEditing: Bool
    @State private var input = ""
    @State private var physicalOnly = false
    @State private var showInvalid = false

    private var result: ReaderPDFPageLookup {
        ReaderPDFPageLookup.resolve(input, labels: labels, physicalOnly: physicalOnly)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Go to Page").font(.headline)
            Picker("Search by", selection: $physicalOnly) {
                Text("Page Label").tag(false)
                Text("Physical Page").tag(true)
            }
            .pickerStyle(.segmented)
            TextField(physicalOnly ? "Physical page number" : "Label or page number", text: $input)
                .textFieldStyle(.roundedBorder)
                .autocorrectionDisabled()
                #if os(iOS)
                .textInputAutocapitalization(.never)
                #endif
                .focused($isEditing)
                .onSubmit(submit)
            if case .matches(let indices) = result {
                Text("Choose a physical page for this label.").font(.subheadline).foregroundStyle(.secondary)
                ScrollView {
                    LazyVStack(alignment: .leading) {
                        ForEach(indices, id: \.self) { index in
                            Button("Physical Page \(index + 1) of \(labels.count)") { jump(to: index) }
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                }
                .frame(height: CGFloat(min(indices.count, 5) * 33))
            } else if showInvalid {
                Text("Enter a valid page label or a number from 1 to \(labels.count).")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("Go", action: submit)
                    .keyboardShortcut(.defaultAction)
                    .disabled(input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding()
        #if os(macOS)
        .frame(width: 330)
        #else
        .frame(maxWidth: 370)
        .presentationDetents([.medium, .large])
        #endif
        .onAppear { isEditing = true }
        .onChange(of: input) { _, _ in showInvalid = false }
        .onChange(of: physicalOnly) { _, _ in showInvalid = false }
    }

    private func submit() {
        switch result {
        case .page(let index): jump(to: index)
        case .matches: isEditing = false
        case .invalid: showInvalid = true
        }
    }

    private func jump(to index: Int) {
        onGo(index)
        dismiss()
    }
}
