@_spi(Reader) import EBook
@_spi(Reader) import EBookRendering
@_spi(Reader) import EBookRenderer
@_spi(Reader) import EBookSystemRenderer
import EBookLayout
import EBookStyles
import SwiftUI

// Offscreen cover generation and reference-image tests only.
extension EBookLayout {
    func draw(page index: Int, in context: CGContext, selection: Range<Int>? = nil,
              highlights: [Highlight] = [], rubyMatch: EBookChapter.RubySearchMatch? = nil,
              fillsPaper: Bool = true, tableOnly: Bool = false, origin: CGPoint = .zero) {
        let page = EBookNativePage(layout: self, index: index, selection: selection, highlights: highlights,
                                   rubyMatch: rubyMatch, fillsPaper: fillsPaper, tableOnly: tableOnly)
        EBookDisplayRenderer(system: SystemPageRenderer()).draw(EBookRenderSheet(page: page, origin: origin), in: context)
    }
}

struct EBookPageFrames: PreferenceKey {
    struct Address: Hashable, Sendable {
        let layout: ObjectIdentifier
        let page: Int
        let presentation: UUID
        var tableContent = false

        var table: Self { .init(layout: layout, page: page, presentation: presentation, tableContent: true) }
    }

    static let defaultValue: [Address: CGRect] = [:]

    static func reduce(value: inout [Address: CGRect], nextValue: () -> [Address: CGRect]) {
        value.merge(nextValue(), uniquingKeysWith: { _, next in next })
    }
}

/// Interaction and accessibility for a page drawn by the Metal surface.
struct EBookPageView: View {
    struct SpreadCompanion: Equatable {
        let layout: EBookLayout
        let crop: CGRect
        let selection: Range<Int>?
        let highlights: [EBookLayout.Highlight]
        let tableOffset: CGFloat

        static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.layout === rhs.layout && lhs.crop == rhs.crop &&
                lhs.selection == rhs.selection && lhs.highlights == rhs.highlights && lhs.tableOffset == rhs.tableOffset
        }
    }

    let layout: EBookLayout
    let index: Int
    var viewportCrop: CGRect?
    var spreadCompanion: SpreadCompanion?
    var spreadTableOffset: CGFloat = 0
    var artworkDrawnExternally = false
    var usesContinuousArtwork = false
    var selection: Range<Int>?
    // Keep selection available to the responder and accessibility without
    // invalidating the backing page when only the overlay moves.
    var overlaysSelection = false
    var paintedSelection: Range<Int>? { overlaysSelection ? nil : selection }
    var rubyMatch: EBookChapter.RubySearchMatch?
    var highlights: [EBookLayout.Highlight] = []
    var readingCaret: CGRect?
    var readingOffset: Int?
    var onReadingCursor: ((Int, ReaderPagePoint?) -> Void)?
    #if os(macOS)
    var spineDragActive: (() -> Bool)?
    #endif
    var onLinkPointer: (([Int]?, Bool) -> Void)?
    var onTextHit: ((EBookLayout.Hit, ReaderPagePoint?) -> Void)?
    var onGraphicalLink: ((EBookChapter.Link, ReaderPagePoint?) -> Void)?
    var onImageHit: ((ReaderPagePoint) -> Void)?
    var onOpenImage: ((EBookLayout.ImagePreview) -> Void)?
    var onOpenTable: ((EBookTableLayout.Fragment) -> Void)?
    var onBlankHit: (() -> Void)?
    var onOpenFormula: ((EBookLayout.EmbeddedFormula) -> Void)?
    var onSelection: ((Range<Int>?, Int?) -> Void)?
    var onTranslateSelection: (() -> Void)?
    var onAddSelectionToNote: (() -> Void)?
    var onReadSelection: (() -> Void)?
    var onReadFromHere: ((Int) -> Void)?
    var onWordPress: ((CGPoint) -> Void)?
    var onWordPressEnd: ((Bool) -> Void)?
    #if os(iOS)
    var onPadSelection: ((_ range: Range<Int>?, _ fromPencil: Bool) -> Void)?
    var onPadSelectionDrag: ((_ origin: CGPoint, _ current: CGPoint, _ beginsAtWord: Bool, _ fromPencil: Bool) -> Void)?
    var onPadSelectionEnd: ((_ cancelled: Bool, _ fromPencil: Bool) -> Void)?
    var onPadSelectionTap: (() -> Bool)?
    var onPadHighlightTap: ((PadHighlightHit?) -> Bool)?

    struct PadHighlightHit {
        let ids: Set<String>
        let rect: CGRect
    }
    #endif
    #if os(macOS)
    var onArrowKey: ((Bool) -> Void)?
    var onCopySelection: (() -> Void)?
    var spaceTurnsRight: Bool?
    var onPagePainted: (() -> Void)?
    var onShowContextActions: ((_ isSelected: Bool, _ highlightIDs: [String], _ windowPoint: CGPoint,
                                _ windowLine: CGRect?, _ lookup: (() -> Void)?) -> Bool)?
    var onDictionaryLookup: (() -> Void)?
    var onSelectLookupWord: ((_ range: Range<Int>, _ temporary: Bool) -> Void)?
    #endif
    var onSwipe: ((Bool) -> Void)?
    var hasMetalSurface = false
    var curlRight: Bool?
    var tableFocus: Int?
    var frameAddress: EBookPageFrames.Address?
    var onTablePan: ((CGFloat) -> Void)?
    var positionWriter: ReaderReadingPositionWriter?
    @State private var tableScroll = ScrollPosition()
    @State private var tableViewport = CGRect.zero
    @State private var tableScrollPhase: ScrollPhase = .idle
    @State private var tablePanOrigin: CGFloat?
    @State private var tableScrollSettling: Task<Void, Never>?

    enum UpdateKind { case unchanged, redraw, content }

    // Always replace the interaction callbacks. Only a different page needs
    // a new accessibility label, and only visible changes need a new bitmap.
    func updateKind(comparedTo previous: Self?) -> UpdateKind {
        guard let previous, previous.layout === layout, previous.index == index else { return .content }
        // A new presentation also needs a paint acknowledgement on macOS.
        if previous.frameAddress != frameAddress || previous.viewportCrop != viewportCrop
            || previous.spreadTableOffset != spreadTableOffset
            || previous.spreadCompanion != spreadCompanion || previous.artworkDrawnExternally != artworkDrawnExternally
            || previous.usesContinuousArtwork != usesContinuousArtwork
            || previous.paintedSelection != paintedSelection || previous.rubyMatch != rubyMatch || previous.highlights != highlights {
            return .redraw
        }
        return .unchanged
    }

    fileprivate var table: EBookLayout.TablePage? {
        layout.pages.indices.contains(index) ? layout.pages[index].table : nil
    }

    var usesContinuousTableSnapshot: Bool {
        usesContinuousArtwork && viewportCrop != nil && layout.writingMode == .horizontal && table != nil
    }

    var body: some View {
        if layout.pages.indices.contains(index) {
            let size = viewportCrop?.size ?? layout.pages[index].size.platformSize
            if let table {
                ZStack(alignment: .topLeading) {
                    Color.clear
                        .contentShape(Rectangle())
                        .onTapGesture { onBlankHit?() }
                        #if os(iOS)
                        .gesture(DragGesture(minimumDistance: 24).onEnded { drag in
                            let movement = drag.translation
                            guard abs(movement.width) > abs(movement.height) else { return }
                            onSwipe?(movement.width < 0)
                        }, including: onSwipe == nil ? .none : .all)
                        #endif
                    tableContent(table)
                        .position(x: table.frame.midX - (viewportCrop?.minX ?? 0),
                                  y: table.frame.midY - (viewportCrop?.minY ?? 0))
                }
                .frame(width: size.width, height: size.height)
                .clipped()
            } else {
                platformPage(size: size)
            }
        }
    }

    private var interactionPage: Self {
        guard table != nil, spreadCompanion != nil || usesContinuousTableSnapshot else { return self }
        var overlay = self
        overlay.spreadCompanion = nil
        overlay.artworkDrawnExternally = true
        return overlay
    }

    @ViewBuilder
    private func platformPage(size: CGSize) -> some View {
        let surface = EBookPlatformPage(page: interactionPage)
            .frame(width: size.width, height: size.height)
        if table != nil {
            surface.accessibilityActions { pageActions() }
        } else {
            surface.accessibilityRepresentation { accessibleBody(size: size) }
        }
    }

    @ViewBuilder
    private func accessibleBody(size: CGSize) -> some View {
        let viewport = viewportCrop ?? CGRect(origin: .zero, size: size)
        let blocks = layout.accessibilityBlocks(onPage: index, in: viewport.bookRect)
        if blocks.isEmpty {
            Color.clear
                .frame(width: size.width, height: size.height)
                .accessibilityElement()
                .accessibilityLabel(Text(verbatim: accessibilityText))
                .accessibilityAddTraits(.isStaticText)
                .accessibilityActions { pageActions() }
        } else {
            accessibleBlocks(blocks, in: viewport)
                .accessibilityElement(children: .contain)
        }
    }

    private func accessibleBlocks(_ blocks: [EBookLayout.AccessibilityBlock], in viewport: CGRect) -> some View {
        ZStack(alignment: .topLeading) {
            ForEach(Array(blocks.enumerated()), id: \.element.id) { order, block in
                let element = Color.clear
                    .frame(width: block.frame.width, height: block.frame.height)
                    .accessibilityElement()
                    .accessibilityLabel(Text(verbatim: block.label))
                    .accessibilitySortPriority(Double(blocks.count - order))
                    .position(x: block.frame.midX - viewport.minX, y: block.frame.midY - viewport.minY)
                if block.isImage {
                    if let link = block.link, case .graphic = link.activation, let onGraphicalLink {
                        element.accessibilityAddTraits([.isImage, .isLink])
                            .accessibilityAction { onGraphicalLink(link.destination, link.point) }
                    } else {
                        element.accessibilityAddTraits(.isImage)
                    }
                } else {
                    let tableSource: Range<Int>? = switch block.id {
                    case .cell(let source, _, _): source
                    default: nil
                    }
                    let formula = block.formula.flatMap { $0.canExpand ? $0 : nil }
                    let paragraph = element.accessibilityActions {
                        pageActions(in: block.source, tableSource: tableSource)
                        if block.link != nil, let formula, let onOpenFormula {
                            Button("Open Formula") { onOpenFormula(formula) }
                        }
                    }
                    if let link = block.link, case .text(let hit) = link.activation, let onTextHit {
                        accessibleHeading(paragraph.accessibilityAddTraits(.isLink)
                            .accessibilityAction { onTextHit(hit, link.point) }, level: block.headingLevel)
                    } else if let formula, let onOpenFormula {
                        accessibleHeading(paragraph.accessibilityAddTraits(.isButton)
                            .accessibilityAction { onOpenFormula(formula) }, level: block.headingLevel)
                    } else {
                        accessibleHeading(paragraph.accessibilityAddTraits(.isStaticText), level: block.headingLevel)
                    }
                }
            }
        }
        .frame(width: viewport.width, height: viewport.height, alignment: .topLeading)
    }

    private static let headingLevels: [AccessibilityHeadingLevel] = [.h1, .h2, .h3, .h4, .h5, .h6]

    @ViewBuilder
    private func accessibleHeading(_ element: some View, level: Int?) -> some View {
        if let level {
            element.accessibilityAddTraits(.isHeader).accessibilityHeading(Self.headingLevels[level - 1])
        } else {
            element
        }
    }

    @ViewBuilder
    private func pageActions(in paragraph: Range<Int>? = nil, tableSource: Range<Int>? = nil) -> some View {
        if paragraph.map({ selection?.overlaps($0) == true }) ?? true {
            if let onTranslateSelection {
                Button("Translate Selection", action: onTranslateSelection)
            }
            if let onAddSelectionToNote {
                Button("Add to Note", action: onAddSelectionToNote)
            }
            if let onReadSelection {
                Button("Read Selection", action: onReadSelection)
            }
        }
        if let onReadFromHere, let range = paragraph ?? layout.logicalRange(onPage: index), !range.isEmpty {
            Button("Read from Here") { onReadFromHere(range.lowerBound) }
        }
        if paragraph == nil, table == nil, let onOpenFormula {
            ForEach(layout.expandableFormulas(onPage: index)) { formula in
                Button(formula.formula.description) { onOpenFormula(formula) }
            }
        }
        if let onOpenTable, paragraph == nil || tableSource != nil {
            if let table {
                Button("Open Table") { onOpenTable(table.whole) }
            } else {
                ForEach(layout.pages[index].inlineTables.filter { tableSource == nil || $0.whole.source == tableSource },
                        id: \.whole.source) { table in
                    let caption = table.whole.cells.first(where: \.caption).map(layout.tableCellText) ?? ""
                    Button {
                        onOpenTable(table.whole)
                    } label: {
                        if caption.isEmpty { Text("Open Table") }
                        else { Text(verbatim: caption) }
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func tableContent(_ table: EBookLayout.TablePage) -> some View {
        let size = CGSize(width: table.fragment.width, height: table.fragment.height)
        if table.needsScroll {
            let axis: Axis = table.needsVerticalScroll ? .vertical : .horizontal
            ScrollView(axis == .vertical ? .vertical : .horizontal) {
                accessibleTable(size: size, table: table)
                    .background {
                        if let address = frameAddress {
                            GeometryReader { geometry in
                                Color.clear.preference(key: EBookPageFrames.self, value: [
                                    address.table: geometry.frame(in: .scrollView(axis: axis))
                                ])
                            }
                        }
                    }
            }
                .frame(width: table.frame.width, height: table.frame.height)
                .scrollPosition($tableScroll)
            .onChange(of: frameAddress, initial: true) { _, _ in
                clearTablePan()
                scrollTableToFocus()
            }
            .onChange(of: tableFocus) { _, _ in
                if !tableScroll.isPositionedByUser { scrollTableToFocus() }
            }
            .onScrollGeometryChange(for: CGRect.self) { $0.visibleRect } action: { old, visible in
                tableViewport = visible
                let previous = table.contentOffset(old.bookRect)
                guard onTablePan != nil, tableScroll.isPositionedByUser, tableScrollPhase == .idle,
                      old.size == visible.size, previous != table.contentOffset(visible.bookRect) else { return }
                if tablePanOrigin == nil { tablePanOrigin = previous }
                tableScrollSettling?.cancel()
                tableScrollSettling = Task { @MainActor in
                    do { try await Task.sleep(for: .milliseconds(160)) }
                    catch { return }
                    finishTablePan(at: table.contentOffset(tableViewport.bookRect))
                }
            }
            .onScrollPhaseChange { old, phase, context in
                tableScrollPhase = phase
                switch phase {
                case .tracking, .interacting:
                    tableScrollSettling?.cancel()
                    if tablePanOrigin == nil, onTablePan != nil {
                        tablePanOrigin = table.contentOffset(context.geometry.visibleRect.bookRect)
                    }
                case .idle:
                    if old == .interacting || old == .decelerating {
                        finishTablePan(at: table.contentOffset(context.geometry.visibleRect.bookRect))
                    }
                    else { clearTablePan() }
                case .decelerating:
                    break
                case .animating:
                    clearTablePan()
                @unknown default:
                    clearTablePan()
                }
            }
            .onReceive(NotificationCenter.default.publisher(for: ReaderReadingPositionWriter.captureVisiblePositions)) { event in
                guard let positionWriter, event.object as? ReaderReadingPositionWriter === positionWriter else { return }
                finishTablePan(at: table.contentOffset(tableViewport.bookRect))
            }
            .onChange(of: onTablePan != nil) { _, active in if !active { clearTablePan() } }
            .onDisappear { clearTablePan() }
        } else {
            accessibleTable(size: size, table: table)
        }
    }

    private func scrollTableToFocus() {
        guard let table, let tableFocus,
              let offset = layout.tableScrollOffset(for: tableFocus, onPage: index, rubyMatch: rubyMatch) else { return }
        if table.needsVerticalScroll { tableScroll.scrollTo(y: offset) }
        else { tableScroll.scrollTo(x: offset) }
    }

    private func clearTablePan() {
        tableScrollSettling?.cancel()
        tableScrollSettling = nil
        tablePanOrigin = nil
    }

    private func finishTablePan(at offset: CGFloat) {
        defer { clearTablePan() }
        guard let origin = tablePanOrigin, tableScroll.isPositionedByUser, abs(offset - origin) > 0.5 else { return }
        onTablePan?(offset)
    }

    private func accessibleTable(size: CGSize, table: EBookLayout.TablePage) -> some View {
        platformPage(size: size)
            .accessibilityElement(children: .contain)
            .accessibilityChildren {
                accessibleBlocks(layout.accessibilityTableBlocks(table.fragment), in: CGRect(origin: .zero, size: size))
            }
    }

    fileprivate func hit(_ point: CGPoint) {
        if let formula = formula(at: point), formula.canExpand {
            onOpenFormula?(formula)
            return
        }
        let original = uncroppedPoint(point)
        let hit = textHit(point)
        let pagePoint = layout.imagePoint(at: original.bookPoint, onPage: index)
        if let onOpenTable, let table = layout.tablePreview(at: original.bookPoint, onPage: index) {
            if let hit, layout.chapter.link(at: hit.logicalOffset, affinity: hit.affinity) != nil {
                onTextHit?(hit, pagePoint)
            } else {
                onOpenTable(table)
            }
            return
        }
        if table == nil, let image = layout.imagePreview(at: original.bookPoint, onPage: index) {
            if let link = layout.graphicalLink(at: original.bookPoint, onPage: index) {
                onGraphicalLink?(link, pagePoint)
            } else {
                onOpenImage?(image)
            }
            return
        }
        if let hit, let onReadingCursor, !hit.isRuby,
           layout.chapter.link(at: hit.logicalOffset, affinity: hit.affinity) == nil,
           let character = sourceCharacter(at: point) {
            onReadingCursor(character.lowerBound, pagePoint)
            return
        }
        if let hit { onTextHit?(hit, pagePoint) }
        else if let link = layout.graphicalLink(at: original.bookPoint, onPage: index) { onGraphicalLink?(link, pagePoint) }
        else if let pagePoint { onImageHit?(pagePoint) }
        else { onBlankHit?() }
    }

    fileprivate func uncroppedPoint(_ point: CGPoint) -> CGPoint {
        guard table == nil, let viewportCrop else { return point }
        return CGPoint(x: point.x + viewportCrop.minX, y: point.y + viewportCrop.minY)
    }

    #if os(iOS)
    fileprivate func padHighlight(at point: CGPoint, character: Range<Int>?) -> PadHighlightHit? {
        let original = uncroppedPoint(point)
        var ids = Set<String>()
        var target: CGRect?
        for highlight in highlights {
            guard let id = highlight.markID, character.map({ highlight.range.overlaps($0) }) ?? true else { continue }
            let rects = table == nil ? layout.selectionRects(for: highlight.range, onPage: index)
                : layout.tableSelectionRects(for: highlight.range, onPage: index)
            guard let rect = rects.first(where: { $0.contains(original.bookPoint) })?.platformRect else { continue }
            ids.insert(id)
            target = target.map { $0.union(rect) } ?? rect
        }
        return target.map { PadHighlightHit(ids: ids, rect: $0) }
    }
    #endif

    fileprivate func textHit(_ point: CGPoint) -> EBookLayout.Hit? {
        table == nil ? layout.hit(at: uncroppedPoint(point).bookPoint, onPage: index) : layout.tableHit(at: point.bookPoint, onPage: index)
    }

    private func formula(at point: CGPoint) -> EBookLayout.EmbeddedFormula? {
        table == nil ? layout.formula(at: uncroppedPoint(point).bookPoint, onPage: index) : layout.tableFormula(at: point.bookPoint, onPage: index)
    }

    func word(at point: CGPoint) -> Range<Int>? { word(at: point, character: sourceCharacter(at: point)) }

    func sourceCharacter(at point: CGPoint) -> Range<Int>? {
        layout.sourceCharacter(at: uncroppedPoint(point).bookPoint, onPage: index, inTableFragment: table != nil)
    }

    func word(at point: CGPoint, character: Range<Int>?) -> Range<Int>? {
        if let formula = formula(at: point) { return formula.formula.range }
        guard let hit = textHit(point), !hit.isRuby else { return nil }
        let cell = table == nil ? layout.inlineTableCell(at: uncroppedPoint(point).bookPoint, onPage: index)
            : layout.tableCell(at: point.bookPoint, onPage: index)
        let bounds = cell?.source.range ?? 0..<layout.chapter.text.length
        guard !bounds.isEmpty else { return nil }
        let position = min(character?.lowerBound ?? hit.logicalOffset, bounds.upperBound - 1)
        return layout.chapter.word(at: position, in: bounds)
    }

    #if os(macOS)
    fileprivate struct DictionaryWord {
        let range: Range<Int>
        let text: String
        let rect: CGRect
        let presentation: EBookLayout.DictionaryPresentation?
        let baseline: CGPoint?
    }

    fileprivate func dictionaryWord(at point: CGPoint, character: Range<Int>? = nil) -> DictionaryWord? {
        guard onSelectLookupWord != nil, let character = character ?? sourceCharacter(at: point),
              formula(at: point) == nil, let word = word(at: point, character: character), !word.isEmpty else { return nil }
        let origin = table == nil ? viewportCrop?.origin ?? .zero : .zero
        let rects = table == nil ? layout.selectionRects(for: word, onPage: index)
            : layout.tableSelectionRects(for: word, onPage: index)
        guard let rect = rects.first(where: { $0.contains(uncroppedPoint(point).bookPoint) }) ?? rects.first else { return nil }
        let text = (layout.chapter.text.string as NSString).substring(with: NSRange(word))
        let presentation = layout.dictionaryPresentation(for: word, word: text, onPage: index,
                                                         at: uncroppedPoint(point).bookPoint, inTableFragment: table != nil)
        let baseline = presentation.map { CGPoint(x: $0.baseline.x - origin.x, y: $0.baseline.y - origin.y) }
        return DictionaryWord(range: word, text: text, rect: rect.platformRect.offsetBy(dx: -origin.x, dy: -origin.y),
                              presentation: presentation, baseline: baseline)
    }
    #endif

    fileprivate var accessibilityText: String {
        let text = layout.accessibilityText(onPage: index)
        if text.isEmpty { return String(appLocalized: "Page \(index + 1)") }
        return text
    }
}

#if os(macOS)
import AppKit

extension EnvironmentValues {
    @Entry var readerUsesSharedPaper = false
}

@MainActor
protocol EBookSelectionHitTarget: AnyObject {
    func containsSelection(at windowPoint: CGPoint) -> Bool
}

private struct EBookPlatformPage: NSViewRepresentable {
    let page: EBookPageView
    func makeNSView(context: Context) -> Surface {
        Surface(frame: .zero)
    }

    func updateNSView(_ view: Surface, context: Context) {
        let update = page.updateKind(comparedTo: view.page)
        view.page = page
        if update == .content {
            view.setAccessibilityElement(page.table == nil)
            view.setAccessibilityRole(.staticText)
            view.setAccessibilityLabel(page.table == nil ? page.accessibilityText : nil)
        }
        if update != .unchanged { view.needsDisplay = true }
    }

    final class Surface: NSView, EBookSelectionHitTarget {
        var page: EBookPageView? {
            didSet {
                if oldValue?.layout !== page?.layout || oldValue?.index != page?.index
                    || oldValue?.viewportCrop != page?.viewportCrop {
                    currentLink = nil
                    pressedLink = nil
                    cancelLookup()
                } else if page?.onDictionaryLookup == nil {
                    cancelLookup()
                }
            }
        }
        private var anchor: Int?
        private var origin: CGPoint?
        private var selecting = false
        private var lookupConsumedPress = false
        private let dictionaryPress = ReaderDictionaryPress()

        override var isFlipped: Bool { true }
        override var isOpaque: Bool { false }
        override var acceptsFirstResponder: Bool { page?.onArrowKey != nil }

        override func draw(_ dirtyRect: NSRect) {
            if let painted = page?.onPagePainted { DispatchQueue.main.async { painted() } }
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if window == nil { cancelLookup() }
        }

        func containsSelection(at windowPoint: CGPoint) -> Bool {
            let point = convert(windowPoint, from: nil)
            guard bounds.contains(point), let page, let selection = page.selection,
                  let offset = page.sourceCharacter(at: point)?.lowerBound else { return false }
            return selection.contains(offset)
        }

        private var linkTracking: NSTrackingArea?
        private var currentLink: [Int]?
        private var pressedLink: [Int]?

        override func updateTrackingAreas() {
            super.updateTrackingAreas()
            if let linkTracking { removeTrackingArea(linkTracking) }
            let area = NSTrackingArea(rect: .zero, options: [.inVisibleRect, .activeInKeyWindow,
                .mouseEnteredAndExited, .mouseMoved, .cursorUpdate, .enabledDuringMouseDrag], owner: self, userInfo: nil)
            addTrackingArea(area)
            linkTracking = area
        }

        private func trackLink(_ event: NSEvent, pressing: Bool = false, leaving: Bool = false) {
            guard let page, let update = page.onLinkPointer else { return }
            let point = convert(event.locationInWindow, from: nil)
            let path = !leaving && bounds.contains(point) ? page.sourceCharacter(at: point).flatMap {
                page.layout.chapter.links(overlapping: $0).last?.path
            } : nil
            if !leaving || currentLink != nil {
                (path == nil ? NSCursor.arrow : NSCursor.pointingHand).set()
            }
            if pressing { pressedLink = path }
            guard path != currentLink || pressing || pressedLink != nil else { return }
            currentLink = path
            update(path, path != nil && pressedLink == path)
        }

        override func mouseMoved(with event: NSEvent) { trackLink(event) }
        override func mouseEntered(with event: NSEvent) { trackLink(event) }
        override func mouseExited(with event: NSEvent) { trackLink(event, leaving: true) }
        override func cursorUpdate(with event: NSEvent) {
            if page?.onLinkPointer != nil { trackLink(event) }
            else { super.cursorUpdate(with: event) }
        }

        override func mouseDown(with event: NSEvent) {
            if acceptsFirstResponder, let window, window.firstResponder !== self {
                window.makeFirstResponder(self)
            }
            cancelLookup()
            lookupConsumedPress = false
            let point = convert(event.locationInWindow, from: nil)
            trackLink(event, pressing: true)
            origin = point
            anchor = page?.textHit(point)?.logicalOffset
            selecting = event.clickCount > 1
            if selecting {
                if let word = page?.word(at: point) { page?.onSelection?(word, nil) }
            } else if page?.onDictionaryLookup != nil {
                dictionaryPress.begin(event) { [weak self] in
                    guard let self, origin != nil, window?.isKeyWindow == true, !isHiddenOrHasHiddenAncestor,
                          let word = page?.dictionaryWord(at: point) else { return }
                    showLookup(word, consumingPress: true)
                }
            }
        }

        override func mouseDragged(with event: NSEvent) {
            // The window monitor already queued this drag for the next display tick.
            if page?.spineDragActive?() == true {
                cancelLookup()
                if pressedLink != nil || currentLink != nil { page?.onLinkPointer?(nil, false) }
                if currentLink != nil { NSCursor.arrow.set() }
                pressedLink = nil
                currentLink = nil
                anchor = nil
                origin = nil
                selecting = true
                return
            }
            trackLink(event)
            let point = convert(event.locationInWindow, from: nil)
            guard !lookupConsumedPress, let origin, hypot(point.x - origin.x, point.y - origin.y) >= 3 else { return }
            cancelLookup()
            guard let anchor, let end = page?.textHit(point)?.logicalOffset, anchor != end else { return }
            selecting = true
            page?.onSelection?(min(anchor, end)..<max(anchor, end), nil)
        }

        override func mouseUp(with event: NSEvent) {
            dictionaryPress.update(event)
            if pressedLink != nil { page?.onLinkPointer?(currentLink, false) }
            pressedLink = nil
            cancelLookup()
            if !selecting && !lookupConsumedPress { page?.hit(convert(event.locationInWindow, from: nil)) }
            lookupConsumedPress = false
            selecting = false
            anchor = nil
            origin = nil
        }

        override func performKeyEquivalent(with event: NSEvent) -> Bool {
            guard window?.firstResponder === self,
                  event.modifierFlags.intersection([.command, .control, .option, .shift]) == .command,
                  event.charactersIgnoringModifiers?.lowercased() == "c", let copy = page?.onCopySelection
            else { return super.performKeyEquivalent(with: event) }
            copy()
            return true
        }

        override func keyDown(with event: NSEvent) {
            let right: Bool? = switch event.keyCode {
            case 123: false
            case 124: true
            default: event.charactersIgnoringModifiers == " " ? page?.spaceTurnsRight : nil
            }
            if event.keyCode == 123 || event.keyCode == 124,
               event.modifierFlags.intersection([.command, .control, .option, .shift]) == .option,
               let page, let offset = page.readingOffset, let move = page.onReadingCursor {
                let text = page.layout.chapter.text.string as NSString
                let next = event.keyCode == 124 ? NSMaxRange(text.rangeOfComposedCharacterSequence(at: offset))
                    : offset > 0 ? text.rangeOfComposedCharacterSequence(at: offset - 1).location : offset
                if page.layout.logicalRange(onPage: page.index)?.contains(next) == true { move(next, nil) }
                return
            }
            if let turn = page?.onArrowKey, let right,
               event.modifierFlags.intersection([.command, .control, .option, .shift]).isEmpty {
                if !event.isARepeat { turn(right) }
                return
            }
            super.keyDown(with: event)
        }

        override func quickLook(with event: NSEvent) {
            if lookupConsumedPress { return }
            let point = convert(event.locationInWindow, from: nil)
            if !selecting, bounds.contains(point), let word = page?.dictionaryWord(at: point) {
                showLookup(word, consumingPress: origin != nil && NSEvent.pressedMouseButtons & 1 != 0)
            } else {
                super.quickLook(with: event)
            }
        }

        private func cancelLookup() {
            dictionaryPress.cancel()
        }

        private func showLookup(_ word: EBookPageView.DictionaryWord, consumingPress: Bool) {
            guard let page, word.rect.intersects(bounds) else { return }
            cancelLookup()
            if consumingPress {
                lookupConsumedPress = true
                page.onDictionaryLookup?()
            }
            page.onSelectLookupWord?(word.range, false)
            showWordDefinition(word)
        }

        private func showWordDefinition(_ word: EBookPageView.DictionaryWord) {
            let rect = word.rect.intersection(bounds)
            guard !rect.isNull, !rect.isEmpty else { return }
            if let presentation = word.presentation, let baseline = word.baseline, bounds.contains(baseline) {
                let style = presentation.typeface
                var traits: NSFontTraitMask = []
                if style?.bold == true { traits.insert(.boldFontMask) }
                if style?.italic == true { traits.insert(.italicFontMask) }
                let families = (style?.families ?? []) + ["Georgia"]
                let font = families.lazy.compactMap { family in
                    NSFontManager.shared.font(withFamily: family, traits: traits, weight: 5, size: 18)
                        ?? NSFont(name: family, size: 18)
                }.first ?? NSFont.systemFont(ofSize: 18)
                var frame = word.rect
                frame.size.width = presentation.advance ?? frame.width
                ReaderDictionaryPresentation(word: word.text, font: font, rect: frame, flipped: isFlipped,
                                             baseline: baseline, original: presentation.lookupFont).show(in: self)
                return
            }
            // A rotated or split word has no single horizontal baseline.
            let query = NSAttributedString(string: word.text, attributes: [
                .font: NSFont.systemFont(ofSize: 0.1), .foregroundColor: NSColor.clear
            ])
            showDefinition(for: query, range: NSRange(location: 0, length: query.length),
                           options: [.presentationType: NSView.DefinitionPresentationType.overlay.rawValue]) { _ in
                CGPoint(x: rect.midX, y: rect.midY)
            }
        }

        override func menu(for event: NSEvent) -> NSMenu? {
            let point = convert(event.locationInWindow, from: nil)
            guard let page else { return super.menu(for: event) }
            guard let character = page.sourceCharacter(at: point) else {
                _ = page.onShowContextActions?(false, [], event.locationInWindow, nil, nil)
                return super.menu(for: event)
            }
            let offset = character.lowerBound
            let selected = page.selection?.contains(offset) == true
            let ids = page.highlights.filter { $0.range.contains(offset) }.compactMap(\.markID)
            if selected || !ids.isEmpty {
                var lookup: (() -> Void)?
                if selected, let range = page.selection, let word = page.dictionaryWord(at: point, character: character),
                   range == word.range || (range.count <= 132 && range.contains(word.range.lowerBound)
                    && ReaderWordSelection.dictionaryTerm((page.layout.chapter.text.string as NSString)
                        .substring(with: NSRange(range))) == word.text) {
                    lookup = { [weak self] in self?.showWordDefinition(word) }
                }
                let original = page.uncroppedPoint(point)
                let boxes = page.table == nil ? page.layout.selectionRects(for: character, onPage: page.index)
                    : page.layout.tableSelectionRects(for: character, onPage: page.index)
                let line = (boxes.first { $0.contains(original.bookPoint) } ?? boxes.first).map {
                    convert($0.platformRect.offsetBy(dx: point.x - original.x, dy: point.y - original.y), to: nil)
                }
                if page.onShowContextActions?(selected, ids, event.locationInWindow, line, lookup) == true { return nil }
            } else if let word = page.dictionaryWord(at: point, character: character),
                      let select = page.onSelectLookupWord, let showActions = page.onShowContextActions {
                select(word.range, true)
                if showActions(true, [], event.locationInWindow, convert(word.rect, to: nil),
                               { [weak self] in self?.showWordDefinition(word) }) {
                    return nil
                }
            } else {
                _ = page.onShowContextActions?(false, [], event.locationInWindow, nil, nil)
            }
            let menu = NSMenu()
            if let read = page.onReadFromHere { addAction(String(appLocalized: "Read from Here"), to: menu) { read(offset) } }
            return menu.items.isEmpty ? super.menu(for: event) : menu
        }

        private func addAction(_ title: String, to menu: NSMenu, perform: @escaping () -> Void) {
            let item = menu.addItem(withTitle: title, action: #selector(performMenuAction(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = perform
        }

        @objc private func performMenuAction(_ item: NSMenuItem) {
            (item.representedObject as? () -> Void)?()
        }
    }
}
#elseif os(iOS)
import UIKit

/// Keep the transition above both the native responder and Metal tiles.
struct EBookTurnOverlay: UIViewRepresentable {
    let page: EBookPageView

    func makeUIView(context: Context) -> Surface {
        let view = Surface()
        view.isUserInteractionEnabled = false
        view.clipsToBounds = true
        return view
    }

    func updateUIView(_ view: Surface, context: Context) {
        view.configure(page)
    }

    final class Surface: UIView {
        private var page: EBookPageView?
        private let fold = CAGradientLayer()

        // Sweep a narrow paper edge over the live destination. The compositor
        // moves the shadow without freezing either page into a full-size image.
        private func revealLivePage(right: Bool) {
            let width = min(bounds.width * 0.12, 100)
            let start = -width / 2, end = bounds.width + width / 2
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            if fold.superlayer == nil { layer.addSublayer(fold) }
            fold.colors = [UIColor.clear.cgColor, UIColor.black.withAlphaComponent(0.15).cgColor,
                           UIColor.white.withAlphaComponent(0.18).cgColor, UIColor.clear.cgColor]
            fold.locations = [0, 0.55, 0.58, 1]
            fold.startPoint = CGPoint(x: right ? 1 : 0, y: 0.5)
            fold.endPoint = CGPoint(x: right ? 0 : 1, y: 0.5)
            fold.bounds = CGRect(x: 0, y: 0, width: width, height: bounds.height)
            // Keep the model layer outside the view even when the window grows.
            fold.position = CGPoint(x: start, y: bounds.midY)
            let sweep = CABasicAnimation(keyPath: "position.x")
            sweep.fromValue = right ? end : start
            sweep.toValue = right ? start : end
            sweep.duration = 0.30
            sweep.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            fold.add(sweep, forKey: "turn")
            CATransaction.commit()
        }

        func configure(_ next: EBookPageView) {
            let previous = page
            page = next
            guard let previous, previous.index != next.index || previous.layout.chapter.spineIndex != next.layout.chapter.spineIndex else { return }
            fold.removeAllAnimations()
            guard let right = next.curlRight, window != nil, !bounds.isEmpty, !UIAccessibility.isReduceMotionEnabled,
                  previous.spreadCompanion == nil, next.spreadCompanion == nil,
                  previous.layout.pages[previous.index].size == next.layout.pages[next.index].size else { return }
            revealLivePage(right: right)
        }
    }
}

private struct EBookPlatformPage: UIViewRepresentable {
    let page: EBookPageView
    func makeUIView(context: Context) -> Surface {
        let view = Surface(frame: .zero)
        view.isOpaque = false
        view.accessibilityTraits = .staticText
        let tap = UITapGestureRecognizer(target: view, action: #selector(Surface.didTap(_:)))
        let select = UILongPressGestureRecognizer(target: view, action: #selector(Surface.didSelect(_:)))
        tap.require(toFail: select)
        view.addGestureRecognizer(tap)
        view.addGestureRecognizer(select)
        if UIDevice.current.userInterfaceIdiom == .pad {
            select.delegate = view
            select.allowableMovement = 8
            select.allowedTouchTypes = [NSNumber(value: UITouch.TouchType.direct.rawValue),
                                        NSNumber(value: UITouch.TouchType.pencil.rawValue)]
            let pointerDrag = UIPanGestureRecognizer(target: view, action: #selector(Surface.didDragSelection(_:)))
            pointerDrag.allowedTouchTypes = [NSNumber(value: UITouch.TouchType.indirectPointer.rawValue),
                                             NSNumber(value: UITouch.TouchType.pencil.rawValue)]
            pointerDrag.maximumNumberOfTouches = 1
            pointerDrag.delegate = view
            tap.require(toFail: pointerDrag)
            view.addGestureRecognizer(pointerDrag)
        }
        for direction in [UISwipeGestureRecognizer.Direction.left, .right] {
            let swipe = UISwipeGestureRecognizer(target: view, action: #selector(Surface.didSwipe(_:)))
            swipe.direction = direction
            if UIDevice.current.userInterfaceIdiom == .pad {
                swipe.allowedTouchTypes = [NSNumber(value: UITouch.TouchType.direct.rawValue),
                                           NSNumber(value: UITouch.TouchType.indirectPointer.rawValue)]
            }
            swipe.require(toFail: select)
            view.addGestureRecognizer(swipe)
        }
        return view
    }

    func updateUIView(_ view: Surface, context: Context) {
        view.configure(page)
    }

    final class Surface: UIView, UIGestureRecognizerDelegate {
        private struct PadPress {
            let origin: CGPoint
            let anchor: Int
            let fromPencil: Bool
            var word: Range<Int>?
            var dragging = false
        }

        private var page: EBookPageView?
        private var selectedWord: (word: Range<Int>, displayed: Range<Int>)?
        private var press: PadPress?
        private var movingCursor = false

        func configure(_ next: EBookPageView) {
            let previous = page
            let update = next.updateKind(comparedTo: previous)
            page = next
            if update == .content {
                isAccessibilityElement = next.table == nil
                accessibilityLabel = next.table == nil ? next.accessibilityText : nil
            }
            if update != .unchanged { setNeedsDisplay() }
            for gesture in gestureRecognizers ?? [] where gesture is UISwipeGestureRecognizer {
                gesture.isEnabled = next.onSwipe != nil && next.table?.needsHorizontalScroll != true
            }
        }

        @objc func didTap(_ gesture: UITapGestureRecognizer) {
            let point = gesture.location(in: self)
            guard let page else { return }
            if let highlightTap = page.onPadHighlightTap {
                let character = page.sourceCharacter(at: point)
                if let character, page.selection?.contains(character.lowerBound) == true,
                   page.onPadSelectionTap?() == true { return }
                if highlightTap(page.padHighlight(at: point, character: character)) { return }
            }
            page.hit(point)
        }

        @objc func didSwipe(_ gesture: UISwipeGestureRecognizer) {
            page?.onSwipe?(gesture.direction == .left)
        }

        @objc func didSelect(_ gesture: UILongPressGestureRecognizer) {
            guard let page else { return }
            let point = gesture.location(in: self)
            if UIDevice.current.userInterfaceIdiom == .pad {
                if gesture.state == .began {
                    movingCursor = page.onReadingCursor != nil
                        && page.readingCaret?.insetBy(dx: -12, dy: -6).contains(page.uncroppedPoint(point)) == true
                }
                if movingCursor {
                    if gesture.state == .changed || gesture.state == .ended,
                       let offset = page.sourceCharacter(at: point)?.lowerBound, offset != page.readingOffset {
                        page.onReadingCursor?(offset, nil)
                    }
                    if gesture.state != .began && gesture.state != .changed {
                        movingCursor = false
                        press = nil
                    }
                    return
                }
                switch gesture.state {
                case .began:
                    guard let press else { return }
                    let word = page.word(at: press.origin)
                    self.press?.word = word
                    if let word { page.onPadSelection?(word, press.fromPencil) }
                case .changed:
                    movePadPress(to: point, on: page)
                case .ended:
                    movePadPress(to: point, on: page)
                    endPadPress(on: page, cancelled: false)
                case .cancelled, .failed:
                    endPadPress(on: page, cancelled: true)
                default: break
                }
                return
            }
            if let onWordPress = page.onWordPress {
                switch gesture.state {
                case .began: onWordPress(page.uncroppedPoint(point))
                case .ended: page.onWordPressEnd?(false)
                case .cancelled: page.onWordPressEnd?(true)
                default: break
                }
                return
            }
            switch gesture.state {
            case .began:
                let character = page.sourceCharacter(at: point)
                selectedWord = page.word(at: point, character: character).map { ($0, $0) }
                if let selectedWord { page.onSelection?(selectedWord.word, character?.lowerBound) }
            case .changed:
                if let selectedWord, let hit = page.textHit(point), !hit.isRuby {
                    let word = selectedWord.word
                    let range = min(word.lowerBound, hit.logicalOffset)..<max(word.upperBound, hit.logicalOffset)
                    if range != selectedWord.displayed {
                        self.selectedWord?.displayed = range
                        page.onSelection?(range, nil)
                    }
                }
            case .ended, .cancelled, .failed: selectedWord = nil
            default: break
            }
        }

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
            guard let page, page.onPadSelection != nil else { return false }
            let point = touch.location(in: self)
            guard page.sourceCharacter(at: point) != nil, let hit = page.textHit(point), !hit.isRuby else { return false }
            press = PadPress(origin: point, anchor: hit.logicalOffset, fromPencil: touch.type == .pencil)
            return true
        }

        @objc func didDragSelection(_ gesture: UIPanGestureRecognizer) {
            guard let page else { return }
            switch gesture.state {
            case .began, .changed:
                movePadPress(to: gesture.location(in: self), on: page)
            case .ended:
                movePadPress(to: gesture.location(in: self), on: page)
                endPadPress(on: page, cancelled: false)
            case .cancelled, .failed:
                endPadPress(on: page, cancelled: true)
            default: break
            }
        }

        private func movePadPress(to point: CGPoint, on page: EBookPageView) {
            guard let press, press.dragging || hypot(point.x - press.origin.x, point.y - press.origin.y) >= 3 else { return }
            self.press?.dragging = true
            if let drag = page.onPadSelectionDrag {
                drag(page.uncroppedPoint(press.origin), page.uncroppedPoint(point), press.word != nil, press.fromPencil)
            } else if let hit = page.textHit(point), !hit.isRuby {
                let anchor = press.word ?? press.anchor..<press.anchor
                let range = min(anchor.lowerBound, hit.logicalOffset)..<max(anchor.upperBound, hit.logicalOffset)
                page.onPadSelection?(range.isEmpty ? nil : range, press.fromPencil)
            }
        }

        private func endPadPress(on page: EBookPageView, cancelled: Bool) {
            guard let press else { return }
            self.press = nil
            guard press.dragging || press.word != nil else { return }
            page.onPadSelectionEnd?(cancelled, press.fromPencil)
        }
    }
}
#endif

#if os(macOS)
/// Coordinates are local to the presenting viewport. Keep the arrow aligned
/// with the click, using only the clicked line for vertical clearance.
struct ReaderSelectionAnchor {
    let rect: CGRect
    let prefersAbove: Bool

    init?(click: CGPoint, line: CGRect?, viewport: CGRect, flipped: Bool) {
        guard viewport.contains(click) else { return nil }
        let clipped = line?.intersection(viewport) ?? .null
        let hit = clipped.isEmpty ? CGRect(x: click.x, y: click.y - 1, width: 2, height: 2) : clipped
        rect = CGRect(x: click.x - 1, y: hit.minY - 4, width: 2, height: hit.height + 8)
        let low = rect.minY - viewport.minY
        let high = viewport.maxY - rect.maxY
        let above = flipped ? low : high
        let below = flipped ? high : low
        // Allow for the 24-point palette, both 12-point insets and the arrow.
        prefersAbove = above >= 24 + 2 * 12 + 12 || above >= below
    }
}

/// Both readers use the same language-action slot and markup palette.
struct ReaderSelectionButtons: View {
    let canMark: Bool
    var selectedColor: ReaderTextMark.Color?
    var underlined = false
    var paletteName: (ReaderTextMark.Color) -> String = { $0.name }
    let apply: (ReaderTextMark.Color?) -> Void
    let copy: () -> Void
    let lookup: (() -> Void)?
    let translate: (() -> Void)?

    var body: some View {
        Group {
            if canMark {
                ForEach(ReaderTextMark.Color.allCases) { color in
                    let name = Text(paletteName(color))
                    let selected = color == selectedColor
                    Button {
                        apply(color)
                    } label: {
                        Circle().fill(Color(cgColor: color.epubColor().systemColor))
                            .frame(width: 15, height: 15)
                            .overlay {
                                if selected {
                                    Image(systemName: "checkmark")
                                        .font(.system(size: 10, weight: .semibold))
                                        .foregroundStyle(.black)
                                }
                            }
                            .frame(width: 24, height: 24)
                            .contentShape(Rectangle())
                    }
                    .accessibilityLabel(name)
                    .accessibilityAddTraits(selected ? .isSelected : [])
                    .help(name)
                }
                Button("Underline", systemImage: "underline") {
                    apply(nil)
                }
                .foregroundStyle(underlined ? Color.accentColor : Color.primary)
                .help("Underline")
                Divider().frame(height: 18)
            }
            Button("Copy Selection", systemImage: "document.on.document", action: copy)
                .help("Copy Selection")
            if let lookup {
                Button("Look Up", systemImage: "book", action: lookup).help("Look Up")
            } else if let translate {
                Button("Translate Selection", systemImage: "translate", action: translate).help("Translate Selection")
            }
        }
    }
}
#endif
