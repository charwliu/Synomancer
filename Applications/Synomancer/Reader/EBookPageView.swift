@_spi(Reader) import EBook
@_spi(Reader) import EBookRenderer
@_spi(Reader) import EBookMVGRenderer
@_spi(Reader) import EBookSystemRenderer
import EBookLayout
import EBookStyles
import SwiftUI

enum ReaderPageRenderer {
    private static let system = SystemPageRenderer()
    static let display = EBookDisplayRenderer(system: system)

    @discardableResult
    static func drawPages(_ sheets: [EBookRenderSheet], in context: CGContext) -> Bool {
        if sheets.count == 1, let sheet = sheets.first, sheet.clip == nil,
           drawText(sheet.page, at: sheet.origin, in: context) { return true }
        return display.draw(sheets, in: context)
    }

    static func drawText(_ page: EBookNativePage, at origin: CGPoint = .zero, scrollCrop: CGRect? = nil,
                         in context: CGContext) -> Bool {
        let transform = context.ctm
        guard transform.b == 0, transform.c == 0, transform.a > 0, transform.a == abs(transform.d) else { return false }
        do {
            let snapshot: EBookTextPageSnapshot?
            if page.tableOnly {
                snapshot = try EBookTextPageSnapshot(page, pixelsPerPoint: transform.a)
            } else if scrollCrop != nil {
                snapshot = try EBookTextPageSnapshot(continuous: page, pixelsPerPoint: transform.a)
            } else {
                snapshot = try EBookTextPageSnapshot(paginatedInline: page, pixelsPerPoint: transform.a)
            }
            guard let snapshot, scrollCrop == nil || snapshot.crop == scrollCrop else { return false }
            try system.draw(snapshot, at: origin, in: context)
            return true
        } catch {
            return false
        }
    }
}

extension EBookLayout {
    func draw(page index: Int, in context: CGContext, selection: Range<Int>? = nil,
              highlights: [Highlight] = [], rubyMatch: EBookChapter.RubySearchMatch? = nil,
              fillsPaper: Bool = true, tableOnly: Bool = false, origin: CGPoint = .zero) {
        let page = EBookNativePage(layout: self, index: index, selection: selection, highlights: highlights,
                                   rubyMatch: rubyMatch, fillsPaper: fillsPaper, tableOnly: tableOnly)
        ReaderPageRenderer.display.draw(EBookRenderSheet(page: page, origin: origin), in: context)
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

/// A native drawing surface for one page of a laid-out EPUB chapter.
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
    var playback: EBookImagePlayback?
    var animationRevision: UInt64 = 0
    var artworkDrawnExternally = false
    var usesContinuousArtwork = false
    var selection: Range<Int>?
    // Keep selection available to the responder and accessibility without
    // invalidating the backing page when only the overlay moves.
    var overlaysSelection = false
    var metalOnly = false
    var paintedSelection: Range<Int>? { overlaysSelection ? nil : selection }
    var rubyMatch: EBookChapter.RubySearchMatch?
    var highlights: [EBookLayout.Highlight] = []
    var readingCaret: CGRect?
    var readingOffset: Int?
    var onReadingCursor: ((Int, ReaderPagePoint?) -> Void)?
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
                                _ lookup: (() -> Void)?) -> Bool)?
    var onDictionaryLookup: (() -> Void)?
    var onSelectLookupWord: ((Range<Int>) -> Void)?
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
        if previous.playback !== playback || previous.animationRevision != animationRevision
            || previous.frameAddress != frameAddress || previous.viewportCrop != viewportCrop
            || previous.spreadTableOffset != spreadTableOffset
            || previous.spreadCompanion != spreadCompanion || previous.artworkDrawnExternally != artworkDrawnExternally
            || previous.usesContinuousArtwork != usesContinuousArtwork
            || previous.metalOnly != metalOnly || (!metalOnly && previous.readingCaret != readingCaret)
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
                    // The table surface stays fragment-local for gestures and accessibility.
                    // Paint the shared page or spread behind the transparent interaction surface.
                    if let spreadCompanion, !metalOnly {
                        Canvas { graphics, _ in
                            graphics.withCGContext { context in
                                capturingImages { drawSpread(spreadCompanion, in: context, fillsPaper: true) }
                            }
                        }
                        .allowsHitTesting(false)
                    } else if !metalOnly, usesContinuousTableSnapshot, let viewportCrop {
                        let offset = table.contentOffset(tableViewport.bookRect)
                        Canvas { graphics, _ in
                            graphics.withCGContext { context in
                                let page = EBookNativePage(layout: layout, index: index, selection: paintedSelection,
                                                           highlights: highlights, rubyMatch: rubyMatch, tableOffset: offset)
                                capturingImages {
                                    if !ReaderPageRenderer.drawText(page, scrollCrop: viewportCrop, in: context) {
                                        ReaderPageRenderer.display.draw(EBookRenderSheet(page: page, clip: viewportCrop), in: context)
                                    }
                                }
                            }
                        }
                        .allowsHitTesting(false)
                    }
                    (metalOnly || artworkDrawnExternally || spreadCompanion != nil || usesContinuousTableSnapshot ? Color.clear
                        : Color(cgColor: EBookTypography.background(layout.configuration.appearance.theme).systemColor))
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

    private func drawSpread(_ spreadCompanion: SpreadCompanion, in context: CGContext, fillsPaper: Bool) {
        let leading = EBookNativePage(layout: layout, index: index, selection: paintedSelection, highlights: highlights,
                                      rubyMatch: rubyMatch, fillsPaper: fillsPaper, tableOffset: spreadTableOffset)
        let following = EBookNativePage(layout: spreadCompanion.layout, index: 0,
                                        selection: spreadCompanion.selection, highlights: spreadCompanion.highlights,
                                        fillsPaper: false, tableOffset: spreadCompanion.tableOffset)
        ReaderPageRenderer.display.draw([EBookRenderSheet(page: leading),
                                         EBookRenderSheet(page: following, clip: spreadCompanion.crop)], in: context)
    }

    private func capturingImages(_ body: () -> Void) {
        if let playback { playback.capture(body) } else { body() }
    }

    fileprivate func draw(in context: CGContext, fillsPaper: Bool = true) {
        guard !metalOnly else { return }
        capturingImages { drawContents(in: context, fillsPaper: fillsPaper) }
    }

    private func drawContents(in context: CGContext, fillsPaper: Bool) {
        let crop = table == nil ? viewportCrop : nil
        if let spreadCompanion {
            drawSpread(spreadCompanion, in: context, fillsPaper: fillsPaper)
        } else if !artworkDrawnExternally {
            let page = EBookNativePage(layout: layout, index: index, selection: paintedSelection, highlights: highlights,
                                       rubyMatch: rubyMatch, fillsPaper: fillsPaper, tableOnly: table != nil)
            let painted = (crop == nil || usesContinuousArtwork)
                && ReaderPageRenderer.drawText(page, scrollCrop: crop, in: context)
            if !painted {
                let origin = crop.map { CGPoint(x: -$0.minX, y: -$0.minY) } ?? .zero
                ReaderPageRenderer.display.draw(EBookRenderSheet(page: page, origin: origin), in: context)
            }
        }
        if let readingCaret {
            context.setFillColor(CGColor(red: 0.05, green: 0.46, blue: 0.98, alpha: 1))
            context.fill(readingCaret.offsetBy(dx: -(crop?.minX ?? 0), dy: -(crop?.minY ?? 0)))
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
        let localPresentation = presentation.map {
            EBookLayout.DictionaryPresentation(
                string: $0.string,
                baseline: .init(x: $0.baseline.x - origin.x, y: $0.baseline.y - origin.y)
            )
        }
        return DictionaryWord(range: word, text: text, rect: rect.platformRect.offsetBy(dx: -origin.x, dy: -origin.y),
                              presentation: localPresentation)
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
    @Environment(\.readerUsesSharedPaper) private var usesSharedPaper
    #if READER_LIBRARY_TESTS
    // The standalone reader tests have no reading surface to publish Metal frames.
    private var covered: Bool { false }
    #else
    @Environment(\.ebookMetalOutput) private var metal

    // Keep the AppKit responder and its paint acknowledgement. Suppress the
    // duplicate native draw only after the matching full leaf is displayable.
    private var covered: Bool {
        guard page.onPagePainted != nil, page.readingCaret == nil, page.table == nil,
              page.spreadCompanion == nil, page.viewportCrop == nil, !page.artworkDrawnExternally,
              let address = page.frameAddress, let metal, metal.origins.count == 1,
              metal.origins[address] == .zero, page.layout.pages.indices.contains(page.index) else { return false }
        let size = page.layout.pages[page.index].size.platformSize
        return CGFloat(metal.raster.width) >= size.width * metal.scale
            && CGFloat(metal.raster.height) >= size.height * metal.scale
            && metal.image != nil
    }
    #endif

    func makeNSView(context: Context) -> Surface {
        Surface(frame: .zero)
    }

    func updateNSView(_ view: Surface, context: Context) {
        let update = page.updateKind(comparedTo: view.page)
        let covered = page.metalOnly || self.covered
        let fillsPaper = !covered && !page.artworkDrawnExternally && (!usesSharedPaper || page.table != nil)
        let paperChanged = view.fillsPaper != fillsPaper || view.covered != covered
        view.covered = covered
        view.page = page
        view.fillsPaper = fillsPaper
        if update == .content {
            view.setAccessibilityElement(page.table == nil)
            view.setAccessibilityRole(.staticText)
            view.setAccessibilityLabel(page.table == nil ? page.accessibilityText : nil)
        }
        if update != .unchanged || paperChanged { view.needsDisplay = true }
    }

    final class Surface: NSView, EBookSelectionHitTarget {
        var page: EBookPageView? {
            didSet {
                if oldValue?.layout !== page?.layout || oldValue?.index != page?.index
                    || oldValue?.viewportCrop != page?.viewportCrop || page?.onDictionaryLookup == nil {
                    cancelLookup()
                }
            }
        }
        var fillsPaper = true
        var covered = false
        private var anchor: Int?
        private var origin: CGPoint?
        private var selecting = false
        private var lookupConsumedPress = false
        private var lookupTask: Task<Void, Never>?

        override var isFlipped: Bool { true }
        override var isOpaque: Bool { fillsPaper }
        override var acceptsFirstResponder: Bool { page?.onArrowKey != nil }

        override func draw(_ dirtyRect: NSRect) {
            guard let context = NSGraphicsContext.current?.cgContext else { return }
            if !covered {
                page?.draw(in: context, fillsPaper: fillsPaper)
            }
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

        override func mouseDown(with event: NSEvent) {
            if acceptsFirstResponder, let window, window.firstResponder !== self {
                window.makeFirstResponder(self)
            }
            cancelLookup()
            lookupConsumedPress = false
            let point = convert(event.locationInWindow, from: nil)
            origin = point
            anchor = page?.textHit(point)?.logicalOffset
            selecting = event.clickCount > 1
            if selecting {
                if let word = page?.word(at: point) { page?.onSelection?(word, nil) }
            } else if event.modifierFlags.intersection([.command, .control, .option, .shift]).isEmpty,
                      let word = page?.dictionaryWord(at: point) {
                lookupTask = Task { [weak self] in
                    do { try await Task.sleep(for: .milliseconds(500)) }
                    catch { return }
                    guard let self, origin != nil, window?.isKeyWindow == true else { return }
                    showLookup(word, consumingPress: true)
                }
            }
        }

        override func mouseDragged(with event: NSEvent) {
            let point = convert(event.locationInWindow, from: nil)
            guard !lookupConsumedPress, let origin, hypot(point.x - origin.x, point.y - origin.y) >= 3 else { return }
            cancelLookup()
            guard let anchor, let end = page?.textHit(point)?.logicalOffset, anchor != end else { return }
            selecting = true
            page?.onSelection?(min(anchor, end)..<max(anchor, end), nil)
        }

        override func mouseUp(with event: NSEvent) {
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
            lookupTask?.cancel()
            lookupTask = nil
        }

        private func showLookup(_ word: EBookPageView.DictionaryWord, consumingPress: Bool) {
            guard let page, word.rect.intersects(bounds) else { return }
            cancelLookup()
            if consumingPress {
                lookupConsumedPress = true
                page.onDictionaryLookup?()
            }
            page.onSelectLookupWord?(word.range)
            showWordDefinition(word)
        }

        private func showWordDefinition(_ word: EBookPageView.DictionaryWord) {
            let rect = word.rect.intersection(bounds)
            guard !rect.isNull, !rect.isEmpty else { return }
            let query: NSAttributedString
            let baseline: CGPoint
            if let presentation = word.presentation, bounds.contains(presentation.baseline.platformPoint) {
                query = presentation.string
                baseline = presentation.baseline.platformPoint
            } else {
                // AppKit lays out its indicator horizontally. Keep the anchor inside a
                // selected fragment when the rendered word spans lines or runs vertically.
                query = NSAttributedString(string: word.text, attributes: [
                    .font: NSFont.systemFont(ofSize: 0.1), .foregroundColor: NSColor.clear
                ])
                baseline = CGPoint(x: rect.midX, y: rect.midY)
            }
            showDefinition(for: query, range: NSRange(location: 0, length: query.length),
                           options: [.presentationType: NSView.DefinitionPresentationType.overlay.rawValue]) { _ in
                baseline
            }
        }

        override func menu(for event: NSEvent) -> NSMenu? {
            let point = convert(event.locationInWindow, from: nil)
            guard let page else { return super.menu(for: event) }
            guard let character = page.sourceCharacter(at: point) else {
                _ = page.onShowContextActions?(false, [], event.locationInWindow, nil)
                return super.menu(for: event)
            }
            let offset = character.lowerBound
            let selected = page.selection?.contains(offset) == true
            let ids = page.highlights.filter { $0.range.contains(offset) }.compactMap(\.markID)
            if selected || !ids.isEmpty {
                if page.onShowContextActions?(selected, ids, event.locationInWindow, nil) == true { return nil }
            } else if let word = page.dictionaryWord(at: point, character: character),
                      let select = page.onSelectLookupWord, let showActions = page.onShowContextActions {
                select(word.range)
                if showActions(true, [], event.locationInWindow, { [weak self] in self?.showWordDefinition(word) }) {
                    return nil
                }
            } else {
                _ = page.onShowContextActions?(false, [], event.locationInWindow, nil)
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
        private weak var curl: ReaderWebPageCurl?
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
            curl?.finish()
            fold.removeAllAnimations()
            guard let right = next.curlRight, window != nil, !bounds.isEmpty, !UIAccessibility.isReduceMotionEnabled,
                  previous.spreadCompanion == nil, next.spreadCompanion == nil,
                  previous.layout.pages[previous.index].size == next.layout.pages[next.index].size else { return }
            // A snapshot curl obscures the incoming drawable and renders
            // both pages again. Keep the live Metal leaf visible instead.
            // Also avoid two synchronous full-page redraws on a chapter
            // boundary, where the incoming prose has just been paginated.
            let changingProse = previous.layout.chapter.spineIndex != next.layout.chapter.spineIndex
                && !previous.layout.chapter.isFixedPage && !next.layout.chapter.isFixedPage
            if next.metalOnly || changingProse || previous.playback?.hasAnimations == true || previous.hasMetalSurface {
                revealLivePage(right: right)
                return
            }
            let format = UIGraphicsImageRendererFormat()
            format.scale = min(traitCollection.displayScale, 4096 / max(bounds.width, bounds.height))
            let renderer = UIGraphicsImageRenderer(size: bounds.size, format: format)
            func snapshot(_ value: EBookPageView) -> UIImage {
                renderer.image { context in
                    value.draw(in: context.cgContext)
                }
            }
            // On entry from a static page the new player may not have
            // registered its images yet. Inspect the ordinary target draw.
            let probe = next.playback ?? EBookImagePlayback()
            let target = probe.capture { snapshot(next) }
            if probe.hasAnimations {
                revealLivePage(right: right)
                return
            }
            let overlay = ReaderWebPageCurl(image: snapshot(previous), covering: self)
            curl = overlay
            overlay?.reveal(target, sweep: right ? .left : .right,
                            paper: UIColor(cgColor: EBookTypography.background(next.layout.configuration.appearance.theme).systemColor))
        }
    }
}

private struct EBookPlatformPage: UIViewRepresentable {
    let page: EBookPageView
    @Environment(\.ebookMetalOutput) private var metal

    // Keep the responder for gestures and accessibility, but only release
    // its bitmap if the Metal overlay covers the entire leaf, including crop.
    private var covered: Bool {
        guard page.readingCaret == nil, page.table == nil,
              page.spreadCompanion == nil, !page.artworkDrawnExternally,
              let address = page.frameAddress, let metal, let origin = metal.origins[address],
              metal.raster.texture != nil, page.layout.pages.indices.contains(page.index) else { return false }
        let bounds = CGRect(x: 0, y: 0, width: CGFloat(metal.pixelWidth) / metal.scale,
                            height: CGFloat(metal.raster.height) / metal.scale)
        let crop = page.viewportCrop ?? CGRect(origin: .zero, size: page.layout.pages[page.index].size.platformSize)
        return bounds.contains(crop.offsetBy(dx: origin.x, dy: origin.y))
    }

    func makeUIView(context: Context) -> Surface {
        let view = Surface(frame: .zero)
        view.isOpaque = true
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
        view.configure(page, covered: page.metalOnly || covered)
    }

    final class PageLayer: CALayer {
        var covered = false
        override func display() {
            if covered { contents = nil }
            else { super.display() }
        }
    }

    final class Surface: UIView, UIGestureRecognizerDelegate {
        override class var layerClass: AnyClass { PageLayer.self }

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

        func configure(_ next: EBookPageView, covered: Bool) {
            let previous = page
            let update = next.updateKind(comparedTo: previous)
            page = next
            let backing = layer as! PageLayer
            if backing.covered != covered {
                backing.covered = covered
                setNeedsDisplay()
            }
            isOpaque = !covered && !next.artworkDrawnExternally
            if update == .content {
                isAccessibilityElement = next.table == nil
                accessibilityLabel = next.table == nil ? next.accessibilityText : nil
            }
            if update != .unchanged { setNeedsDisplay() }
            for gesture in gestureRecognizers ?? [] where gesture is UISwipeGestureRecognizer {
                gesture.isEnabled = next.onSwipe != nil && next.table?.needsHorizontalScroll != true
            }
        }

        override func draw(_ rect: CGRect) {
            guard let context = UIGraphicsGetCurrentContext() else { return }
            page?.draw(in: context)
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
