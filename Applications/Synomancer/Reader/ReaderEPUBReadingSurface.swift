import SwiftUI
import Translation
#if os(macOS)
import AppKit

extension EnvironmentValues {
    @Entry var readerEditEPUBHighlightNote: ReaderAction<ReaderTextMark>? = nil
}
#elseif os(iOS)
import UIKit
#endif

struct ReaderEPUBReadingSurface: View {
    private static let selectionSpace = "EPUB selection viewport"

    let session: ReaderEPUBSession
    let acceptsArrows: Bool
    let pageMode: Bool
    @Environment(\.displayScale) private var displayScale
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.readerReadingPositionWriter) private var positionWriter
    @Environment(\.readerEbookProgressOverlayVisible) private var progressOverlayVisible
    @Environment(\.addEbookSelectionToNote) private var addSelectionToNote
    @GestureState private var magnification: MagnifyGesture.Value?
    @State private var scroll = ScrollPosition(idType: ReaderEPUBContinuousPageID.self)
    @State private var continuousRestore: ContinuousRestore?
    @State private var continuousGeometry: ContinuousGeometry?
    @State private var adjustingContinuousRestore: Task<Void, Never>?
    @State private var continuousScrollPhase: ScrollPhase = .idle
    @State private var scrollSettling: Task<Void, Never>?
    @State private var pan = ScrollPosition()
    @State private var fixedVisible = CGRect.zero
    @State private var fixedScrollPhase: ScrollPhase = .idle
    @State private var fixedPanOrigin: (presentation: UUID, offset: CGPoint)?
    @State private var fixedScrollSettling: Task<Void, Never>?
    @State private var userScrolling = false
    @State private var expandedFormula: ReaderEPUBFormulaDetail?
    @State private var expandedMedia: ReaderEPUBMediaDetail?
    @State private var showingTranslation = false
    @State private var translationText = ""
    @State private var pageFrames: [ReaderEPUBPageFrames.Address: CGRect] = [:]
    @State private var surfaceSize = CGSize.zero
    @State private var trackingDrag = false
    @State private var edgeDirection: Bool?
    @State private var edgeTask: Task<Void, Never>?
    @GestureState private var gestureActive = false
    #if os(macOS)
    @Environment(\.readerEditEPUBHighlightNote) private var editHighlightNote
    @State private var lookupConsumedPress = false
    @State private var selectionActionsPoint: CGPoint?
    @State private var contextLookup: (() -> Void)?
    @State private var lookupAfterDismissal: (() -> Void)?
    @State private var showsSelectionActions = false
    @State private var contextAnchor = ReaderEPUBMouseSelection.ContextAnchor()
    @State private var highlightActionIDs: [String] = []
    @State private var activeHighlightID: String?
    #endif
    #if os(iOS)
    @GestureState private var handleGestureActive = false
    @State private var grabbedHandle: ReaderEPUBSpineSelection.Edge?
    @State private var handleDragOffset = CGSize.zero
    @State private var padSelectionMenuID: UUID?

    private var usesPadTextSelection: Bool { UIDevice.current.userInterfaceIdiom == .pad }
    #endif

    private var usesUIKitPageKeys: Bool {
        #if os(iOS)
        UIDevice.current.userInterfaceIdiom == .pad && (pageMode || usesFixedPageViewport)
        #else
        false
        #endif
    }

    private var usesFixedPageViewport: Bool {
        session.fixed && (pageMode || session.continuousWritingMode == nil || session.isReadingPanels)
    }

    private var spaceTurnsRight: Bool? {
        #if os(iOS)
        return usesUIKitPageKeys ? session.progress?.rightToLeft != true : nil
        #elseif os(macOS)
        return (pageMode || session.fixed) ? session.progress?.rightToLeft != true : nil
        #else
        return nil
        #endif
    }

    var body: some View {
        GeometryReader { geometry in
            Group {
                if let layout = session.layout, layout.pages.indices.contains(session.pageIndex) {
                    if let spread = session.fixedSpread, let offset = spread.geometry.focusedPanOffset {
                        let viewport = CGRect(origin: offset, size: geometry.size)
                        let (canvas, placements) = Self.pagePlacements(layout, spread: spread, index: session.pageIndex)
                        fixedPageCanvas(layout, spread: spread, canvas: canvas, placements: placements)
                            .offset(x: -offset.x, y: -offset.y)
                            .frame(width: geometry.size.width, height: geometry.size.height, alignment: .topLeading)
                            .clipped()
                            .scaleEffect(magnification?.magnification ?? 1, anchor: magnification?.startAnchor ?? .center)
                            .simultaneousGesture(fixedMagnifyGesture(in: geometry.size) { viewport })
                    } else if session.isReadingPanels, layout.configuration.focusedRegion != nil, let offset = session.fixedPanOffset() {
                        let viewport = CGRect(origin: offset, size: geometry.size)
                        page(layout, index: session.pageIndex, crop: viewport, joinsSpread: true)
                            .scaleEffect(magnification?.magnification ?? 1, anchor: magnification?.startAnchor ?? .center)
                            .simultaneousGesture(fixedMagnifyGesture(in: geometry.size) { viewport })
                    } else if usesFixedPageViewport {
                        fixedPage(layout, viewport: geometry.size)
                    } else if pageMode {
                        ZStack(alignment: .topLeading) {
                            page(layout, index: session.pageIndex)
                            if let continuation = session.visibleContinuation {
                                page(continuation.layout, index: 0, crop: continuation.frame, joinsSpread: true)
                                    .position(x: continuation.frame.midX, y: continuation.frame.midY)
                            }
                        }
                        .frame(width: layout.pages[session.pageIndex].size.width, height: layout.pages[session.pageIndex].size.height)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                    } else {
                        continuous(layout)
                    }
                } else {
                    Color.clear
                }
            }
            .clipped()
            .overlay {
                let scene = transitionScene(viewport: geometry.size)
                #if os(iOS)
                ReaderInteractivePageCurl(scene: scene, canTurn: canStartPageTurn) { right in
                    await transitionDestination(right: right, viewport: geometry.size)
                }
                .allowsHitTesting(false)
                .accessibilityHidden(true)
                #elseif os(macOS)
                ReaderSlidingPageTurn(scene: scene, animate: session.curlsPages && !reduceMotion,
                                      canTurn: canStartPageTurn, directTurn: session.turnFromEdge,
                                      configureCommands: { session.animatePageTurn = $0 }) { right in
                    await transitionDestination(right: right, viewport: geometry.size)
                }
                .allowsHitTesting(false)
                .accessibilityHidden(true)
                #endif
            }
        }
        .onPreferenceChange(ReaderEPUBPageFrames.self) { frames in
            pageFrames = frames
            reportReadingViewport()
            updateContinuousViewport(recording: userScrolling)
            if !userScrolling { adjustContinuousRestoreWhenSettled() }
        }
        .onReceive(NotificationCenter.default.publisher(for: ReaderReadingPositionWriter.captureVisiblePositions)) { event in
            guard acceptsArrows, let positionWriter,
                  event.object as? ReaderReadingPositionWriter === positionWriter else { return }
            if usesFixedPageViewport {
                finishFixedPan(in: fixedVisible)
                fixedScrollPhase = .idle
            } else if !pageMode {
                suspendContinuousScroll(recording: true)
            }
        }
        .onGeometryChange(for: CGSize.self) { $0.size } action: { size in
            surfaceSize = size
            session.setViewport(size)
            reportNarrationViewport()
        }
        #if os(iOS)
        .simultaneousGesture(spineSelectionGesture, including: acceptsArrows && session.supportsSpineSelection && !usesPadTextSelection ? .all : .none)
        .onChange(of: gestureActive) { _, active in
            if !active, trackingDrag {
                Task { @MainActor in
                    await Task.yield()
                    if !gestureActive, trackingDrag, grabbedHandle == nil { finishDrag(cancelled: true) }
                }
            }
        }
        .overlay { selectionHandles }
        .overlay {
            if acceptsArrows, usesPadTextSelection {
                ReaderEPUBPadSelectionMenu(id: padSelectionMenuID, target: padSelectionMenuTarget,
                                           actions: padSelectionActions, lookupTerm: padLookupTerm)
                    .allowsHitTesting(false)
            }
        }
        .overlay(alignment: .bottom) {
            if acceptsArrows, session.hasCompletedSelection, !usesPadTextSelection {
                HStack {
                    if session.readOnly {
                        Button("Copy Selection", systemImage: "document.on.document", action: copySelection)
                    }
                    Button("Translate Selection", systemImage: "translate", action: translateSelection)
                    if !session.readOnly, let addSelectionToNote {
                        Button("Add to Note", systemImage: "note.text") { addSelectionToNote() }
                    }
                    Menu("Read Aloud", systemImage: "speaker.wave.2") {
                        Button("Read from Here") { session.readAloudFromSelectionContext() }
                        Button("Read Selection") {
                            if let selector = session.selectedLocation?.selector { session.readAloud(selection: selector) }
                        }
                    }
                }
                .buttonStyle(.glass)
                .controlSize(.large)
                .padding(.bottom, 12)
            }
        }
        .onChange(of: handleGestureActive) { _, active in
            if !active, grabbedHandle != nil {
                Task { @MainActor in
                    await Task.yield()
                    if !handleGestureActive, grabbedHandle != nil { releaseHandle(cancelled: true) }
                }
            }
        }
        #endif
        .coordinateSpace(name: Self.selectionSpace)
        .onDisappear { finishDrag(cancelled: true) }
        .modifier(ReaderPageArrowKeys(enabled: acceptsArrows && !usesUIKitPageKeys, spaceTurnsRight: spaceTurnsRight,
                                      turn: session.turnWithArrow))
        .sheet(item: $expandedFormula) { $0 }
        #if os(iOS)
        .fullScreenCover(item: $expandedMedia) { $0 }
        #else
        .sheet(item: $expandedMedia) { $0 }
        #endif
        .translationPresentation(isPresented: $showingTranslation, text: translationText,
                                 attachmentAnchor: .point(.bottom))
        .onChange(of: showingTranslation) { _, visible in
            if !visible { translationText = "" }
        }
        .onChange(of: acceptsArrows) { _, active in
            if active { reportReadingViewport() }
            else {
                session.showNarrationViewport([], for: session.presentation)
                showingTranslation = false
                suspendContinuousScroll(recording: false)
            }
        }
        #if os(macOS)
        .overlay(alignment: .topLeading) { selectionActionsPopover }
        .onChange(of: showsSelectionActions) { _, visible in
            guard !visible else { return }
            if selectionActionsPoint != nil, highlightActionIDs.isEmpty { session.dismissSelection() }
            hideSelectionActions()
        }
        .onChange(of: session.marks) { _, marks in
            let ids = Set(marks.map(\.id))
            if let activeHighlightID, !ids.contains(activeHighlightID) { hideSelectionActions() }
            else if !highlightActionIDs.isEmpty, highlightActionIDs.allSatisfy({ !ids.contains($0) }) { hideSelectionActions() }
        }
        .onChange(of: session.hasCompletedSelection) { _, completed in
            if !completed, highlightActionIDs.isEmpty { hideSelectionActions() }
        }
        .onChange(of: acceptsArrows) { _, active in if !active { hideSelectionActions() } }
        .background {
            if acceptsArrows {
                ReaderEPUBMouseSelection(progressOverlayVisible: progressOverlayVisible,
                                         contextAnchor: contextAnchor,
                                         began: beginMouseSelection,
                                         changed: { start, current in
                                             if !lookupConsumedPress { updateDrag(from: start, to: current, beginsAtWord: false) }
                                         },
                                         finished: { finishDrag() },
                                         cancelled: { finishDrag(cancelled: true) },
                                         cancelActions: cancelSelectionActions,
                                         hasDraft: { session.draggingSpineSelection })
            }
        }
        .background {
            ReaderTrackpadPageInput(enabled: acceptsArrows && transitionScene(viewport: surfaceSize) == nil
                                    && (session.continuousWritingMode == nil || session.isReadingPanels)
                                    && (session.fixed ? fixedFitsHorizontally || session.isReadingPanels : pageMode),
                                    canTurn: { session.selectedLocation == nil && !currentTableScrolls }, turn: session.turnWithArrow)
        }
        #endif
    }

    private func page(_ layout: ReaderEPUBLayout, index: Int, crop: CGRect? = nil, joinsSpread: Bool = false) -> some View {
        let continuous = crop != nil && !joinsSpread
        var page = ReaderEPUBPageView(layout: layout, index: index, viewportCrop: crop)
        page.selection = session.selectionRange(in: layout)
        page.highlights = session.displayedHighlights(in: layout)
        if acceptsArrows, page.selection != nil, session.hasCompletedSelection, let selector = session.selectedLocation?.selector {
            page.onTranslateSelection = translateSelection
            if !session.readOnly { page.onAddSelectionToNote = addSelectionToNote.map { action in { action() } } }
            page.onReadSelection = { if session.acceptsPageArrows { session.readAloud(selection: selector) } }
        }
        if layout === session.layout {
            page.rubyMatch = session.rubySearchMatch
            if index == session.pageIndex { page.tableFocus = session.readingOffset }
        }
        page.onTextHit = { hit, point in
            if continuous { session.interactWithContinuousPage(layout, index: index) }
            session.tap(hit, on: layout, point: point)
        }
        page.onGraphicalLink = { link, point in
            if continuous { session.interactWithContinuousPage(layout, index: index) }
            session.tapLink(link, on: layout, point: point)
        }
        page.onImageHit = { point in
            if continuous { session.interactWithContinuousPage(layout, index: index) }
            session.tapImage(at: point, on: layout)
        }
        page.onBlankHit = { session.tapBlank() }
        page.onOpenFormula = { formula in expandedFormula = ReaderEPUBFormulaDetail(layout: layout, formula: formula) }
        if acceptsArrows {
            page.onOpenImage = { image in expandedMedia = .image(ReaderEPUBImageDetail(preview: image)) }
            page.onOpenTable = { table in
                expandedMedia = .table(ReaderEPUBTableDetail(layout: layout, table: table) { hit in
                    expandedMedia = nil
                    if continuous { session.interactWithContinuousPage(layout, index: index) }
                    session.dismissSelection()
                    session.tap(hit, on: layout, point: nil)
                })
            }
        }
        #if os(macOS)
        if acceptsArrows {
            page.onArrowKey = session.turnWithArrow
            page.spaceTurnsRight = spaceTurnsRight
            page.onShowContextActions = presentContextActions
            page.onSelectLookupWord = { session.selectLookupWord($0, on: layout, index: index) }
            page.onDictionaryLookup = {
                lookupConsumedPress = true
                hideSelectionActions()
            }
        }
        #endif
        #if os(iOS)
        if acceptsArrows, usesUIKitPageKeys, !continuous, joinsSpread || (layout === session.layout && index == session.pageIndex) {
            page.onArrowKey = session.turnWithArrow
            page.spaceTurnsRight = spaceTurnsRight
        }
        if acceptsArrows, session.supportsSpineSelection, layout.pages[index].table == nil, !usesPadTextSelection {
            page.onWordPress = { beginWordSelection(at: $0, index: index, in: layout) }
            page.onWordPressEnd = { cancelled in
                // The enclosing gesture continues across pages. This also handles
                // a stationary long press that produced no SwiftUI drag.
                if !gestureActive, grabbedHandle == nil { finishDrag(cancelled: cancelled) }
            }
        }
        #endif
        page.onSelection = { range, pressedOffset in
            guard acceptsArrows, !session.draggingSpineSelection else { return }
            if continuous, range != nil { session.interactWithContinuousPage(layout, index: index) }
            if let pressedOffset, session.retainSelectionForContext(at: pressedOffset, on: layout) { return }
            session.select(range, on: layout, pressedOffset: pressedOffset)
        }
        if acceptsArrows, !session.draggingSpineSelection {
            page.onReadFromHere = { offset in
                if continuous { session.interactWithContinuousPage(layout, index: index) }
                session.readAloudFromContext(at: offset, on: layout)
            }
        }
        if acceptsArrows, !continuous, session.fixed ? fixedFitsHorizontally || session.isReadingPanels : pageMode {
            page.onSwipe = { session.turnWithArrow($0) }
        }
        if pageMode, !joinsSpread, !session.fixed, layout.pages[index].table == nil, session.curlsPages {
            page.curlRight = session.pageTurnRight
        }
        let address = pageAddress(in: layout, index: index)
        page.frameAddress = address
        #if os(iOS)
        if acceptsArrows, usesPadTextSelection {
            page.onPadSelection = { range in
                padSelectionMenuID = nil
                if let range { session.selectLookupWord(range, on: layout, index: index) }
                else { session.dismissSelection() }
            }
            page.onPadSelectionTap = {
                guard session.hasCompletedSelection else { return false }
                padSelectionMenuID = UUID()
                return true
            }
            page.onPadSelectionEnd = { cancelled in
                guard grabbedHandle == nil else { return }
                if trackingDrag { finishDrag(cancelled: cancelled) }
                else if cancelled { session.dismissSelection() }
                padSelectionMenuID = cancelled ? nil : UUID()
            }
            if session.supportsSpineSelection, layout.pages[index].table == nil {
                page.onPadSelectionDrag = { origin, current, beginsAtWord in
                    guard grabbedHandle == nil, let frame = pageFrames[address] else { return }
                    padSelectionMenuID = nil
                    updateDrag(from: CGPoint(x: origin.x + frame.minX, y: origin.y + frame.minY),
                               to: CGPoint(x: current.x + frame.minX, y: current.y + frame.minY), beginsAtWord: beginsAtWord)
                }
            }
        }
        #endif
        if acceptsArrows, layout.pages[index].table?.needsScroll == true {
            page.positionWriter = positionWriter
            page.onTablePan = { offset in
                guard let frame = pageFrames[address] else { return }
                let visible = CGRect(origin: CGPoint(x: -frame.minX, y: -frame.minY), size: surfaceSize)
                session.tablePanned(on: layout, index: index, in: visible, tableOffset: offset,
                                    for: address.presentation)
            }
        }
        return page.background {
            GeometryReader { geometry in
                // Page frames use uncropped page coordinates for selection and reading positions.
                let origin = geometry.frame(in: .named(Self.selectionSpace)).origin
                let uncropped = CGPoint(x: origin.x - (crop?.minX ?? 0), y: origin.y - (crop?.minY ?? 0))
                Color.clear.preference(key: ReaderEPUBPageFrames.self, value: [
                    address: CGRect(origin: uncropped, size: layout.pages[index].size)
                ])
            }
        }
    }

    private func pageAddress(in layout: ReaderEPUBLayout, index: Int) -> ReaderEPUBPageFrames.Address {
        .init(layout: ObjectIdentifier(layout), page: index, presentation: session.presentation)
    }

    private func tableOffset(for address: ReaderEPUBPageFrames.Address, in layout: ReaderEPUBLayout) -> CGFloat? {
        guard layout.pages.indices.contains(address.page), let table = layout.pages[address.page].table,
              let content = pageFrames[address.table] else { return nil }
        return -table.contentOffset(content)
    }

    private func reportReadingViewport() {
        reportNarrationViewport()
        guard acceptsArrows || session.readOnly, magnification == nil, !userScrolling, let layout = session.layout else { return }
        let address = pageAddress(in: layout, index: session.pageIndex)
        guard let frame = pageFrames[address] else { return }
        var visible = CGRect(origin: CGPoint(x: -frame.minX, y: -frame.minY), size: surfaceSize)
        if let mode = session.continuousWritingMode, !pageMode, !usesFixedPageViewport {
            visible = visible.intersection(layout.continuousFrame(onPage: address.page, mode: mode))
        }
        let tableOffset = tableOffset(for: address, in: layout)
        session.showReadingViewport(visible, tableOffset: tableOffset, for: address.presentation)
    }

    private func reportNarrationViewport() {
        guard acceptsArrows, let layout = session.layout else { return }
        let presentation = session.presentation
        let mode: ReaderEPUBWritingMode?
        let layouts: [ReaderEPUBLayout]
        if session.fixed && (pageMode || session.continuousWritingMode == nil) {
            mode = nil
            layouts = session.fixedSpread.map { Array($0.layouts.values) } ?? [layout]
        } else if pageMode {
            mode = nil
            layouts = [layout] + [session.visibleContinuation?.layout].compactMap { $0 }
        } else {
            mode = session.continuousWritingMode ?? layout.writingMode
            layouts = session.continuousLayouts.isEmpty ? [layout] : session.continuousLayouts
        }
        let active = Dictionary(uniqueKeysWithValues: layouts.map { (ObjectIdentifier($0), $0) })
        let pages = pageFrames.compactMap { key, frame -> ReaderEPUBSession.NarrationPage? in
            guard !key.tableContent, key.presentation == presentation, let page = active[key.layout],
                  page.pages.indices.contains(key.page) else { return nil }
            let viewport = CGRect(origin: CGPoint(x: -frame.minX, y: -frame.minY), size: surfaceSize)
            let content = mode.map { page.continuousFrame(onPage: key.page, mode: $0) }
                ?? (session.visibleContinuation?.layout === page ? session.visibleContinuation?.frame : nil)
                ?? CGRect(origin: .zero, size: page.pages[key.page].size)
            let visible = viewport.intersection(content)
            guard !visible.isEmpty else { return nil }
            return .init(layout: page, index: key.page, visible: visible, tableOffset: tableOffset(for: key, in: page))
        }
        session.showNarrationViewport(pages, for: presentation)
    }

    private func translateSelection() {
        guard acceptsArrows else { return }
        let text = session.translationSelectionText()
        guard !text.isEmpty else { return }
        translationText = text
        showingTranslation = true
    }

    #if os(macOS)
    @ViewBuilder
    private var selectionActionsPopover: some View {
        if let point = selectionActionsPoint {
            Color.clear
                .frame(width: 2, height: 2)
                .allowsHitTesting(false)
                .popover(isPresented: $showsSelectionActions, arrowEdge: .bottom) {
                    Group {
                        if highlightActionIDs.count > 1 && activeHighlightID == nil {
                            highlightActionsChooser
                        } else {
                            selectionActions(for: session.marks.first { $0.id == activeHighlightID })
                        }
                    }
                    .onDisappear {
                        guard let lookupAfterDismissal else { return }
                        self.lookupAfterDismissal = nil
                        Task { @MainActor in
                            await Task.yield()
                            lookupAfterDismissal()
                        }
                    }
                }
                .position(x: min(max(1, point.x), max(1, surfaceSize.width - 1)),
                          y: min(max(1, point.y), max(1, surfaceSize.height - 1)))
        }
    }

    private var highlightActionsChooser: some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(session.marks.filter { highlightActionIDs.contains($0.id) }) { mark in
                Button {
                    activeHighlightID = mark.id
                } label: {
                    HStack(alignment: .top, spacing: 8) {
                        Circle().fill(Color(cgColor: mark.color.epubColor())).frame(width: 12, height: 12)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(mark.location.quote ?? String(localized: "Highlighted Text")).lineLimit(2)
                            if !mark.note.isEmpty { Text(mark.note).font(.caption).foregroundStyle(.secondary).lineLimit(1) }
                        }
                    }
                }
                .buttonStyle(.plain)
                .accessibilityValue(Text(mark.color.name))
            }
        }
        .frame(idealWidth: 270, maxWidth: 300, alignment: .leading)
        .padding(12)
        .accessibilityIdentifier("ReaderEbookHighlightChooser")
    }

    private func selectionActions(for mark: ReaderTextMark?) -> some View {
        HStack(spacing: 9) {
            if !session.readOnly {
                ForEach(ReaderTextMark.Color.allCases) { color in
                    Button {
                        if let mark {
                            if color != mark.color { session.updateTextMark(mark.id, note: nil, color: color) }
                            hideSelectionActions()
                        } else { highlightSelection(color) }
                    } label: {
                        Circle().fill(Color(cgColor: color.epubColor()))
                            .frame(width: 19, height: 19)
                            .overlay { Circle().strokeBorder(.primary.opacity(color == mark?.color ? 0.8 : 0.18)) }
                    }
                    .accessibilityLabel(Text(color.name))
                    .help(Text(color.name))
                }
                Divider().frame(height: 18)
            }
            Divider().frame(height: 18)
            if let contextLookup {
                Button("Look Up", systemImage: "book") {
                    guard let selection = session.selectedLocation else { return }
                    lookupAfterDismissal = {
                        guard session.acceptsPageArrows, session.selectedLocation == selection else { return }
                        contextLookup()
                    }
                    hideSelectionActions()
                }
                .help("Look Up")
            }
            Button("Copy Selection", systemImage: "document.on.document") {
                if let mark { useHighlightText(mark, translating: false) }
                else { copySelection() }
            }
            Button("Translate Selection", systemImage: "translate") {
                if let mark { useHighlightText(mark, translating: true) }
                else {
                    hideSelectionActions()
                    translateSelection()
                }
            }
            if !session.readOnly, let mark, let editHighlightNote {
                let title = mark.note.isEmpty ? String(localized: "Add Note") : String(localized: "Edit Note")
                Button(title, systemImage: "note.text") {
                    hideSelectionActions()
                    editHighlightNote(mark)
                }
            } else if !session.readOnly, mark == nil, let addSelectionToNote {
                Button("Add to Note", systemImage: "note.text") {
                    hideSelectionActions()
                    addSelectionToNote()
                }
            }
            Button("Read Selection", systemImage: "speaker.wave.2") {
                hideSelectionActions()
                if let mark { Task { await session.readAloud(highlight: mark) } }
                else if let selector = session.selectedLocation?.selector { session.readAloud(selection: selector) }
            }
            if !session.readOnly, let mark {
                Button("Delete Highlight", systemImage: "trash", role: .destructive) {
                    hideSelectionActions()
                    session.removeTextMark(mark)
                }
                .help("Delete Highlight")
            }
            Button("Cancel", systemImage: "xmark") { _ = cancelSelectionActions() }
                .keyboardShortcut(.escape, modifiers: [])
        }
        .buttonStyle(.borderless)
        .labelStyle(.iconOnly)
        .padding(12)
        .accessibilityIdentifier("ReaderEbookSelectionActions")
    }

    private func presentContextActions(isSelected: Bool, highlightIDs: [String], windowPoint: CGPoint,
                                       lookup: (() -> Void)?) -> Bool {
        guard let point = contextAnchor.viewportPoint(windowPoint) else { return false }
        let hasSelection = isSelected && session.hasCompletedSelection
        let matches = hasSelection ? [] : session.marks.filter { highlightIDs.contains($0.id) }.map(\.id)
        if !hasSelection { session.dismissSelection() }
        guard hasSelection || !matches.isEmpty else {
            hideSelectionActions()
            return false
        }
        contextLookup = hasSelection ? lookup : nil
        highlightActionIDs = matches
        activeHighlightID = matches.count == 1 ? matches.first : nil
        selectionActionsPoint = point
        showsSelectionActions = true
        return true
    }

    private func useHighlightText(_ mark: ReaderTextMark, translating: Bool) {
        hideSelectionActions()
        Task {
            guard let text = await session.highlightText(mark, translating: translating), !text.isEmpty, acceptsArrows,
                  session.acceptsPageArrows else { return }
            if translating {
                translationText = text
                showingTranslation = true
            } else {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(text, forType: .string)
            }
        }
    }

    private func beginMouseSelection(insideSelection: Bool) {
        if !insideSelection, session.selection != nil || session.selectedLocation != nil {
            session.dismissSelection()
        }
        hideSelectionActions()
        lookupConsumedPress = false
    }

    private func hideSelectionActions() {
        showsSelectionActions = false
        selectionActionsPoint = nil
        contextLookup = nil
        highlightActionIDs = []
        activeHighlightID = nil
    }

    private func cancelSelectionActions() -> Bool {
        guard showsSelectionActions else { return false }
        hideSelectionActions()
        session.dismissSelection()
        return true
    }

    private func highlightSelection(_ color: ReaderTextMark.Color) {
        guard session.hasCompletedSelection else { return }
        session.addTextMark(color: color)
        hideSelectionActions()
        session.dismissSelection()
    }
    #endif

    private func copySelection() {
        guard let location = session.selectedLocation, let selector = location.selector else { return }
        #if os(macOS)
        hideSelectionActions()
        #endif
        Task {
            guard let text = await session.selectionText(selector), !text.isEmpty, !Task.isCancelled,
                  session.acceptsPageArrows, session.selectedLocation == location else { return }
            #if os(macOS)
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(text, forType: .string)
            #elseif os(iOS)
            UIPasteboard.general.string = text
            #endif
            session.dismissSelection()
        }
    }

    #if os(iOS)
    private var spineSelectionGesture: some Gesture {
        LongPressGesture(minimumDuration: 0.42, maximumDistance: 12)
            .sequenced(before: DragGesture(minimumDistance: 0, coordinateSpace: .named(Self.selectionSpace)))
            .updating($gestureActive) { value, active, _ in
                if case .second(true, _) = value { active = true }
            }
            .onChanged { value in
                if grabbedHandle == nil, case .second(true, let drag?) = value {
                    updateDrag(from: drag.startLocation, to: drag.location, beginsAtWord: true)
                }
            }
            .onEnded { _ in if grabbedHandle == nil { finishDrag() } }
    }

    private var padSelectionMenuTarget: CGRect? {
        guard padSelectionMenuID != nil, session.hasCompletedSelection else { return nil }
        let viewport = CGRect(origin: .zero, size: surfaceSize)
        var layouts = session.continuousLayouts
        if let layout = session.layout { layouts.append(layout) }
        if let continuation = session.visibleContinuation { layouts.append(continuation.layout) }
        if let spread = session.fixedSpread { layouts.append(contentsOf: spread.layouts.values) }
        let frames = pageFrames.filter { !$0.key.tableContent && $0.value.intersects(viewport) }
            .sorted { ($0.value.minY, $0.value.minX) < ($1.value.minY, $1.value.minX) }
        for (address, frame) in frames {
            guard let layout = layouts.first(where: { ObjectIdentifier($0) == address.layout }),
                  layout.pages.indices.contains(address.page), let range = session.selectionRange(in: layout) else { continue }
            let page = layout.pages[address.page]
            let scale = frame.width / page.size.width
            let origin: CGPoint
            let rects: [CGRect]
            if let table = page.table {
                let scroll = table.displacement(tableOffset(for: address, in: layout) ?? 0)
                origin = CGPoint(x: frame.minX + (table.frame.minX - scroll.x) * scale,
                                 y: frame.minY + (table.frame.minY - scroll.y) * scale)
                rects = layout.tableSelectionRects(for: range, onPage: address.page)
            } else {
                origin = frame.origin
                rects = layout.selectionRects(for: range, onPage: address.page)
            }
            let transform = CGAffineTransform(a: scale, b: 0, c: 0, d: scale, tx: origin.x, ty: origin.y)
            if let rect = rects.lazy.map({ $0.applying(transform).intersection(viewport) }).first(where: { !$0.isEmpty }) {
                return rect
            }
        }
        return nil
    }

    private var padLookupTerm: String? {
        guard let text = session.selectedLocation?.quote?.trimmingCharacters(in: .whitespacesAndNewlines),
              !text.isEmpty, text.utf16.count <= 128, !text.contains(where: \.isNewline) else { return nil }
        return text
    }

    private var padSelectionActions: [UIMenuElement] {
        var actions: [UIMenuElement] = []
        if !session.readOnly {
            let colors = ReaderTextMark.Color.allCases.map { color in
                UIAction(title: color.name) { _ in
                    session.addTextMark(color: color)
                    session.dismissSelection()
                }
            }
            actions.append(UIMenu(title: String(localized: "Highlight"), image: UIImage(systemName: "highlighter"), children: colors))
            if let addSelectionToNote {
                actions.append(UIAction(title: String(localized: "Add to Note"), image: UIImage(systemName: "note.text")) { _ in
                    addSelectionToNote()
                })
            }
        }
        actions.append(UIAction(title: String(localized: "Copy Selection"), image: UIImage(systemName: "document.on.document")) { _ in
            copySelection()
        })
        actions.append(UIAction(title: String(localized: "Translate Selection"), image: UIImage(systemName: "translate")) { _ in
            translateSelection()
        })
        if let selector = session.selectedLocation?.selector {
            actions.append(UIAction(title: String(localized: "Read Selection"), image: UIImage(systemName: "speaker.wave.2")) { _ in
                session.readAloud(selection: selector)
            })
        }
        return actions
    }

    private var selectionHandles: some View {
        GeometryReader { geometry in
            let viewport = CGRect(origin: .zero, size: geometry.size)
            ForEach(ReaderEPUBSpineSelection.Edge.allCases, id: \.self) { identity in
                let edge = displayedEdge(for: identity)
                let caret = visibleCaret(for: edge, in: viewport)
                let active = grabbedHandle == identity
                if caret != nil || active {
                    ReaderEPUBSelectionHandle(caret: caret)
                        .gesture(DragGesture(minimumDistance: 0, coordinateSpace: .named(Self.selectionSpace))
                            .updating($handleGestureActive) { _, active, _ in active = true }
                            .onChanged { drag in moveHandle(identity, caret: caret, drag: drag) }
                            .onEnded { _ in if grabbedHandle == identity { releaseHandle() } })
                        .accessibilityElement(children: .ignore)
                        .accessibilityLabel(edge == .start ? Text("Selection Start") : Text("Selection End"))
                        .accessibilityAdjustableAction { direction in
                            guard let section = session.selectionBounds?[edge].section, let layout = visibleLayout(for: section) else { return }
                            switch direction {
                            case .increment: session.adjustSelectionByCharacter(edge, forward: true, on: layout)
                            case .decrement: session.adjustSelectionByCharacter(edge, forward: false, on: layout)
                            @unknown default: break
                            }
                        }
                        .accessibilityHidden(grabbedHandle != nil)
                        .allowsHitTesting(active || grabbedHandle == nil)
                        .position(caret?.knob ?? .zero)
                }
            }
        }
        .allowsHitTesting(acceptsArrows && session.supportsSpineSelection)
    }

    private func displayedEdge(for identity: ReaderEPUBSpineSelection.Edge) -> ReaderEPUBSpineSelection.Edge {
        guard let grabbedHandle, let moving = session.movingSelectionEdge else { return identity }
        return identity == grabbedHandle ? moving : moving.opposite
    }

    private func visibleCaret(for edge: ReaderEPUBSpineSelection.Edge, in viewport: CGRect) -> ReaderEPUBLayout.SelectionCaret? {
        guard acceptsArrows, session.supportsSpineSelection, let point = session.selectionBounds?[edge],
              let layout = visibleLayout(for: point.section) else { return nil }
        let identity = ObjectIdentifier(layout)
        for (key, rect) in pageFrames where key.layout == identity && rect.intersects(viewport) {
            if let caret = layout.selectionCaret(at: point.offset, edge: edge, onPage: key.page)?.translated(by: rect.origin),
               viewport.contains(caret.knob) { return caret }
        }
        return nil
    }

    private func moveHandle(_ identity: ReaderEPUBSpineSelection.Edge, caret: ReaderEPUBLayout.SelectionCaret?, drag: DragGesture.Value) {
        if grabbedHandle == nil {
            guard let section = session.selectionBounds?[identity].section, let layout = visibleLayout(for: section), let caret, !trackingDrag,
                  session.beginSelectionAdjustment(identity, on: layout) else { return }
            grabbedHandle = identity
            if usesPadTextSelection { padSelectionMenuID = nil }
            trackingDrag = true
            handleDragOffset = CGSize(width: caret.bar.midX - drag.startLocation.x, height: caret.bar.midY - drag.startLocation.y)
        }
        guard grabbedHandle == identity, hypot(drag.translation.width, drag.translation.height) >= 2 else { return }
        let point = CGPoint(x: drag.location.x + handleDragOffset.width, y: drag.location.y + handleDragOffset.height)
        updateFocus(at: point, edgePosition: drag.location)
    }

    private func releaseHandle(cancelled: Bool = false) {
        grabbedHandle = nil
        handleDragOffset = .zero
        finishDrag(cancelled: cancelled)
        if usesPadTextSelection { padSelectionMenuID = UUID() }
    }
    #endif

    private func pagePoint(at position: CGPoint, in layout: ReaderEPUBLayout) -> (index: Int, point: CGPoint)? {
        let identity = ObjectIdentifier(layout)
        guard let (key, frame) = pageFrames.first(where: { $0.key.layout == identity && $0.value.contains(position) }) else { return nil }
        return (key.page, CGPoint(x: position.x - frame.minX, y: position.y - frame.minY))
    }

    private func selectionPage(at position: CGPoint) -> (layout: ReaderEPUBLayout, index: Int, point: CGPoint)? {
        if let continuation = session.visibleContinuation, let hit = pagePoint(at: position, in: continuation.layout),
           continuation.frame.contains(hit.point) {
            return (continuation.layout, hit.index, hit.point)
        }
        let layouts = session.continuousWritingMode == nil ? [session.layout].compactMap { $0 } : session.continuousLayouts
        for layout in layouts where !layout.chapter.isFixedPage {
            if let hit = pagePoint(at: position, in: layout), layout.pages[hit.index].table == nil,
               session.continuousWritingMode.map({ layout.continuousFrame(onPage: hit.index, mode: $0).contains(hit.point) }) ?? true {
                return (layout, hit.index, hit.point)
            }
        }
        return nil
    }

    private func visibleLayout(for section: Int) -> ReaderEPUBLayout? {
        if session.layout?.chapter.spineIndex == section { return session.layout }
        let continuation = session.visibleContinuation?.layout
        return continuation?.chapter.spineIndex == section ? continuation : nil
    }

    private func updateDrag(from origin: CGPoint, to current: CGPoint, beginsAtWord: Bool) {
        if !trackingDrag {
            guard let start = selectionPage(at: origin) else { return }
            if beginsAtWord {
                beginWordSelection(at: start.point, index: start.index, in: start.layout)
            } else if let hit = start.layout.hit(at: start.point, onPage: start.index) {
                session.interactWithContinuousPage(start.layout, index: start.index)
                session.beginSpineSelection(hit.logicalOffset..<hit.logicalOffset, on: start.layout)
                trackingDrag = session.draggingSpineSelection
            }
        }
        guard trackingDrag else { return }
        updateFocus(at: current, edgePosition: current)
    }

    private func beginWordSelection(at point: CGPoint, index: Int, in layout: ReaderEPUBLayout) {
        guard acceptsArrows, !trackingDrag else { return }
        session.interactWithContinuousPage(layout, index: index)
        guard session.layout === layout || session.visibleContinuation?.layout === layout else { return }
        let page = ReaderEPUBPageView(layout: layout, index: index)
        let character = page.sourceCharacter(at: point)
        let pressedOffset = character?.lowerBound
        #if os(iOS)
        if !usesPadTextSelection, let pressedOffset, session.retainSelectionForContext(at: pressedOffset, on: layout) { return }
        #endif
        guard let word = page.word(at: point, character: character) else { return }
        session.beginSpineSelection(word, on: layout, pressedOffset: pressedOffset)
        trackingDrag = session.draggingSpineSelection
    }

    private func updateFocus(at position: CGPoint, edgePosition: CGPoint) {
        guard let layout = session.layout else { return }
        if let position = selectionPage(at: position),
           let hit = position.layout.hit(at: position.point, onPage: position.index) {
            session.interactWithContinuousPage(position.layout, index: position.index)
            session.extendSpineSelection(to: hit.logicalOffset, on: position.layout)
        }
        let mode = session.continuousWritingMode ?? layout.writingMode
        let horizontal = pageMode || mode != .horizontal
        let reversed = horizontal && (pageMode ? session.progress?.rightToLeft == true : mode == .verticalRightToLeft)
        let coordinate = horizontal ? edgePosition.x : edgePosition.y
        let extent = horizontal ? surfaceSize.width : surfaceSize.height
        let advance: Bool? = coordinate < 24 ? reversed : coordinate > extent - 24 ? !reversed : nil
        trackEdge(advance)
    }

    private func trackEdge(_ advance: Bool?) {
        guard edgeDirection != advance else { return }
        edgeTask?.cancel()
        edgeDirection = advance
        guard let advance else { return }
        edgeTask = Task { @MainActor in
            while trackingDrag, !Task.isCancelled {
                do { try await Task.sleep(for: .milliseconds(420)) }
                catch { return }
                session.turnDuringSelection(advance: advance)
            }
        }
    }

    private func finishDrag(cancelled: Bool = false) {
        trackEdge(nil)
        guard trackingDrag else {
            if cancelled { session.cancelSpineSelection() }
            return
        }
        trackingDrag = false
        if cancelled { session.cancelSpineSelection() }
        else { session.finishSpineSelection() }
    }

    private var currentTableScrolls: Bool {
        guard let layout = session.layout, layout.pages.indices.contains(session.pageIndex) else { return false }
        return layout.pages[session.pageIndex].table?.needsHorizontalScroll == true
    }

    private struct ContinuousPage: Identifiable {
        let layout: ReaderEPUBLayout
        let id: ReaderEPUBContinuousPageID
    }

    private struct ContinuousRestore {
        let presentation: UUID
        let page: ReaderEPUBContinuousPageID
        let leadingOffset: CGFloat
    }

    private struct ContinuousGeometry: Equatable {
        let offset: CGFloat
        let scrollExtent: CGFloat
        let viewportExtent: CGFloat
        let atEnd: Bool
    }

    private func continuous(_ layout: ReaderEPUBLayout) -> some View {
        let mode = session.continuousWritingMode ?? layout.writingMode
        let horizontal = mode != .horizontal
        let rightToLeft = mode == .verticalRightToLeft
        let chapters = session.continuousLayouts.isEmpty ? [layout] : session.continuousLayouts
        let pages = chapters.flatMap { chapter in
            chapter.pages.indices.map { index in
                ContinuousPage(layout: chapter, id: .init(section: chapter.chapter.spineIndex, page: index))
            }
        }
        let edge: UnitPoint = horizontal ? .leading : .top
        let mountedSections = chapters.map { $0.chapter.spineIndex }
        return ScrollView(horizontal ? .horizontal : .vertical) {
            if horizontal {
                LazyHStack(spacing: 0) {
                    ForEach(pages) { item in
                        continuousPage(item, mode: mode).environment(\.layoutDirection, .leftToRight)
                    }
                }
                .scrollTargetLayout()
            } else {
                LazyVStack(spacing: 0) {
                    ForEach(pages) { item in continuousPage(item, mode: mode) }
                }
                .scrollTargetLayout()
            }
        }
        .environment(\.layoutDirection, rightToLeft ? .rightToLeft : .leftToRight)
        .scrollPosition($scroll, anchor: edge)
        .onScrollGeometryChange(for: ContinuousGeometry.self) { geometry in
            if horizontal {
                // SwiftUI geometry uses logical coordinates for both layout directions.
                return ContinuousGeometry(offset: geometry.visibleRect.minX,
                                          scrollExtent: geometry.contentSize.width, viewportExtent: geometry.containerSize.width,
                                          atEnd: geometry.visibleRect.maxX >= geometry.contentSize.width - 1)
            }
            return ContinuousGeometry(offset: geometry.visibleRect.minY,
                                      scrollExtent: geometry.contentSize.height, viewportExtent: geometry.containerSize.height,
                                      atEnd: geometry.visibleRect.maxY >= geometry.contentSize.height - 1)
        } action: { old, value in
            continuousGeometry = value
            let wasScrolling = userScrolling
            // A Mac wheel or scrollbar can move the viewport without a trackpad scroll phase.
            if canRecordContinuousScroll, scroll.isPositionedByUser,
               old.offset != value.offset, continuousScrollPhase == .idle {
                beginContinuousScroll()
                scrollSettling?.cancel()
                scrollSettling = Task { @MainActor in
                    do { try await Task.sleep(for: .milliseconds(160)) }
                    catch { return }
                    finishContinuousScroll()
                }
            } else {
                adjustContinuousRestoreWhenSettled()
            }
            if userScrolling, !wasScrolling || old.atEnd != value.atEnd { updateContinuousViewport(recording: true) }
        }
        .onChange(of: session.presentation, initial: true) { _, _ in
            scrollSettling?.cancel()
            adjustingContinuousRestore?.cancel()
            continuousRestore = nil
            userScrolling = false
            session.setContinuousScrollActive(false)
            guard let current = session.layout else { return }
            let page = ReaderEPUBContinuousPageID(section: current.chapter.spineIndex, page: session.pageIndex)
            let leading: CGFloat?
            if current.chapter.isFixedPage, let point = session.fixedPagePoint {
                let center = (horizontal ? surfaceSize.width : surfaceSize.height) / 2
                leading = current.continuousLeadingOffset(forFixedPoint: point, onPage: page.page, mode: mode).map { $0 - center }
            } else if let rubyMatch = session.rubySearchMatch {
                leading = current.continuousLeadingOffset(forRubyMatch: rubyMatch, onPage: page.page, mode: mode)
            } else {
                leading = session.readingOffset.flatMap {
                    current.continuousLeadingOffset(forLogicalOffset: $0, onPage: page.page, mode: mode)
                }
            }
            if let leading {
                continuousRestore = ContinuousRestore(presentation: session.presentation, page: page, leadingOffset: leading)
            }
            scroll.scrollTo(id: page, anchor: edge)
            adjustContinuousRestoreWhenSettled()
        }
        .onChange(of: mountedSections) { _, _ in
            guard let restore = continuousRestore, restore.presentation == session.presentation else { return }
            guard let current = session.layout else { return }
            let key = pageAddress(in: current, index: restore.page.page)
            if pageFrames[key] == nil { scroll.scrollTo(id: restore.page, anchor: edge) }
            adjustContinuousRestoreWhenSettled()
        }
        .onScrollPhaseChange { _, phase in
            continuousScrollPhase = phase
            if phase == .interacting || phase == .decelerating {
                scrollSettling?.cancel()
                beginContinuousScroll()
            }
            if phase == .idle { finishContinuousScroll() }
        }
        .onDisappear {
            suspendContinuousScroll(recording: false)
            adjustingContinuousRestore?.cancel()
            continuousGeometry = nil
            continuousRestore = nil
        }
    }

    private func adjustContinuousRestoreWhenSettled() {
        guard continuousRestore != nil else { return }
        adjustingContinuousRestore?.cancel()
        adjustingContinuousRestore = Task { @MainActor in
            do { try await Task.sleep(for: .milliseconds(65)) }
            catch { return }
            adjustContinuousRestore()
        }
    }

    private func adjustContinuousRestore() {
        guard let restore = continuousRestore, restore.presentation == session.presentation,
              let layout = session.layout, layout.chapter.spineIndex == restore.page.section,
              let mode = session.continuousWritingMode, let geometry = continuousGeometry,
              let page = pageFrames[pageAddress(in: layout, index: restore.page.page)] else { return }
        // The lazy stack may estimate the positions of pages it has not measured yet.
        let frame = layout.continuousFrame(onPage: restore.page.page, mode: mode).offsetBy(dx: page.minX, dy: page.minY)
        let pageLeading: CGFloat
        switch mode {
        case .horizontal: pageLeading = frame.minY
        case .verticalLeftToRight: pageLeading = frame.minX
        case .verticalRightToLeft: pageLeading = geometry.viewportExtent - frame.maxX
        }
        let maximum = max(0, geometry.scrollExtent - geometry.viewportExtent)
        let offset = min(maximum, max(0, geometry.offset + pageLeading + restore.leadingOffset))
        guard abs(geometry.offset - offset) > 1 else { return }
        if mode == .horizontal { scroll.scrollTo(y: offset) }
        else { scroll.scrollTo(x: offset) }
    }

    private var canRecordContinuousScroll: Bool {
        guard acceptsArrows, scenePhase == .active else { return false }
        #if os(macOS)
        return NSApp.isActive
        #else
        return true
        #endif
    }

    private func beginContinuousScroll() {
        guard canRecordContinuousScroll, !userScrolling else { return }
        adjustingContinuousRestore?.cancel()
        continuousRestore = nil
        session.cancelPositionRestoration()
        userScrolling = true
        session.setContinuousScrollActive(true)
    }

    private func finishContinuousScroll(whileSuspending: Bool = false) {
        guard userScrolling else { return }
        userScrolling = false
        updateContinuousViewport(recording: true, whileSuspending: whileSuspending)
        session.setContinuousScrollActive(false)
    }

    private func suspendContinuousScroll(recording: Bool) {
        scrollSettling?.cancel()
        continuousScrollPhase = .idle
        if recording {
            finishContinuousScroll(whileSuspending: true)
        } else {
            userScrolling = false
            session.setContinuousScrollActive(false)
        }
    }

    private func continuousPage(_ item: ContinuousPage, mode: ReaderEPUBWritingMode) -> some View {
        page(item.layout, index: item.id.page, crop: item.layout.continuousFrame(onPage: item.id.page, mode: mode))
    }

    private func updateContinuousViewport(recording: Bool, whileSuspending: Bool = false) {
        guard let mode = session.continuousWritingMode else { return }
        let viewport = CGRect(origin: .zero, size: surfaceSize)
        let layouts = Dictionary(uniqueKeysWithValues: session.continuousLayouts.map { (ObjectIdentifier($0), $0) })
        typealias Exposure = (page: ContinuousPage, local: CGRect, tableOffset: CGFloat?)
        let visible = pageFrames.compactMap { key, rect -> Exposure? in
            guard !key.tableContent, key.presentation == session.presentation,
                  let layout = layouts[key.layout], layout.pages.indices.contains(key.page) else { return nil }
            let frame = layout.continuousFrame(onPage: key.page, mode: mode).offsetBy(dx: rect.minX, dy: rect.minY)
            let exposure = frame.intersection(viewport)
            guard exposure.width > 1, exposure.height > 1 else { return nil }
            let page = ContinuousPage(layout: layout, id: .init(section: layout.chapter.spineIndex, page: key.page))
            return (page, exposure.offsetBy(dx: -rect.minX, dy: -rect.minY), tableOffset(for: key, in: layout))
        }

        // Short chapters can share a viewport before the scroll view has any scrollable distance.
        session.setContinuousVisibleSections(Set(visible.map { $0.page.id.section }))
        guard recording, canRecordContinuousScroll || (whileSuspending && acceptsArrows) else { return }
        let atEnd = continuousGeometry?.atEnd == true
        let ordered = visible.sorted {
            let left = $0.page.id
            let right = $1.page.id
            return (left.section, left.page) < (right.section, right.page)
        }
        func anchor(in item: Exposure) -> (offset: Int?, point: ReaderPagePoint?) {
            let layout = item.page.layout
            if layout.chapter.isFixedPage {
                return (nil, layout.visibleFixedPoint(onPage: item.page.id.page, in: item.local))
            }
            return (layout.continuousAnchorOffset(onPage: item.page.id.page, in: item.local,
                                                  tableOffset: item.tableOffset), nil)
        }
        if atEnd, let last = ordered.last, last.page.id == session.continuousLastPage {
            let position = anchor(in: last)
            session.pageScrolled(to: last.page.id, visibleOffset: position.offset, visibleFixedPoint: position.point,
                                 reachedScrollEnd: true)
            return
        }
        // Prefer the first visible content in reading order, skipping any exposed page margins.
        for item in ordered {
            let position = anchor(in: item)
            if position.offset != nil || position.point != nil {
                session.pageScrolled(to: item.page.id, visibleOffset: position.offset, visibleFixedPoint: position.point,
                                     reachedScrollEnd: false)
                return
            }
        }
        if !whileSuspending, let id = ordered.first?.page.id ?? scroll.viewID(type: ReaderEPUBContinuousPageID.self) {
            session.pageScrolled(to: id, visibleOffset: nil, reachedScrollEnd: false)
        }
    }

    private struct PagePlacement {
        let layout: ReaderEPUBLayout
        let index: Int
        let center: CGPoint
        var clip: CGRect?

        var section: Int { layout.chapter.spineIndex }
    }

    private static func pagePlacements(_ layout: ReaderEPUBLayout, spread: ReaderEPUBFixedSpread?, index: Int)
        -> (canvas: CGSize, pages: [PagePlacement]) {
        if let spread {
            let pages = spread.geometry.slots.compactMap { slot in
                spread.layouts[slot.section].map {
                    PagePlacement(layout: $0, index: 0, center: CGPoint(x: slot.rect.midX, y: slot.rect.midY))
                }
            }
            return (spread.geometry.canvas, pages)
        }
        let page = layout.pages[index]
        let size = page.size
        let center = CGPoint(x: size.width / 2, y: size.height / 2)
        var pages = [PagePlacement(layout: layout, index: index, center: center)]
        if let continuation = page.continuation {
            pages.append(PagePlacement(layout: continuation.layout, index: 0, center: center, clip: continuation.frame))
        }
        return (size, pages)
    }

    private func canStartPageTurn(_ right: Bool) -> Bool {
        guard acceptsArrows, session.selectedLocation == nil, !session.draggingSpineSelection else { return false }
        return right != (session.progress?.rightToLeft == true) ? session.canGoToNextPage : session.canGoToPreviousPage
    }

    private func transitionScene(viewport: CGSize) -> ReaderPageTurnScene? {
        #if os(iOS)
        guard UIDevice.current.userInterfaceIdiom == .pad, session.curlsPages, !reduceMotion else { return nil }
        #endif
        guard acceptsArrows, let layout = session.layout,
              viewport.width > 0, viewport.height > 0, layout.pages.indices.contains(session.pageIndex),
              pageMode || usesFixedPageViewport else { return nil }
        if let table = layout.pages[session.pageIndex].table, table.needsScroll { return nil }
        let offset = session.isReadingPanels ? session.fixedPanOffset() : nil
        return transitionScene(layout, spread: session.fixedSpread, index: session.pageIndex, viewport: viewport,
                               identity: session.presentation, requireWholePage: offset == nil, viewportOffset: offset)
    }

    private func transitionDestination(right: Bool, viewport: CGSize) async -> ReaderPageTurnDestination? {
        guard let preview = try? await session.previewPageTurn(right: right),
              let scene = transitionScene(preview.layout, spread: preview.spread, index: preview.index, viewport: viewport,
                                          identity: session.presentation, requireWholePage: false,
                                          viewportOffset: preview.viewportOffset) else { return nil }
        return ReaderPageTurnDestination(scene: scene, commit: { session.commitPageTurn(preview) })
    }

    private func transitionScene(_ layout: ReaderEPUBLayout, spread: ReaderEPUBFixedSpread?, index: Int, viewport: CGSize,
                                 identity: UUID, requireWholePage: Bool, viewportOffset: CGPoint? = nil) -> ReaderPageTurnScene? {
        let placements = Self.pagePlacements(layout, spread: spread, index: index)
        let canvas = placements.canvas
        guard !requireWholePage || (canvas.width <= viewport.width + 0.5 && canvas.height <= viewport.height + 0.5) else { return nil }
        let paperColor = ReaderEPUBTypography.background(layout.configuration.appearance.theme)
        let canvasOrigin = if let viewportOffset { CGPoint(x: -viewportOffset.x, y: -viewportOffset.y) }
            else { CGPoint(x: max(0, (viewport.width - canvas.width) / 2), y: 0) }
        let viewportBounds = CGRect(origin: .zero, size: viewport)
        struct Sheet {
            let placement: PagePlacement
            let origin: CGPoint
            let selection: Range<Int>?
            let highlights: [ReaderEPUBLayout.Highlight]
            let rubyMatch: ReaderEPUBChapter.RubySearchMatch?
        }
        var paperBounds = CGRect.null
        let sheets = placements.pages.map { page in
            let size = page.layout.pages[page.index].size
            let origin = CGPoint(x: canvasOrigin.x + page.center.x - size.width / 2,
                                 y: canvasOrigin.y + page.center.y - size.height / 2)
            paperBounds = paperBounds.union((page.layout.fixedPageBounds(onPage: page.index)
                ?? CGRect(origin: .zero, size: size)).offsetBy(dx: origin.x, dy: origin.y))
            let isCurrent = session.layout === page.layout && session.pageIndex == page.index
            return Sheet(placement: page, origin: origin, selection: session.selectionRange(in: page.layout),
                         highlights: session.displayedHighlights(in: page.layout),
                         rubyMatch: isCurrent ? session.rubySearchMatch : nil)
        }
        #if os(iOS)
        let background = UIColor.systemBackground.cgColor
        #else
        let background = NSColor.windowBackgroundColor.cgColor
        #endif
        let paper = paperBounds.intersection(viewportBounds)
        guard !paper.isEmpty, !paper.isNull else { return nil }
        return ReaderPageTurnScene(identity: identity, viewport: viewport, paper: paper, paperColor: paperColor,
                                   background: background) { context in
            context.setFillColor(paperColor)
            context.fill(CGRect(origin: canvasOrigin, size: canvas))
            for sheet in sheets {
                context.saveGState()
                context.translateBy(x: sheet.origin.x, y: sheet.origin.y)
                if let clip = sheet.placement.clip { context.clip(to: clip) }
                sheet.placement.layout.draw(page: sheet.placement.index, in: context, selection: sheet.selection,
                                            highlights: sheet.highlights, rubyMatch: sheet.rubyMatch,
                                            fillsPaper: sheet.placement.clip == nil)
                context.restoreGState()
            }
        }
    }

    private func fixedPageCanvas(_ layout: ReaderEPUBLayout, spread: ReaderEPUBFixedSpread?, canvas: CGSize,
                                 placements: [PagePlacement]) -> some View {
        ZStack(alignment: .topLeading) {
            Color(cgColor: ReaderEPUBTypography.background(layout.configuration.appearance.theme))
                .onTapGesture { session.tapBlank() }
            if spread != nil {
                ForEach(placements, id: \.section) { placement in
                    page(placement.layout, index: placement.index).position(placement.center)
                }
            } else if let placement = placements.first {
                page(placement.layout, index: placement.index).position(placement.center)
            }
            if let seam = spread?.geometry.seam {
                Color.clear.contentShape(Rectangle())
                    .frame(width: 1 / max(1, displayScale), height: canvas.height)
                    .position(x: seam, y: canvas.height / 2)
                    .onTapGesture { session.tapBlank() }
                    .accessibilityHidden(true)
            }
        }
        .frame(width: canvas.width, height: canvas.height)
    }

    private func fixedPage(_ layout: ReaderEPUBLayout, viewport: CGSize) -> some View {
        let spread = session.fixedSpread
        let presentation = session.presentation
        let (canvas, placements) = Self.pagePlacements(layout, spread: spread, index: session.pageIndex)
        let axes: Axis.Set = canvas.width > viewport.width + 0.5 ? [.horizontal, .vertical] : .vertical
        return ScrollView(axes) {
            fixedPageCanvas(layout, spread: spread, canvas: canvas, placements: placements)
        }
        #if os(iOS)
        .overlay {
            ReaderEPUBFixedPageCurl(scene: fixedCurlScene(layout, spread: spread, index: session.pageIndex, viewport: viewport),
                                   turnRight: session.pageTurnRight)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
        #endif
        .scrollPosition($pan)
        .onChange(of: session.presentation, initial: true) { _, _ in
            clearFixedPan()
            if let offset = session.fixedPanOffset() { pan.scrollTo(point: offset) }
        }
        .onScrollGeometryChange(for: CGRect.self) { $0.visibleRect } action: { old, visible in
            fixedVisible = visible
            guard acceptsArrows, magnification == nil, old.size == visible.size, old.origin != visible.origin else { return }
            if pan.isPositionedByUser || fixedPanOrigin?.presentation == presentation {
                session.showFixedPanViewport(visible, for: presentation)
            }
            // A wheel or scrollbar may move this viewport without a scroll phase.
            guard pan.isPositionedByUser, fixedScrollPhase == .idle else { return }
            if fixedPanOrigin == nil {
                session.cancelPositionRestoration()
                fixedPanOrigin = (session.presentation, old.origin)
            }
            fixedScrollSettling?.cancel()
            fixedScrollSettling = Task { @MainActor in
                do { try await Task.sleep(for: .milliseconds(160)) }
                catch { return }
                finishFixedPan(in: fixedVisible)
            }
        }
        .onScrollPhaseChange { old, phase, context in
            fixedScrollPhase = phase
            switch phase {
            case .tracking, .interacting:
                fixedScrollSettling?.cancel()
                if phase == .interacting, acceptsArrows, magnification == nil { session.cancelPositionRestoration() }
                if fixedPanOrigin == nil, acceptsArrows, magnification == nil {
                    fixedPanOrigin = (session.presentation, context.geometry.visibleRect.origin)
                }
            case .idle:
                if old == .interacting || old == .decelerating {
                    finishFixedPan(in: context.geometry.visibleRect)
                } else {
                    clearFixedPan()
                }
            case .decelerating:
                break
            case .animating:
                clearFixedPan()
            @unknown default:
                clearFixedPan()
            }
        }
        .onDisappear {
            clearFixedPan()
            fixedScrollPhase = .idle
        }
        .onChange(of: acceptsArrows) { _, active in
            if !active { clearFixedPan() }
        }
        .onChange(of: magnification != nil) { _, magnifying in
            if magnifying { clearFixedPan() }
        }
        .scaleEffect(magnification?.magnification ?? 1, anchor: magnification?.startAnchor ?? .center)
        .simultaneousGesture(fixedMagnifyGesture(in: viewport) { fixedVisible })
    }

    private func fixedMagnifyGesture(in viewport: CGSize, visible: @escaping () -> CGRect) -> some Gesture {
        MagnifyGesture().updating($magnification) { value, state, _ in
            state = value
        }.onEnded { value in
            guard acceptsArrows else { return }
            let target = CGPoint(x: value.startAnchor.x * viewport.width, y: value.startAnchor.y * viewport.height)
            session.magnifyFixedPage(by: value.magnification, at: target, in: visible())
        }
    }

    private func clearFixedPan() {
        fixedScrollSettling?.cancel()
        fixedScrollSettling = nil
        fixedPanOrigin = nil
    }

    private func finishFixedPan(in visible: CGRect) {
        defer { clearFixedPan() }
        guard acceptsArrows, magnification == nil, let origin = fixedPanOrigin,
              origin.presentation == session.presentation,
              hypot(visible.minX - origin.offset.x, visible.minY - origin.offset.y) >= 0.5 else { return }
        session.imagePanned(in: visible)
    }

    #if os(iOS)
    private func fixedCurlScene(_ layout: ReaderEPUBLayout, spread: ReaderEPUBFixedSpread?, index: Int,
                                viewport: CGSize) -> ReaderEPUBFixedPageCurl.Scene? {
        guard UIDevice.current.userInterfaceIdiom == .pad, acceptsArrows, session.curlsPages, !reduceMotion, !session.isReadingPanels,
              let scene = transitionScene(layout, spread: spread, index: index, viewport: viewport,
                                          identity: session.presentation, requireWholePage: true) else { return nil }
        return .init(sections: spread?.plan.sections ?? [layout.chapter.spineIndex],
                     viewport: scene.viewport, paper: UIColor(cgColor: scene.paperColor), draw: scene.draw)
    }
    #endif

    private var fixedFitsHorizontally: Bool {
        if let spread = session.fixedSpread {
            return spread.geometry.canvas.width <= spread.geometry.viewport.width + 0.5
        }
        if let layout = session.layout, layout.pages.indices.contains(session.pageIndex) {
            return layout.pages[session.pageIndex].size.width <= layout.configuration.viewport.width + 0.5
        }
        return false
    }
}

private enum ReaderEPUBMediaDetail: View, Identifiable {
    case image(ReaderEPUBImageDetail)
    case table(ReaderEPUBTableDetail)

    nonisolated var id: UUID {
        switch self {
        case .image(let image): image.id
        case .table(let table): table.id
        }
    }

    var body: some View {
        switch self {
        case .image(let image): image
        case .table(let table): table
        }
    }
}

private struct ReaderEPUBTableDetail: View {
    let layout: ReaderEPUBLayout
    let table: ReaderEPUBTableLayout.Fragment
    let onLink: (ReaderEPUBLayout.Hit) -> Void
    nonisolated let id = UUID()
    @Environment(\.dismiss) private var dismiss
    @State private var expandedFormula: ReaderEPUBFormulaDetail?

    private let tileHeight: CGFloat = 480
    private let margin: CGFloat = 16

    var body: some View {
        NavigationStack {
            GeometryReader { geometry in
                let scale = min(1.75, max(1, (geometry.size.width - 2 * margin) / table.width))
                ScrollView([.horizontal, .vertical]) {
                    LazyVStack(spacing: 0) {
                        ForEach(0..<Int(ceil(table.height / tileHeight)), id: \.self) { index in
                            tile(at: CGFloat(index) * tileHeight, scale: scale)
                        }
                    }
                    .accessibilityElement(children: .contain)
                    .accessibilityChildren {
                        let blocks = layout.accessibilityTableBlocks(table)
                        ZStack(alignment: .topLeading) {
                            ForEach(Array(blocks.enumerated()), id: \.element.id) { order, block in
                                let element = Color.clear
                                    .frame(width: block.frame.width * scale, height: block.frame.height * scale)
                                    .accessibilityElement()
                                    .accessibilityLabel(Text(verbatim: block.label))
                                    .accessibilitySortPriority(Double(blocks.count - order))
                                    .position(x: block.frame.midX * scale, y: block.frame.midY * scale)
                                let formula = block.formula.flatMap { $0.canExpand ? $0 : nil }
                                if let link = block.link, case .text(let hit) = link.activation {
                                    element.accessibilityAddTraits(.isLink)
                                        .accessibilityAction { onLink(hit) }
                                        .accessibilityActions {
                                            if let formula { Button("Open Formula") { openFormula(formula) } }
                                        }
                                } else if let formula {
                                    element.accessibilityAddTraits(.isButton).accessibilityAction { openFormula(formula) }
                                } else {
                                    element.accessibilityAddTraits(.isStaticText)
                                }
                            }
                        }
                        .frame(width: table.width * scale, height: table.height * scale, alignment: .topLeading)
                    }
                    .padding(margin)
                    .frame(minWidth: geometry.size.width)
                }
            }
            .background(Color(cgColor: ReaderEPUBTypography.background(layout.configuration.appearance.theme)))
            .navigationTitle("Table")
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done", systemImage: "checkmark") { dismiss() }
                        .labelStyle(.iconOnly)
                }
            }
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
        }
        .sheet(item: $expandedFormula) { $0 }
        #if os(macOS)
        .frame(minWidth: 640, minHeight: 480)
        .onExitCommand { dismiss() }
        #endif
    }

    private func tile(at y: CGFloat, scale: CGFloat) -> some View {
        let height = min(tileHeight, table.height - y)
        return Canvas { context, _ in
            context.withCGContext { canvas in
                canvas.scaleBy(x: scale, y: scale)
                canvas.translateBy(x: 0, y: -y)
                canvas.clip(to: CGRect(x: 0, y: y, width: table.width, height: height))
                layout.drawTablePreview(table, in: canvas)
            }
        }
        .frame(width: table.width * scale, height: height * scale)
        .contentShape(Rectangle())
        .onTapGesture { location in
            let point = CGPoint(x: location.x / scale, y: y + location.y / scale)
            if let formula = layout.tableFormula(at: point, in: table), formula.canExpand {
                openFormula(formula)
                return
            }
            guard let hit = layout.tableHit(at: point, in: table),
                  layout.chapter.link(at: hit.logicalOffset, affinity: hit.affinity) != nil else { return }
            onLink(hit)
        }
    }

    private func openFormula(_ formula: ReaderEPUBLayout.EmbeddedFormula) {
        expandedFormula = ReaderEPUBFormulaDetail(layout: layout, formula: formula)
    }
}

private struct ReaderEPUBImageDetail: View, Identifiable {
    let preview: ReaderEPUBLayout.ImagePreview
    nonisolated let id = UUID()
    @Environment(\.dismiss) private var dismiss
    @State private var image: CGImage?
    @State private var finished = false
    @State private var isFullScreen = false
    @State private var scale: CGFloat = 1
    @GestureState private var magnification: CGFloat = 1

    var body: some View {
        ZStack {
            (isFullScreen ? Color.black : Color.white).ignoresSafeArea()
            if let image {
                GeometryReader { geometry in
                    let fit = min(geometry.size.width / CGFloat(image.width), geometry.size.height / CGFloat(image.height))
                    let zoom = min(4, max(1, scale * magnification))
                    ScrollView([.horizontal, .vertical]) {
                        Image(image, scale: 1, label: preview.description.isEmpty ? Text("Image") : Text(verbatim: preview.description))
                            .resizable()
                            .frame(width: CGFloat(image.width) * fit * zoom, height: CGFloat(image.height) * fit * zoom)
                            .frame(minWidth: geometry.size.width, minHeight: geometry.size.height)
                            .contentShape(Rectangle())
                            .onTapGesture { isFullScreen.toggle() }
                            .accessibilityAction(named: isFullScreen ? Text("Show Image Controls") : Text("Show Full Screen")) {
                                isFullScreen.toggle()
                            }
                    }
                    .simultaneousGesture(MagnifyGesture()
                        .updating($magnification) { value, state, _ in state = value.magnification }
                        .onEnded { scale = min(4, max(1, scale * $0.magnification)) })
                }
                .padding(.horizontal, isFullScreen ? 0 : 18)
            } else if finished {
                Text("Image unavailable")
            } else {
                ProgressView()
            }
        }
        .foregroundStyle(isFullScreen ? Color.white : Color.black)
        .safeAreaInset(edge: .top, spacing: 0) {
            if !isFullScreen {
                Text("Image")
                    .font(.headline)
                    .accessibilityAddTraits(.isHeader)
                    .frame(maxWidth: .infinity)
                    .frame(height: 54)
                    .overlay(alignment: .trailing) {
                        Button("Done", systemImage: "checkmark") { dismiss() }
                            .labelStyle(.iconOnly)
                            .buttonStyle(.borderedProminent)
                            .buttonBorderShape(.circle)
                            .tint(.black)
                            .controlSize(.large)
                            .padding(.trailing, 12)
                    }
                    .background(Color.white)
            }
        }
        .preferredColorScheme(isFullScreen ? .dark : .light)
        .task {
            image = await preview.load()
            finished = true
        }
        #if os(iOS)
        .statusBarHidden(isFullScreen)
        .persistentSystemOverlays(isFullScreen ? .hidden : .automatic)
        #elseif os(macOS)
        .frame(minWidth: 640, minHeight: 480)
        .onExitCommand {
            if isFullScreen { isFullScreen = false }
            else { dismiss() }
        }
        #endif
    }
}

private struct ReaderEPUBFormulaDetail: View, Identifiable {
    let layout: ReaderEPUBLayout
    let formula: ReaderEPUBLayout.EmbeddedFormula
    let id = UUID()
    @Environment(\.dismiss) private var dismiss
    @State private var scale = 1.0

    var body: some View {
        NavigationStack {
            ScrollView([.horizontal, .vertical]) {
                Canvas { context, _ in
                    context.withCGContext { canvas in
                        layout.drawFormula(formula, in: canvas, scale: scale)
                    }
                }
                .frame(width: formula.size.width * scale, height: formula.size.height * scale)
                .padding(24)
                .accessibilityRepresentation {
                    Text(verbatim: formula.formula.description)
                }
            }
            .background(Color(cgColor: ReaderEPUBTypography.background(layout.configuration.appearance.theme)))
            .simultaneousGesture(MagnifyGesture().onEnded { adjust(by: $0.magnification) })
            .navigationTitle("Formula")
            .toolbar {
                Button("Zoom Out", systemImage: "minus.magnifyingglass") { adjust(by: 0.8) }.disabled(scale <= 0.25)
                Button("Zoom In", systemImage: "plus.magnifyingglass") { adjust(by: 1.25) }.disabled(scale >= 4)
                Button("Done") { dismiss() }
            }
        }
        #if os(macOS)
        .frame(minWidth: 480, minHeight: 300)
        #endif
    }

    private func adjust(by amount: CGFloat) { scale = min(4, max(0.25, scale * amount)) }
}

#if os(macOS)
/// The window-level monitor keeps a single mouse drag alive when a page's NSView is replaced.
private struct ReaderEPUBMouseSelection: NSViewRepresentable {
    let progressOverlayVisible: Bool
    let contextAnchor: ContextAnchor
    let began: (Bool) -> Void
    let changed: (CGPoint, CGPoint) -> Void
    let finished: () -> Void
    let cancelled: () -> Void
    let cancelActions: () -> Bool
    let hasDraft: () -> Bool

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> Surface {
        let view = Surface(frame: .zero)
        contextAnchor.view = view
        context.coordinator.view = view
        context.coordinator.start()
        return view
    }

    func updateNSView(_ view: Surface, context: Context) {
        context.coordinator.callbacks = self
    }

    static func dismantleNSView(_ view: Surface, coordinator: Coordinator) {
        coordinator.stop()
    }

    final class Surface: NSView {
        override var isFlipped: Bool { true }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }

    @MainActor
    final class ContextAnchor {
        weak var view: Surface?

        func viewportPoint(_ windowPoint: CGPoint) -> CGPoint? {
            guard let view, view.window != nil else { return nil }
            let point = view.convert(windowPoint, from: nil)
            return view.bounds.contains(point) ? point : nil
        }
    }

    @MainActor
    final class Coordinator {
        weak var view: Surface?
        var callbacks: ReaderEPUBMouseSelection?
        private var monitor: Any?
        private var origin: CGPoint?

        func start() {
            monitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .leftMouseDragged, .leftMouseUp, .keyDown]) {
                [weak self] event in
                guard let self else { return event }
                return self.receive(event)
            }
        }

        func stop() {
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = nil
            origin = nil
        }

        private func receive(_ event: NSEvent) -> NSEvent? {
            guard let view, let callbacks, let window = view.window, event.window == window,
                  !view.isHiddenOrHasHiddenAncestor else { return event }
            let point = view.convert(event.locationInWindow, from: nil)
            switch event.type {
            case .leftMouseDown where event.modifierFlags.contains(.control):
                origin = nil
            case .leftMouseDown:
                let content = window.contentView
                let hit = content?.hitTest(content?.superview?.convert(event.locationInWindow, from: nil)
                                           ?? event.locationInWindow)
                let insideSelection = (hit as? ReaderEPUBSelectionHitTarget)?
                    .containsSelection(at: event.locationInWindow) ?? false
                callbacks.began(insideSelection)
                let onProgress = callbacks.progressOverlayVisible && ReaderEbookProgressBar.contains(point, in: view.bounds)
                origin = view.bounds.contains(point) && !onProgress ? point : nil
            case .leftMouseDragged:
                if let origin, hypot(point.x - origin.x, point.y - origin.y) >= 3 {
                    callbacks.changed(origin, point)
                }
            case .leftMouseUp:
                let selected = callbacks.hasDraft()
                if origin != nil { callbacks.finished() }
                origin = nil
                if selected { return nil }
            case .keyDown where event.keyCode == 53:
                if callbacks.hasDraft() {
                    callbacks.cancelled()
                    origin = nil
                    return nil
                }
                if callbacks.cancelActions() { return nil }
            default: break
            }
            return event
        }
    }
}
#endif

#if os(iOS)
private struct ReaderEPUBPadSelectionMenu: UIViewRepresentable {
    let id: UUID?
    let target: CGRect?
    let actions: [UIMenuElement]
    let lookupTerm: String?

    func makeUIView(context: Context) -> Surface { Surface(frame: .zero) }

    func updateUIView(_ view: Surface, context: Context) { view.configure(self) }

    final class Surface: UIView, @preconcurrency UIEditMenuInteractionDelegate {
        private lazy var menu = UIEditMenuInteraction(delegate: self)
        private var configuration: ReaderEPUBPadSelectionMenu?
        private var shownID: UUID?

        override init(frame: CGRect) {
            super.init(frame: frame)
            addInteraction(menu)
        }

        required init?(coder: NSCoder) { nil }

        func configure(_ next: ReaderEPUBPadSelectionMenu) {
            configuration = next
            guard let id = next.id, let target = next.target else {
                if shownID != nil { menu.dismissMenu(); shownID = nil }
                return
            }
            guard let window, !window.isHidden, shownID != id else { return }
            shownID = id
            menu.presentEditMenu(with: .init(identifier: id as NSUUID, sourcePoint: CGPoint(x: target.midX, y: target.midY)))
        }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            if window == nil { shownID = nil }
            else if let configuration { configure(configuration) }
        }

        func editMenuInteraction(_ interaction: UIEditMenuInteraction, menuFor configuration: UIEditMenuConfiguration,
                                 suggestedActions: [UIMenuElement]) -> UIMenu? {
            guard let selection = self.configuration, selection.target != nil else { return nil }
            var actions = selection.actions
            if let term = selection.lookupTerm {
                actions.append(UIAction(title: String(localized: "Look Up"), image: UIImage(systemName: "book")) { [weak self] _ in
                    self?.lookUp(term)
                })
            }
            return UIMenu(children: actions)
        }

        func editMenuInteraction(_ interaction: UIEditMenuInteraction, targetRectFor configuration: UIEditMenuConfiguration) -> CGRect {
            self.configuration?.target ?? .null
        }

        private func lookUp(_ term: String) {
            var responder = next
            while let current = responder {
                if let controller = current as? UIViewController {
                    guard controller.presentedViewController == nil else { return }
                    controller.present(UIReferenceLibraryViewController(term: term), animated: true)
                    return
                }
                responder = current.next
            }
        }
    }
}

private struct ReaderEPUBSelectionHandle: View {
    let caret: ReaderEPUBLayout.SelectionCaret?

    var body: some View {
        Color.clear
            .frame(width: 44, height: 44)
            .contentShape(Rectangle())
            .overlay {
                if let caret {
                    RoundedRectangle(cornerRadius: 1)
                        .fill(Color.accentColor)
                        .frame(width: caret.bar.width, height: caret.bar.height)
                        .offset(x: caret.bar.midX - caret.knob.x, y: caret.bar.midY - caret.knob.y)
                        .allowsHitTesting(false)
                    Circle().fill(Color.accentColor)
                        .frame(width: 12, height: 12)
                        .allowsHitTesting(false)
                }
            }
    }
}
#endif
