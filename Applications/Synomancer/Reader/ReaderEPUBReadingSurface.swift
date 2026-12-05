import SwiftUI
import Translation
#if os(macOS)
import AppKit
#endif

struct ReaderEPUBReadingSurface: View {
    private static let selectionSpace = "EPUB selection viewport"

    private struct PageAddress: Hashable, Sendable {
        let layout: ObjectIdentifier
        let page: Int
    }

    private struct PageFrames: PreferenceKey {
        static let defaultValue: [PageAddress: CGRect] = [:]
        static func reduce(value: inout [PageAddress: CGRect], nextValue: () -> [PageAddress: CGRect]) {
            value.merge(nextValue(), uniquingKeysWith: { _, next in next })
        }
    }

    let session: ReaderEPUBSession
    let acceptsArrows: Bool
    let pageMode: Bool
    @Environment(\.displayScale) private var displayScale
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase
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
    @State private var userScrolling = false
    @State private var expandedFormula: ReaderEPUBFormulaDetail?
    @State private var showingTranslation = false
    @State private var translationText = ""
    @State private var pageFrames: [PageAddress: CGRect] = [:]
    @State private var surfaceSize = CGSize.zero
    @State private var trackingDrag = false
    @State private var edgeDirection: Bool?
    @State private var edgeTask: Task<Void, Never>?
    @GestureState private var gestureActive = false
    #if os(iOS)
    @GestureState private var handleGestureActive = false
    @State private var grabbedHandle: ReaderEPUBSpineSelection.Edge?
    @State private var handleDragOffset = CGSize.zero
    #endif

    var body: some View {
        GeometryReader { geometry in
            Group {
                if let layout = session.layout, layout.pages.indices.contains(session.pageIndex) {
                    if session.fixed && (pageMode || session.continuousWritingMode == nil) {
                        fixedPage(layout, viewport: geometry.size)
                    } else if pageMode {
                        page(layout, index: session.pageIndex)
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
        .onPreferenceChange(PageFrames.self) { frames in
            pageFrames = frames
            updateContinuousViewport(recording: userScrolling)
            if !userScrolling { adjustContinuousRestoreWhenSettled() }
        }
        .onGeometryChange(for: CGSize.self) { $0.size } action: { size in
            surfaceSize = size
            session.setViewport(size)
        }
        #if os(iOS)
        .simultaneousGesture(spineSelectionGesture, including: acceptsArrows && session.supportsSpineSelection ? .all : .none)
        .onChange(of: gestureActive) { _, active in
            if !active, trackingDrag {
                Task { @MainActor in
                    await Task.yield()
                    if !gestureActive, trackingDrag, grabbedHandle == nil { finishDrag(cancelled: true) }
                }
            }
        }
        .overlay { selectionHandles }
        .overlay(alignment: .bottom) {
            if acceptsArrows, session.hasCompletedSelection {
                HStack {
                    Button("Translate Selection", systemImage: "translate", action: translateSelection)
                    if let addSelectionToNote {
                        Button("Add to Note", systemImage: "note.text", action: addSelectionToNote)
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
        .modifier(ReaderPageArrowKeys(enabled: acceptsArrows, turn: session.turnWithArrow))
        .sheet(item: $expandedFormula) { $0 }
        .translationPresentation(isPresented: $showingTranslation, text: translationText,
                                 attachmentAnchor: .point(.bottom))
        .onChange(of: showingTranslation) { _, visible in
            if !visible { translationText = "" }
        }
        .onChange(of: acceptsArrows) { _, active in
            if !active { showingTranslation = false }
        }
        #if os(macOS)
        .background {
            if acceptsArrows, session.supportsSpineSelection {
                ReaderEPUBMouseSelection(progressOverlayVisible: progressOverlayVisible,
                                         changed: { start, current in updateDrag(from: start, to: current, beginsAtWord: false) },
                                         finished: { finishDrag() }, cancelled: { finishDrag(cancelled: true) },
                                         hasDraft: { session.draggingSpineSelection })
            }
        }
        .background {
            ReaderTrackpadPageInput(enabled: acceptsArrows && transitionScene(viewport: surfaceSize) == nil
                                    && session.continuousWritingMode == nil
                                    && (session.fixed ? fixedFitsHorizontally : pageMode),
                                    canTurn: { session.selectedLocation == nil && !currentTableScrolls }, turn: session.turnWithArrow)
        }
        #endif
    }

    private func page(_ layout: ReaderEPUBLayout, index: Int, crop: CGRect? = nil) -> some View {
        let continuous = crop != nil
        var page = ReaderEPUBPageView(layout: layout, index: index, viewportCrop: crop)
        if layout === session.layout {
            page.selection = session.selection
            if acceptsArrows, session.hasCompletedSelection, let selector = session.selectedLocation?.selector {
                page.onTranslateSelection = translateSelection
                page.onAddSelectionToNote = addSelectionToNote
                page.onReadSelection = { if session.acceptsPageArrows { session.readAloud(selection: selector) } }
            }
            page.rubyMatch = session.rubySearchMatch
            page.highlights = session.highlights
            if index == session.pageIndex { page.tableFocus = session.readingOffset }
        } else { page.highlights = session.highlights(in: layout.chapter) }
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
        #if os(iOS)
        if acceptsArrows, session.supportsSpineSelection, layout.pages[index].table == nil {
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
        if acceptsArrows, !continuous, session.fixed ? fixedFitsHorizontally : pageMode,
           layout.pages[index].table?.needsHorizontalScroll != true {
            page.onSwipe = { session.turnWithArrow($0) }
        }
        if pageMode, !session.fixed, layout.pages[index].table == nil, session.curlsPages { page.curlRight = session.pageTurnRight }
        return page.background {
            if continuous || (layout.pages[index].table == nil && !layout.chapter.isFixedPage) {
                GeometryReader { geometry in
                    // Selection and progress use coordinates in the original layout page.
                    let origin = geometry.frame(in: .named(Self.selectionSpace)).origin
                    let uncropped = CGPoint(x: origin.x - (crop?.minX ?? 0), y: origin.y - (crop?.minY ?? 0))
                    Color.clear.preference(key: PageFrames.self, value: [
                        PageAddress(layout: ObjectIdentifier(layout), page: index):
                            CGRect(origin: uncropped, size: layout.pages[index].size)
                    ])
                }
            }
        }
    }

    private func translateSelection() {
        guard acceptsArrows else { return }
        let text = session.translationSelectionText()
        guard !text.isEmpty else { return }
        translationText = text
        showingTranslation = true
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
                            guard let layout = session.layout else { return }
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
        guard acceptsArrows, session.supportsSpineSelection, let layout = session.layout,
              let point = session.selectionBounds?[edge], point.section == layout.chapter.spineIndex else { return nil }
        let identity = ObjectIdentifier(layout)
        for (key, rect) in pageFrames where key.layout == identity && rect.intersects(viewport) {
            if let caret = layout.selectionCaret(at: point.offset, edge: edge, onPage: key.page)?.translated(by: rect.origin),
               viewport.contains(caret.knob) { return caret }
        }
        return nil
    }

    private func moveHandle(_ identity: ReaderEPUBSpineSelection.Edge, caret: ReaderEPUBLayout.SelectionCaret?, drag: DragGesture.Value) {
        if grabbedHandle == nil {
            guard let layout = session.layout, let caret, !trackingDrag,
                  session.beginSelectionAdjustment(identity, on: layout) else { return }
            grabbedHandle = identity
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
    }
    #endif

    private func pagePoint(at position: CGPoint, in layout: ReaderEPUBLayout) -> (index: Int, point: CGPoint)? {
        let identity = ObjectIdentifier(layout)
        guard let (key, frame) = pageFrames.first(where: { $0.key.layout == identity && $0.value.contains(position) }) else { return nil }
        return (key.page, CGPoint(x: position.x - frame.minX, y: position.y - frame.minY))
    }

    private func selectionPage(at position: CGPoint) -> (layout: ReaderEPUBLayout, index: Int, point: CGPoint)? {
        let layouts = session.continuousWritingMode == nil ? [session.layout].compactMap { $0 } : session.continuousLayouts
        for layout in layouts where !layout.chapter.isFixedPage {
            if let hit = pagePoint(at: position, in: layout), layout.pages[hit.index].table == nil,
               session.continuousWritingMode.map({ layout.continuousFrame(onPage: hit.index, mode: $0).contains(hit.point) }) ?? true {
                return (layout, hit.index, hit.point)
            }
        }
        return nil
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
        guard session.layout === layout else { return }
        let page = ReaderEPUBPageView(layout: layout, index: index)
        let character = page.sourceCharacter(at: point)
        let pressedOffset = character?.lowerBound
        if let pressedOffset, session.retainSelectionForContext(at: pressedOffset, on: layout) { return }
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
            if let offset = session.readingOffset,
               let leading = current.continuousLeadingOffset(forLogicalOffset: offset, onPage: page.page, mode: mode) {
                continuousRestore = ContinuousRestore(presentation: session.presentation, page: page, leadingOffset: leading)
            }
            scroll.scrollTo(id: page, anchor: edge)
            adjustContinuousRestoreWhenSettled()
        }
        .onChange(of: mountedSections) { _, _ in
            guard let restore = continuousRestore, restore.presentation == session.presentation else { return }
            guard let current = session.layout else { return }
            let key = PageAddress(layout: ObjectIdentifier(current), page: restore.page.page)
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
        .onChange(of: scenePhase) { _, phase in
            if phase != .active { suspendContinuousScroll() }
        }
        #if os(macOS)
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.willResignActiveNotification)) { _ in
            suspendContinuousScroll()
        }
        #endif
        .onDisappear {
            suspendContinuousScroll()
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
              let page = pageFrames[PageAddress(layout: ObjectIdentifier(layout), page: restore.page.page)] else { return }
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
        userScrolling = true
        session.setContinuousScrollActive(true)
    }

    private func finishContinuousScroll() {
        guard userScrolling else { return }
        userScrolling = false
        updateContinuousViewport(recording: true)
        session.setContinuousScrollActive(false)
    }

    private func suspendContinuousScroll() {
        scrollSettling?.cancel()
        continuousScrollPhase = .idle
        userScrolling = false
        session.setContinuousScrollActive(false)
    }

    private func continuousPage(_ item: ContinuousPage, mode: ReaderEPUBWritingMode) -> some View {
        page(item.layout, index: item.id.page, crop: item.layout.continuousFrame(onPage: item.id.page, mode: mode))
    }

    private func updateContinuousViewport(recording: Bool) {
        guard let mode = session.continuousWritingMode else { return }
        let viewport = CGRect(origin: .zero, size: surfaceSize)
        let layouts = Dictionary(uniqueKeysWithValues: session.continuousLayouts.map { (ObjectIdentifier($0), $0) })
        let visible = pageFrames.compactMap { key, rect -> (page: ContinuousPage, local: CGRect)? in
            guard let layout = layouts[key.layout], layout.pages.indices.contains(key.page) else { return nil }
            let frame = layout.continuousFrame(onPage: key.page, mode: mode).offsetBy(dx: rect.minX, dy: rect.minY)
            let exposure = frame.intersection(viewport)
            guard exposure.width > 1, exposure.height > 1 else { return nil }
            let page = ContinuousPage(layout: layout, id: .init(section: layout.chapter.spineIndex, page: key.page))
            return (page, exposure.offsetBy(dx: -rect.minX, dy: -rect.minY))
        }

        // Short chapters can share a viewport before the scroll view has any scrollable distance.
        session.setContinuousVisibleSections(Set(visible.map { $0.page.id.section }))
        guard recording, canRecordContinuousScroll else { return }
        let atEnd = continuousGeometry?.atEnd == true
        let ordered = visible.sorted {
            let left = $0.page.id
            let right = $1.page.id
            return (left.section, left.page) < (right.section, right.page)
        }
        if atEnd, let last = ordered.last, last.page.id == session.continuousLastPage {
            let offset = last.page.layout.continuousAnchorOffset(onPage: last.page.id.page, in: last.local)
            session.pageScrolled(to: last.page.id, visibleOffset: offset, reachedScrollEnd: true)
            return
        }
        // Prefer the first visible content in reading order, skipping any exposed page margins.
        for item in ordered {
            if let offset = item.page.layout.continuousAnchorOffset(onPage: item.page.id.page, in: item.local) {
                session.pageScrolled(to: item.page.id, visibleOffset: offset, reachedScrollEnd: false)
                return
            }
        }
        if let id = ordered.first?.page.id ?? scroll.viewID(type: ReaderEPUBContinuousPageID.self) {
            session.pageScrolled(to: id, visibleOffset: nil, reachedScrollEnd: false)
        }
    }

    private struct PagePlacement {
        let layout: ReaderEPUBLayout
        let index: Int
        let center: CGPoint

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
        let size = layout.pages[index].size
        return (size, [.init(layout: layout, index: index, center: CGPoint(x: size.width / 2, y: size.height / 2))])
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
              pageMode || (session.fixed && session.continuousWritingMode == nil) else { return nil }
        if let table = layout.pages[session.pageIndex].table, table.needsHorizontalScroll { return nil }
        return transitionScene(layout, spread: session.fixedSpread, index: session.pageIndex, viewport: viewport,
                               identity: session.presentation, requireWholePage: true)
    }

    private func transitionDestination(right: Bool, viewport: CGSize) async -> ReaderPageTurnDestination? {
        guard let preview = try? await session.previewPageTurn(right: right),
              let scene = transitionScene(preview.layout, spread: preview.spread, index: preview.index, viewport: viewport,
                                          identity: session.presentation, requireWholePage: false) else { return nil }
        return ReaderPageTurnDestination(scene: scene, commit: { session.commitPageTurn(preview) })
    }

    private func transitionScene(_ layout: ReaderEPUBLayout, spread: ReaderEPUBFixedSpread?, index: Int, viewport: CGSize,
                                 identity: UUID, requireWholePage: Bool) -> ReaderPageTurnScene? {
        let placements = Self.pagePlacements(layout, spread: spread, index: index)
        let canvas = placements.canvas
        guard !requireWholePage || (canvas.width <= viewport.width + 0.5 && canvas.height <= viewport.height + 0.5) else { return nil }
        let paperColor = ReaderEPUBTypography.background(layout.configuration.appearance.theme)
        let padding = max(0, (viewport.width - canvas.width) / 2)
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
            let origin = CGPoint(x: padding + page.center.x - size.width / 2, y: page.center.y - size.height / 2)
            paperBounds = paperBounds.union((page.layout.fixedPageBounds(onPage: page.index)
                ?? CGRect(origin: .zero, size: size)).offsetBy(dx: origin.x, dy: origin.y))
            let isCurrent = session.layout === page.layout && session.pageIndex == page.index
            return Sheet(placement: page, origin: origin, selection: isCurrent ? session.selection : nil,
                         highlights: isCurrent ? session.highlights : session.highlights(in: page.layout.chapter),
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
            context.fill(CGRect(origin: CGPoint(x: padding, y: 0), size: canvas))
            for sheet in sheets {
                context.saveGState()
                context.translateBy(x: sheet.origin.x, y: sheet.origin.y)
                sheet.placement.layout.draw(page: sheet.placement.index, in: context, selection: sheet.selection,
                                            highlights: sheet.highlights, rubyMatch: sheet.rubyMatch)
                context.restoreGState()
            }
        }
    }

    private func fixedPage(_ layout: ReaderEPUBLayout, viewport: CGSize) -> some View {
        let spread = session.fixedSpread
        let (canvas, placements) = Self.pagePlacements(layout, spread: spread, index: session.pageIndex)
        let axes: Axis.Set = canvas.width > viewport.width + 0.5 ? [.horizontal, .vertical] : .vertical
        return ScrollView(axes) {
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
            if let offset = session.fixedPanOffset() { pan.scrollTo(point: offset) }
        }
        .onScrollGeometryChange(for: CGRect.self) { $0.visibleRect } action: { _, visible in fixedVisible = visible }
        .onScrollPhaseChange { old, phase in
            if phase == .idle, old == .interacting || old == .decelerating, acceptsArrows {
                session.imagePanned(in: fixedVisible)
            }
        }
        .scaleEffect(magnification?.magnification ?? 1, anchor: magnification?.startAnchor ?? .center)
        .simultaneousGesture(MagnifyGesture().updating($magnification) { value, state, _ in
            state = value
        }.onEnded { value in
            guard acceptsArrows else { return }
            let target = CGPoint(x: value.startAnchor.x * viewport.width, y: value.startAnchor.y * viewport.height)
            session.magnifyFixedPage(by: value.magnification, at: target, in: fixedVisible)
        })
    }

    #if os(iOS)
    private func fixedCurlScene(_ layout: ReaderEPUBLayout, spread: ReaderEPUBFixedSpread?, index: Int,
                                viewport: CGSize) -> ReaderEPUBFixedPageCurl.Scene? {
        guard UIDevice.current.userInterfaceIdiom == .pad, acceptsArrows, session.curlsPages, !reduceMotion,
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
                .accessibilityLabel(formula.formula.description)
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
    let changed: (CGPoint, CGPoint) -> Void
    let finished: () -> Void
    let cancelled: () -> Void
    let hasDraft: () -> Bool

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> Surface {
        let view = Surface(frame: .zero)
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
            case .leftMouseDown:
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
            case .keyDown where event.keyCode == 53 && callbacks.hasDraft():
                callbacks.cancelled()
                origin = nil
                return nil
            default: break
            }
            return event
        }
    }
}
#endif

#if os(iOS)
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
