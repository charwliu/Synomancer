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
    @Environment(\.addEbookSelectionToNote) private var addSelectionToNote
    @GestureState private var magnification: MagnifyGesture.Value?
    @State private var scroll = ScrollPosition(idType: Int.self)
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
                    if session.fixed {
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
        }
        .onPreferenceChange(PageFrames.self) { pageFrames = $0 }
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
                ReaderEPUBMouseSelection(changed: { start, current in updateDrag(from: start, to: current, beginsAtWord: false) },
                                         finished: { finishDrag() }, cancelled: { finishDrag(cancelled: true) },
                                         hasDraft: { session.draggingSpineSelection })
            }
        }
        .background {
            ReaderTrackpadPageInput(enabled: acceptsArrows && (session.fixed ? fixedFitsHorizontally : pageMode),
                                    canTurn: { session.selectedLocation == nil && !currentTableScrolls }, turn: session.turnWithArrow)
        }
        #endif
    }

    private func page(_ layout: ReaderEPUBLayout, index: Int) -> some View {
        var page = ReaderEPUBPageView(layout: layout, index: index)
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
        page.onTextHit = { session.tap($0, on: layout, point: $1) }
        page.onGraphicalLink = { session.tapLink($0, on: layout, point: $1) }
        page.onImageHit = { session.tapImage(at: $0, on: layout) }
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
            if let pressedOffset, session.retainSelectionForContext(at: pressedOffset, on: layout) { return }
            session.select(range, on: layout, pressedOffset: pressedOffset)
        }
        if acceptsArrows, !session.draggingSpineSelection {
            page.onReadFromHere = { session.readAloudFromContext(at: $0, on: layout) }
        }
        if acceptsArrows, session.fixed ? fixedFitsHorizontally : pageMode,
           layout.pages[index].table?.needsHorizontalScroll != true {
            page.onSwipe = { session.turnWithArrow($0) }
        }
        if pageMode, !session.fixed, layout.pages[index].table == nil, session.curlsPages { page.curlRight = session.pageTurnRight }
        return page.background {
            if layout.pages[index].table == nil, !layout.chapter.isFixedPage {
                GeometryReader { geometry in
                    Color.clear.preference(key: PageFrames.self, value: [
                        PageAddress(layout: ObjectIdentifier(layout), page: index): geometry.frame(in: .named(Self.selectionSpace))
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

    private func updateDrag(from origin: CGPoint, to current: CGPoint, beginsAtWord: Bool) {
        guard let layout = session.layout else { return }
        if !trackingDrag {
            guard let start = pagePoint(at: origin, in: layout) else { return }
            if beginsAtWord {
                beginWordSelection(at: start.point, index: start.index, in: layout)
            } else if let hit = layout.hit(at: start.point, onPage: start.index) {
                session.beginSpineSelection(hit.logicalOffset..<hit.logicalOffset, on: layout)
                trackingDrag = session.draggingSpineSelection
            }
        }
        guard trackingDrag else { return }
        updateFocus(at: current, edgePosition: current)
    }

    private func beginWordSelection(at point: CGPoint, index: Int, in layout: ReaderEPUBLayout) {
        guard acceptsArrows, !trackingDrag, session.layout === layout else { return }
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
        if let position = pagePoint(at: position, in: layout), let hit = layout.hit(at: position.point, onPage: position.index) {
            session.extendSpineSelection(to: hit.logicalOffset, on: layout)
        }
        let horizontal = pageMode || layout.writingMode != .horizontal
        let reversed = horizontal && (pageMode ? session.progress?.rightToLeft == true : layout.writingMode == .verticalRightToLeft)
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

    private func continuous(_ layout: ReaderEPUBLayout) -> some View {
        let horizontal = layout.writingMode != .horizontal
        return ScrollView(horizontal ? .horizontal : .vertical) {
            if horizontal {
                LazyHStack(spacing: 0) {
                    ForEach(layout.pages.indices, id: \.self) { page(layout, index: $0).environment(\.layoutDirection, .leftToRight) }
                }
                .scrollTargetLayout()
            } else {
                LazyVStack(spacing: 0) {
                    ForEach(layout.pages.indices, id: \.self) { page(layout, index: $0) }
                }
                .scrollTargetLayout()
            }
        }
        .environment(\.layoutDirection, horizontal && layout.writingMode == .verticalRightToLeft ? .rightToLeft : .leftToRight)
        .scrollPosition($scroll, anchor: horizontal ? .leading : .top)
        .onChange(of: session.presentation, initial: true) { _, _ in
            userScrolling = false
            scroll.scrollTo(id: session.pageIndex, anchor: horizontal ? .leading : .top)
        }
        .onScrollPhaseChange { _, phase in
            if phase == .interacting { userScrolling = true }
            if phase == .idle, userScrolling {
                userScrolling = false
                if acceptsArrows, let index = scroll.viewID(type: Int.self) { session.pageScrolled(to: index) }
            }
        }
    }

    private struct FixedPagePlacement {
        let layout: ReaderEPUBLayout
        let index: Int
        let center: CGPoint

        var section: Int { layout.chapter.spineIndex }
    }

    private func fixedPage(_ layout: ReaderEPUBLayout, viewport: CGSize) -> some View {
        let spread = session.fixedSpread
        let canvas = spread?.geometry.canvas ?? layout.pages[session.pageIndex].size
        let placements: [FixedPagePlacement]
        if let spread {
            placements = spread.geometry.slots.compactMap { slot in
                spread.layouts[slot.section].map {
                    FixedPagePlacement(layout: $0, index: 0, center: CGPoint(x: slot.rect.midX, y: slot.rect.midY))
                }
            }
        } else {
            placements = [.init(layout: layout, index: session.pageIndex, center: CGPoint(x: canvas.width / 2, y: canvas.height / 2))]
        }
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
            ReaderEPUBFixedPageCurl(scene: fixedCurlScene(placements, canvas: canvas, viewport: viewport),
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
    private func fixedCurlScene(_ placements: [FixedPagePlacement], canvas: CGSize, viewport: CGSize)
        -> ReaderEPUBFixedPageCurl.Scene? {
        guard UIDevice.current.userInterfaceIdiom == .pad, acceptsArrows, session.curlsPages, viewport.width > 0, viewport.height > 0,
              canvas.width <= viewport.width + 0.5, canvas.height <= viewport.height + 0.5,
              let layout = session.layout else { return nil }
        let paper = UIColor(cgColor: ReaderEPUBTypography.background(layout.configuration.appearance.theme))
        let padding = max(0, (viewport.width - canvas.width) / 2)
        let pages = placements.map { placement in
            let isCurrent = placement.layout === layout
            let highlights = isCurrent ? session.highlights : session.highlights(in: placement.layout.chapter)
            return (placement, isCurrent ? session.selection : nil, highlights, isCurrent ? session.rubySearchMatch : nil)
        }
        return .init(sections: placements.map(\.section), viewport: viewport, paper: paper) { context in
            context.setFillColor(paper.cgColor)
            context.fill(CGRect(origin: CGPoint(x: padding, y: 0), size: canvas))
            for (placement, selection, highlights, rubyMatch) in pages {
                let size = placement.layout.pages[placement.index].size
                context.saveGState()
                context.translateBy(x: padding + placement.center.x - size.width / 2, y: placement.center.y - size.height / 2)
                placement.layout.draw(page: placement.index, in: context, selection: selection,
                                      highlights: highlights, rubyMatch: rubyMatch)
                context.restoreGState()
            }
        }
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
                origin = view.bounds.contains(point) ? point : nil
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
