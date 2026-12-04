import SwiftUI

struct ReaderEPUBReadingSurface: View {
    let session: ReaderEPUBSession
    let acceptsArrows: Bool
    let pageMode: Bool
    @State private var scroll = ScrollPosition(idType: Int.self)
    @State private var pan = ScrollPosition()
    @State private var visibleCenter = CGPoint.zero
    @State private var userScrolling = false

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
        #if os(macOS)
        .background {
            ReaderTrackpadPageInput(enabled: acceptsArrows && pageMode && !session.fixed,
                                    canTurn: { session.selectedLocation == nil }, turn: session.turnWithArrow)
        }
        #endif
    }

    private func page(_ layout: ReaderEPUBLayout, index: Int) -> ReaderEPUBPageView {
        var page = ReaderEPUBPageView(layout: layout, index: index)
        page.selection = session.selection
        page.highlights = session.highlights
        page.onTextHit = { session.tap($0, onPage: $1) }
        page.onGraphicalLink = { session.tapLink($0) }
        page.onImageHit = { session.tapImage(at: $0) }
        page.onBlankHit = { session.tapBlank() }
        page.onSelection = { session.select($0) }
        if pageMode, !session.fixed {
            if acceptsArrows { page.onSwipe = { session.turnWithArrow($0) } }
            if session.curlsPages { page.curlRight = session.pageTurnRight }
        }
        return page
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
        ScrollView([.horizontal, .vertical]) {
            page(layout, index: session.pageIndex)
                .frame(minWidth: viewport.width, minHeight: viewport.height)
        }
        .scrollPosition($pan)
        .onChange(of: session.presentation, initial: true) { _, _ in
            let point = session.fixedPagePoint ?? ReaderPagePoint(x: 0.5, y: 0.5)
            if let offset = layout.imagePanOffset(for: point, onPage: session.pageIndex, viewport: viewport) {
                pan.scrollTo(point: offset)
            }
        }
        .onScrollGeometryChange(for: CGPoint.self) { geometry in
            CGPoint(x: geometry.visibleRect.midX, y: geometry.visibleRect.midY)
        } action: { _, center in visibleCenter = center }
        .onScrollPhaseChange { old, phase in
            if phase == .idle, old == .interacting || old == .decelerating, acceptsArrows {
                session.imagePanned(to: visibleCenter)
            }
        }
    }
}
