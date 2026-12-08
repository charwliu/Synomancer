#if os(macOS)
import AppKit
import SwiftUI

extension EnvironmentValues {
    @Entry var readerWindowWidth: CGFloat = 0
    @Entry var readerWindowTitlebarHeight: CGFloat = 0
}

struct ReaderWindowReadingChrome<Tabs: View>: ViewModifier {
    @Binding var windowWidth: CGFloat
    let immersive: Bool
    let showsWorkspaceTitle: Bool
    let isPDFReader: Bool
    let showsTabs: Bool
    @ViewBuilder let tabs: () -> Tabs
    @State private var titlebarHeight: CGFloat = 0

    private var hidesPDFToolbar: Bool { immersive && isPDFReader }

    func body(content: Content) -> some View {
        content
            .environment(\.readerWindowWidth, windowWidth)
            .environment(\.readerWindowTitlebarHeight, titlebarHeight)
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { windowWidth = $0 }
            .background {
                ReaderWindowButtons(hidden: immersive,
                                    titlebarHeightChanged: { titlebarHeight = $0 })
                    .frame(width: 0, height: 0)
                    .accessibilityHidden(true)
            }
            .toolbar(removing: showsWorkspaceTitle ? nil : .title)
            .toolbarBackground(.background, for: .windowToolbar)
            .toolbarBackgroundVisibility(immersive ? .hidden : .visible, for: .windowToolbar)
            .toolbarVisibility(hidesPDFToolbar ? .hidden : .automatic, for: .windowToolbar)
            .toolbar { readingToolbar }
    }

    @ToolbarContentBuilder
    private var readingToolbar: some ToolbarContent {
        if showsTabs {
            ToolbarItem(placement: .navigation) {
                // Keep the native toolbar's layout while its reading controls are hidden.
                tabs()
                    .frame(width: immersive ? 1 : nil, height: 32)
                    .clipped()
                    .opacity(immersive ? 0 : 1)
                    .disabled(immersive)
                    .allowsHitTesting(!immersive)
                    .accessibilityHidden(immersive)
            }
            .sharedBackgroundVisibility(.hidden)
        }
    }
}

struct ReaderWindowButtons: NSViewRepresentable {
    let hidden: Bool
    var titlebarHeightChanged: ((CGFloat) -> Void)?

    func makeNSView(context: Context) -> Attachment { Attachment() }

    func updateNSView(_ view: Attachment, context: Context) {
        view.setButtonsHidden(hidden)
        view.titlebarHeightChanged = titlebarHeightChanged
        view.updateTitlebarHeight()
    }

    static func dismantleNSView(_ view: Attachment, coordinator: ()) {
        view.titlebarHeightChanged = nil
        view.setButtonsHidden(false)
    }

    final class Attachment: NSView {
        var titlebarHeightChanged: ((CGFloat) -> Void)?
        private var contentLayoutObservation: NSKeyValueObservation?
        private var titlebarHeight: CGFloat?
        private var hidesButtons = false
        private var originalVisibility: [NSWindow.ButtonType: Bool] = [:]

        override func viewWillMove(toWindow newWindow: NSWindow?) {
            if window !== newWindow {
                contentLayoutObservation = nil
                titlebarHeight = nil
                restoreButtons()
            }
            super.viewWillMove(toWindow: newWindow)
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            setButtonsHidden(hidesButtons)
            contentLayoutObservation = window?.observe(\.contentLayoutRect) { [weak self] _, _ in
                Task { @MainActor in self?.updateTitlebarHeight() }
            }
            updateTitlebarHeight()
        }

        func updateTitlebarHeight() {
            guard let window, let content = window.contentView, titlebarHeightChanged != nil else { return }
            let top = content.convert(content.bounds, to: nil).maxY
            let height = max(0, top - window.contentLayoutRect.maxY)
            guard titlebarHeight != height else { return }
            titlebarHeight = height
            Task { @MainActor [weak self] in
                guard let self, titlebarHeight == height else { return }
                titlebarHeightChanged?(height)
            }
        }

        func setButtonsHidden(_ hidden: Bool) {
            hidesButtons = hidden
            guard hidden else {
                restoreButtons()
                return
            }
            for type in [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton] {
                guard let button = window?.standardWindowButton(type) else { continue }
                if originalVisibility[type] == nil { originalVisibility[type] = button.isHidden }
                button.isHidden = true
            }
        }

        private func restoreButtons() {
            for (type, hidden) in originalVisibility {
                window?.standardWindowButton(type)?.isHidden = hidden
            }
            originalVisibility.removeAll()
        }
    }
}

struct ReaderWindowToolbarStrip<Tools: View>: View {
    @ViewBuilder let tools: () -> Tools
    @Environment(\.readerWindowWidth) private var width

    var body: some View {
        ViewThatFits(in: .horizontal) {
            tools().fixedSize(horizontal: true, vertical: false)
            ReaderScrollableWindowToolbar(tools: tools)
        }
        .frame(maxWidth: max(120, width - 194), minHeight: 34)
        .fixedSize(horizontal: true, vertical: false)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("ReaderWindowToolbar")
    }
}

private struct ReaderScrollableWindowToolbar<Tools: View>: View {
    let tools: () -> Tools
    @State private var position = ScrollPosition()
    @State private var viewport = Viewport()

    private struct Viewport: Equatable {
        var offset: CGFloat = 0
        var width: CGFloat = 0
        var contentWidth: CGFloat = 0

        var end: CGFloat { max(0, contentWidth - width) }
    }

    var body: some View {
        HStack(spacing: 4) {
            scrollButton("Show Previous Reader Tools", systemImage: "chevron.left", direction: -1)
            ScrollView(.horizontal) {
                tools().fixedSize(horizontal: true, vertical: false)
            }
            .scrollPosition($position)
            .scrollIndicators(.hidden)
            .scrollBounceBehavior(.basedOnSize)
            .onScrollGeometryChange(for: Viewport.self) { geometry in
                Viewport(offset: geometry.visibleRect.minX, width: geometry.containerSize.width,
                         contentWidth: geometry.contentSize.width)
            } action: { _, available in
                viewport = available
            }
            scrollButton("Show Next Reader Tools", systemImage: "chevron.right", direction: 1)
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    private func scrollButton(_ title: LocalizedStringResource, systemImage: String, direction: CGFloat) -> some View {
        let canScroll = direction < 0 ? viewport.offset > 1 : viewport.offset < viewport.end - 1
        let scroll = {
            let target = min(viewport.end, max(0, viewport.offset + direction * viewport.width * 0.8))
            position.scrollTo(x: target)
        }
        return Button(action: scroll) {
            Label(title, systemImage: systemImage)
                .labelStyle(.iconOnly)
                .frame(width: 24, height: 28)
                .contentShape(Rectangle())
        }
        .buttonStyle(.borderless)
        .focusable(canScroll)
        .onKeyPress(keys: [.space, .return], phases: .down) { _ in
            guard canScroll else { return .ignored }
            scroll()
            return .handled
        }
        .disabled(!canScroll)
        .help(Text(title))
    }
}

#endif
