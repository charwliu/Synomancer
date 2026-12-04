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
            let matches = labels.indices.filter { labels[$0] == query }
            if matches.count == 1, let index = matches.first { return .page(index) }
            if !matches.isEmpty { return .matches(matches) }
        }
        guard let number = Int(query), number > 0, number <= labels.count else { return .invalid }
        return .page(number - 1)
    }
}

struct ReaderPDFJumpHistory {
    struct Viewport: Equatable {
        struct ScrollPosition: Equatable {
            let offset: CGPoint
            let size: CGSize
            let scale: CGFloat
            let layout: PDFDisplayMode
            let fingerprint: String
        }

        let pageID: String
        let point: CGPoint?
        var scroll: ScrollPosition? = nil

        func isNear(_ other: Self) -> Bool {
            guard pageID == other.pageID else { return false }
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

    mutating func goBack(from current: Viewport) -> Viewport? {
        guard let target = backward.popLast() else { return nil }
        Self.append(current, to: &forward)
        return target
    }

    mutating func goForward(from current: Viewport) -> Viewport? {
        guard let target = forward.popLast() else { return nil }
        Self.append(current, to: &backward)
        return target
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

#if os(macOS)
private typealias ReaderPDFOCRHighlightHost = NSView
#else
private typealias ReaderPDFOCRHighlightHost = UIView
#endif

@MainActor
private final class ReaderPDFOCRHighlightView: ReaderPDFOCRHighlightHost {
    private var regions: [CGRect] = []
    private var selecting = false

    func setRegions(_ regions: [CGRect], selecting: Bool) {
        guard self.regions != regions || self.selecting != selecting else { return }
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
    }
}

@MainActor
final class ReaderPDFNavigationView: PDFView {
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
    var highlightRecognizedWord: (() -> Void)?
    var selectsReaderWords = false {
        didSet { if !selectsReaderWords { clearRecognizedWord() } }
    }
    private var readerWord: ReaderPDFWordSelection?
    private var holdsReaderWord = false
    private(set) var fitMode: ReaderPDFFitMode?
    private var fitNeedsUpdate = false
    private(set) var isFitting = false
    // PDFView implements the scale-factor delegate selector itself and forwards it to its delegate.
    private let linkDelegate = LinkDelegate()
    private var isAppNavigation = false
    private var pendingRestore: (() -> Void)?
    private var restoreScheduled = false
    private var ocrCitation: (page: PDFPage, regions: [CGRect])?
    private var recognizedWord: (page: PDFPage, word: ReaderPDFOCRWordSelection)?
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
    private lazy var recognizedWordMenu = UIEditMenuInteraction(delegate: self)
    #endif

    override init(frame: CGRect) {
        super.init(frame: frame)
        delegate = linkDelegate
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        delegate = linkDelegate
    }

    var selectedReaderWord: String? {
        if let selectedRecognizedWord { return selectedRecognizedWord.word.text }
        guard let document, !document.isLocked, document.allowsCopying,
              let readerWord, readerWord.matches(currentSelection) else { return nil }
        return readerWord.text
    }

    var selectedRecognizedWord: (page: PDFPage, word: ReaderPDFOCRWordSelection)? {
        guard let document, !document.isLocked, document.allowsCopying,
              let recognizedWord, recognizedWord.page.document === document else { return nil }
        return recognizedWord
    }

    private var wordNeedingMenuOverride: String? {
        guard selectedRecognizedWord == nil, let word = selectedReaderWord, currentSelection?.string != word else { return nil }
        return word
    }

    private func isLookupTitle(_ title: String) -> Bool {
        ["Look Up", "查询", "查詢", "查找", "調べる"].contains { title.hasPrefix($0) }
    }

    func selectReaderWord(at point: CGPoint, holding: Bool = false) -> Bool {
        clearRecognizedWord()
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
            ocrCitation = nil
            recognizedWord = (page, word)
            updateOCRCitation()
            NotificationCenter.default.post(name: .PDFViewSelectionChanged, object: self)
            #if os(iOS)
            if recognizedWordMenu.view == nil { addInteraction(recognizedWordMenu) }
            let point = convert(location, from: page)
            recognizedWordMenu.presentEditMenu(with: UIEditMenuConfiguration(identifier: nil, sourcePoint: point))
            #endif
        }
        if !accepted {
            recognizedWordRequest = nil
            holdsReaderWord = false
        }
        return accepted
    }

    func clearRecognizedWord() {
        recognizedWordRequest = nil
        guard recognizedWord != nil else { return }
        recognizedWord = nil
        #if os(iOS)
        recognizedWordMenu.dismissMenu()
        #endif
        updateOCRCitation()
        NotificationCenter.default.post(name: .PDFViewSelectionChanged, object: self)
    }

    func releaseReaderWord() { holdsReaderWord = false }

    func updateReaderWord() {
        if currentSelection?.string?.isEmpty == false {
            if holdsReaderWord, selectedRecognizedWord != nil {
                clearSelection()
                return
            }
            if recognizedWordRequest == nil || !holdsReaderWord { clearRecognizedWord() }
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

    func showOCRCitation(regions: [CGRect], on page: PDFPage) {
        clearRecognizedWord()
        ocrCitation = (page, regions)
        updateOCRCitation()
    }

    func clearOCRCitation() {
        guard ocrCitation != nil else { return }
        ocrCitation = nil
        updateOCRCitation()
    }

    func updateOCRCitation() {
        let active = selectedRecognizedWord
        let highlight = active.map { ($0.page, $0.word.regions) } ?? ocrCitation
        guard let (page, regions) = highlight, let host = documentView, page.document === document else {
            ocrHighlightView.removeFromSuperview()
            return
        }
        let rects = regions.map { host.convert(convert($0, from: page), from: self) }
        let frame = rects.reduce(CGRect.null) { $0.union($1) }.insetBy(dx: -1, dy: -1)
        guard !frame.isEmpty, !frame.isInfinite else { return }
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
        overlay.setRegions(rects.map { overlay.convert($0, from: host) }, selecting: active != nil)
    }

    private var offersSelectionTranslation: Bool {
        guard translateSelection != nil, let document, !document.isLocked, document.allowsCopying else { return false }
        if selectedRecognizedWord != nil { return true }
        guard let text = currentSelection?.string else { return false }
        return !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    #if os(macOS)
    override func menu(for event: NSEvent) -> NSMenu? {
        let point = convert(event.locationInWindow, from: nil)
        let page = page(for: point, nearest: false)
        let pagePoint = page.map { convert(point, to: $0) }
        if let active = selectedRecognizedWord, active.page === page,
           let pagePoint, active.word.regions.contains(where: { $0.contains(pagePoint) }) {
            let menu = NSMenu()
            menu.autoenablesItems = false
            func add(_ title: String, action: Selector) {
                menu.addItem(withTitle: title, action: action, keyEquivalent: "").target = self
            }
            add(String(localized: "Copy"), action: #selector(copy(_:)))
            add(String(localized: "Look Up"), action: #selector(lookUpReaderWord))
            if offersSelectionTranslation { add(String(localized: "Translate Selection"), action: #selector(translateSelectedPDFText)) }
            if highlightRecognizedWord != nil { add(String(localized: "Highlight"), action: #selector(markRecognizedWord)) }
            if addSelectionToNote != nil { add(String(localized: "Add to Note"), action: #selector(saveSelectionToNote)) }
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
        if let active = selectedRecognizedWord {
            rect = convert(active.word.regions.first ?? .null, from: active.page)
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
        if selectedRecognizedWord != nil { highlightRecognizedWord?() }
    }

    func prepareNavigation(_ update: () -> Void) {
        let previous = isAppNavigation
        isAppNavigation = true
        defer { isAppNavigation = previous }
        update()
    }

    func restoreAfterLayout(_ action: (() -> Void)?) {
        if window != nil, !bounds.isEmpty {
            pendingRestore = nil
            action?()
        } else {
            pendingRestore = action
        }
    }

    private func scheduleRestoreIfLaidOut() {
        guard pendingRestore != nil, !restoreScheduled, window != nil, !bounds.isEmpty else { return }
        restoreScheduled = true
        Task { [weak self] in
            guard let self else { return }
            restoreScheduled = false
            guard window != nil, !bounds.isEmpty else { return }
            let action = pendingRestore
            pendingRestore = nil
            action?()
        }
    }

    func fit(_ mode: ReaderPDFFitMode) {
        fitMode = mode
        if mode == .page, let page = currentPage { go(toReaderPage: page) }
        else { refreshFit() }
    }

    func beginManualZoom() { fitMode = nil }

    func requestFitUpdate() {
        guard fitMode != nil, !fitNeedsUpdate, !isFitting else { return }
        fitNeedsUpdate = true
        Task { [weak self] in
            guard let self else { return }
            fitNeedsUpdate = false
            refreshFit()
        }
    }

    func refreshFit() {
        guard !isFitting, let page = currentPage, let scale = fittedScale(for: page) else { return }
        guard autoScales || abs(scale - scaleFactor) > 0.0001 else { return }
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

    private func fittedScale(for page: PDFPage) -> CGFloat? {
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

    func scrollPosition(fingerprint: String) -> ReaderPDFJumpHistory.Viewport.ScrollPosition? {
        guard displayMode == .singlePageContinuous || displayMode == .twoUpContinuous, let scrollView else { return nil }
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
              current.fingerprint == position.fingerprint, current.size == position.size,
              current.layout == position.layout, abs(current.scale - position.scale) < 0.001 else { return false }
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

    override func layout() {
        super.layout()
        updateOCRCitation()
        scheduleRestoreIfLaidOut()
        requestFitUpdate()
    }
    #else
    var hasScrollMomentum: Bool { enclosingScrollView(where: { $0.isDecelerating }) != nil }

    override func layoutSubviews() {
        super.layoutSubviews()
        updateOCRCitation()
        scheduleRestoreIfLaidOut()
        requestFitUpdate()
        let pinch = scrollView?.pinchGestureRecognizer
        guard observedPinch !== pinch else { return }
        observedPinch?.removeTarget(self, action: #selector(keepPinchZoom(_:)))
        pinchStart = nil
        observedPinch = pinch
        pinch?.addTarget(self, action: #selector(keepPinchZoom(_:)))
    }

    @objc private func keepPinchZoom(_ pinch: UIPinchGestureRecognizer) {
        switch pinch.state {
        case .began:
            pinchStart = (scaleFactor, pinch.scale)
            beginManualZoom()
            autoScales = false
        case .ended:
            guard let start = pinchStart, start.gestureScale > 0 else { return }
            pinchStart = nil
            let scale = start.pageScale * pinch.scale / start.gestureScale
            let document = document
            // Commit the final scale after the native recognizer finishes updating PDFView.
            Task { [weak self, weak pinch] in
                guard let self, let pinch, observedPinch === pinch,
                      self.document === document,
                      pinch.state == .possible || pinch.state == .ended else { return }
                scaleFactor = min(maxScaleFactor, max(minScaleFactor, scale))
            }
        case .cancelled, .failed:
            pinchStart = nil
        default:
            break
        }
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
        guard selectedRecognizedWord != nil else { return nil }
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
            actions.append(UIAction(title: String(localized: "Read Selection"), image: UIImage(systemName: "text.cursor")) {
                [weak self] _ in self?.readAloud?(.selection)
            })
            actions.append(UIAction(title: String(localized: "Read from Here"), image: UIImage(systemName: "play")) {
                [weak self] _ in self?.readAloud?(.fromSelection)
            })
        }
        return UIMenu(children: actions)
    }

    func editMenuInteraction(_ interaction: UIEditMenuInteraction, targetRectFor configuration: UIEditMenuConfiguration) -> CGRect {
        guard let active = selectedRecognizedWord else { return .null }
        let rect = active.word.regions.reduce(CGRect.null) { $0.union($1) }
        return convert(rect, from: active.page).intersection(bounds)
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
