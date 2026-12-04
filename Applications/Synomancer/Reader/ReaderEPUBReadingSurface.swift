import SwiftUI

struct ReaderEPUBReadingSurface: View {
    let session: ReaderEPUBSession
    let acceptsArrows: Bool
    let pageMode: Bool
    @Environment(\.displayScale) private var displayScale
    @GestureState private var magnification: MagnifyGesture.Value?
    @State private var scroll = ScrollPosition(idType: Int.self)
    @State private var pan = ScrollPosition()
    @State private var fixedVisible = CGRect.zero
    @State private var userScrolling = false
    @State private var expandedFormula: ReaderEPUBFormulaDetail?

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
        .onGeometryChange(for: CGSize.self) { $0.size } action: { session.setViewport($0) }
        .modifier(ReaderPageArrowKeys(enabled: acceptsArrows, turn: session.turnWithArrow))
        .sheet(item: $expandedFormula) { $0 }
        #if os(macOS)
        .background {
            ReaderTrackpadPageInput(enabled: acceptsArrows && (session.fixed ? fixedFitsHorizontally : pageMode),
                                    canTurn: { session.selectedLocation == nil && !currentTableScrolls }, turn: session.turnWithArrow)
        }
        #endif
    }

    private func page(_ layout: ReaderEPUBLayout, index: Int) -> ReaderEPUBPageView {
        var page = ReaderEPUBPageView(layout: layout, index: index)
        if layout === session.layout {
            page.selection = session.selection
            page.highlights = session.highlights
            if index == session.pageIndex { page.tableFocus = session.readingOffset }
        } else { page.highlights = session.highlights(in: layout.chapter) }
        page.onTextHit = { session.tap($0, on: layout, point: $1) }
        page.onGraphicalLink = { session.tapLink($0, on: layout, point: $1) }
        page.onImageHit = { session.tapImage(at: $0, on: layout) }
        page.onBlankHit = { session.tapBlank() }
        page.onOpenFormula = { formula in expandedFormula = ReaderEPUBFormulaDetail(layout: layout, formula: formula) }
        page.onSelection = { session.select($0, on: layout) }
        if acceptsArrows, session.fixed ? fixedFitsHorizontally : pageMode,
           layout.pages[index].table?.needsHorizontalScroll != true {
            page.onSwipe = { session.turnWithArrow($0) }
        }
        if pageMode, !session.fixed, layout.pages[index].table == nil, session.curlsPages { page.curlRight = session.pageTurnRight }
        return page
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

    private func fixedPage(_ layout: ReaderEPUBLayout, viewport: CGSize) -> some View {
        let spread = session.fixedSpread
        let canvas = spread?.geometry.canvas ?? layout.pages[session.pageIndex].size
        let axes: Axis.Set = canvas.width > viewport.width + 0.5 ? [.horizontal, .vertical] : .vertical
        return ScrollView(axes) {
            ZStack(alignment: .topLeading) {
                Color(cgColor: ReaderEPUBTypography.background(layout.configuration.appearance.theme))
                    .onTapGesture { session.tapBlank() }
                if let spread {
                    ForEach(spread.geometry.slots, id: \.section) { slot in
                        if let pageLayout = spread.layouts[slot.section] {
                            page(pageLayout, index: 0).position(x: slot.rect.midX, y: slot.rect.midY)
                        }
                    }
                    if let seam = spread.geometry.seam {
                        Color.clear.contentShape(Rectangle())
                            .frame(width: 1 / max(1, displayScale), height: canvas.height)
                            .position(x: seam, y: canvas.height / 2)
                            .onTapGesture { session.tapBlank() }
                            .accessibilityHidden(true)
                    }
                } else {
                    page(layout, index: session.pageIndex).position(x: canvas.width / 2, y: canvas.height / 2)
                }
            }
            .frame(width: canvas.width, height: canvas.height)
        }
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
