#if os(macOS)
import AppKit
import SwiftUI

extension EnvironmentValues {
    @Entry var readerWindowWidth: CGFloat = 0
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

struct ReaderEbookImmersiveTitlebar<AppearanceMenu: View>: ViewModifier {
    let enabled: Bool
    let title: String
    let paper: Color
    let ink: Color
    let showsOnlyBookmark: Bool
    let isReady: Bool
    let hasBookmarksPanel: Bool
    @Binding var section: ReaderSidebarSection?
    @Binding var showingAppearance: Bool
    let search: () -> Void
    @ViewBuilder let appearanceMenu: () -> AppearanceMenu
    @Environment(\.readerBookToolbar) private var bookToolbar
    @Environment(\.appearsActive) private var windowAppearsActive
    @State private var hovering = false

    private var showsControls: Bool { windowAppearsActive && (hovering || showingAppearance) }

    func body(content: Content) -> some View {
        content
            .toolbar {
                if enabled {
                    if !showsOnlyBookmark {
                        ToolbarItem(placement: .navigation) {
                            buttonGroup(count: hasBookmarksPanel ? 3 : 2) {
                                navigationButton(.contents)
                                if hasBookmarksPanel { navigationButton(.bookmarks) }
                                navigationButton(.annotations)
                            }
                        }
                        .withoutSharedBackground()
                    }
                    ToolbarItem(placement: .principal) {
                        Text(title)
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(ink.opacity(0.83))
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .accessibilityAddTraits(.isHeader)
                            .accessibilityIdentifier("ReaderImmersiveBookTitle")
                    }
                    .withoutSharedBackground()
                    ToolbarItem(placement: .primaryAction) {
                        trailingControls
                    }
                    .withoutSharedBackground()
                }
            }
            .background {
                if enabled {
                    ReaderTitlebarWindow(paper: NSColor(paper), showsWindowButtons: showsControls) { hovering = $0 }
                        .frame(width: 0, height: 0)
                        .accessibilityHidden(true)
                }
            }
            .onChange(of: enabled) { _, active in
                if !active { hovering = false }
            }
            .onChange(of: windowAppearsActive) { _, active in
                if !active {
                    hovering = false
                    showingAppearance = false
                }
            }
    }

    @ViewBuilder
    private var trailingControls: some View {
        if showsOnlyBookmark {
            Color.clear.frame(width: 34, height: 34)
                .accessibilityHidden(true)
                .overlay {
                    if bookToolbar?.isBookmarked == true {
                        ReaderImmersiveBookmark()
                    }
                }
        } else {
            buttonGroup(count: 3) {
                button("Appearance", icon: "textformat.size") { showingAppearance.toggle() }
                    .disabled(!isReady)
                    .popover(isPresented: $showingAppearance, arrowEdge: .top, content: appearanceMenu)
                button("Search in Book", icon: "magnifyingglass", action: search)
                    .disabled(!isReady)
                button(bookToolbar?.isBookmarked == true ? "Remove Bookmark" : "Add Bookmark",
                       icon: bookToolbar?.bookmarkIcon ?? "bookmark",
                       color: bookToolbar?.isBookmarked == true ? .red : nil) { bookToolbar?.toggleBookmark() }
                    .disabled(bookToolbar?.canBookmark != true)
                    .accessibilityAddTraits(bookToolbar?.isBookmarked == true ? .isSelected : [])
            }
        }
    }

    private func buttonGroup<Buttons: View>(count: CGFloat, @ViewBuilder buttons: () -> Buttons) -> some View {
        ZStack {
            Color.clear
            if showsControls {
                HStack(spacing: 2, content: buttons)
                    .font(.system(size: 14, weight: .medium))
                    .padding(3)
                    .background(ink.opacity(0.07), in: .capsule)
            }
        }
        .frame(width: count * 32 + 4, height: 34)
        .buttonStyle(.plain)
    }

    private func navigationButton(_ target: ReaderSidebarSection) -> some View {
        button(LocalizedStringResource(stringLiteral: target.title), icon: target.icon) {
            section = section == target ? nil : target
        }
        .disabled(!isReady)
        .accessibilityAddTraits(section == target ? .isSelected : [])
    }

    private func button(_ title: LocalizedStringResource, icon: String, color: Color? = nil,
                        action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(title, systemImage: icon)
                .labelStyle(.iconOnly)
                .frame(width: 30, height: 28)
                .contentShape(Rectangle())
        }
        .foregroundStyle(color ?? ink)
        .help(Text(title))
    }
}

private extension ToolbarContent {
    @ToolbarContentBuilder
    func withoutSharedBackground() -> some ToolbarContent {
        if #available(macOS 26, *) { sharedBackgroundVisibility(.hidden) }
        else { self }
    }
}

struct ReaderWindowTitleStyle: ViewModifier {
    let replacesTitle: Bool
    let transparent: Bool
    let retainsToolbarHeight: Bool

    func body(content: Content) -> some View {
        if #available(macOS 15, *) {
            content
                .toolbar(removing: replacesTitle ? .title : nil)
                .toolbarBackgroundVisibility(transparent ? .hidden : .automatic, for: .windowToolbar)
                .toolbar {
                    if retainsToolbarHeight {
                        ToolbarItem(placement: .principal) {
                            ReaderWindowToolbarStrip {
                                Color.clear.frame(width: 1, height: 1)
                            }
                            .allowsHitTesting(false)
                            .accessibilityHidden(true)
                        }
                        .withoutSharedBackground()
                    }
                }
        } else {
            content
        }
    }
}

private struct ReaderTitlebarWindow: NSViewRepresentable {
    let paper: NSColor
    let showsWindowButtons: Bool
    let onHover: (Bool) -> Void

    func makeNSView(context: Context) -> Surface { Surface() }

    func updateNSView(_ view: Surface, context: Context) {
        view.update(paper: paper, showsWindowButtons: showsWindowButtons, onHover: onHover)
    }

    static func dismantleNSView(_ view: Surface, coordinator: ()) {
        view.disconnect()
    }

    final class Surface: NSView {
        private static let attachedSurfaces = NSMapTable<NSWindow, Surface>(keyOptions: .weakMemory,
                                                                         valueOptions: .weakMemory)

        private struct Appearance {
            let background: NSColor
            let transparentTitlebar: Bool
            let separator: NSTitlebarSeparatorStyle
        }

        private weak var hostWindow: NSWindow?
        private var original: Appearance?
        private var hoverTimer: Timer?
        private var paper: NSColor?
        private var onHover: ((Bool) -> Void)?
        private var hovering = false
        private var showsWindowButtons = false
        private var originalWindowButtons: [NSWindow.ButtonType: Bool] = [:]
        private let windowButtonTypes: [NSWindow.ButtonType] = [.closeButton, .miniaturizeButton, .zoomButton]

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard hostWindow !== window else { return }
            disconnect()
            guard let window else { return }
            Self.attachedSurfaces.object(forKey: window)?.disconnect()
            Self.attachedSurfaces.setObject(self, forKey: window)
            hostWindow = window
            original = Appearance(background: window.backgroundColor, transparentTitlebar: window.titlebarAppearsTransparent,
                                  separator: window.titlebarSeparatorStyle)
            window.titlebarAppearsTransparent = true
            window.titlebarSeparatorStyle = .none
            if let paper { window.backgroundColor = paper }
            updateWindowButtons()
            for name in [NSWindow.didBecomeKeyNotification, NSWindow.didResignKeyNotification] {
                NotificationCenter.default.addObserver(self, selector: #selector(windowFocusChanged(_:)), name: name, object: window)
            }
            trackHoverWhileFocused()
        }

        func update(paper: NSColor, showsWindowButtons: Bool, onHover: @escaping (Bool) -> Void) {
            self.onHover = onHover
            self.showsWindowButtons = showsWindowButtons
            updateWindowButtons()
            if self.paper != paper {
                self.paper = paper
                hostWindow?.backgroundColor = paper
            }
            measureHover()
        }

        private func updateWindowButtons() {
            guard let window = hostWindow, !window.styleMask.contains(.fullScreen) else { return }
            for type in windowButtonTypes {
                guard let button = window.standardWindowButton(type) else { continue }
                let wasHidden = originalWindowButtons[type] ?? button.isHidden
                originalWindowButtons[type] = wasHidden
                button.isHidden = wasHidden || !showsWindowButtons || !window.isKeyWindow
            }
        }

        @objc private func windowFocusChanged(_ notification: Notification) {
            trackHoverWhileFocused()
        }

        private func trackHoverWhileFocused() {
            hoverTimer?.invalidate()
            hoverTimer = nil
            measureHover()
            guard hostWindow?.isKeyWindow == true else { return }
            let timer = Timer(timeInterval: 1 / 30, target: self, selector: #selector(updateHover(_:)),
                              userInfo: nil, repeats: true)
            RunLoop.main.add(timer, forMode: .common)
            hoverTimer = timer
        }

        @objc private func updateHover(_ timer: Timer) { measureHover() }

        private func measureHover() {
            guard let window = hostWindow else { return }
            let bounds = window.convertFromScreen(window.frame)
            var lower = window.contentLayoutRect.maxY
            if let button = window.standardWindowButton(.closeButton) {
                let center = button.convert(NSPoint(x: button.bounds.midX, y: button.bounds.midY), to: nil)
                let titlebarBottom = 2 * center.y - bounds.maxY
                if (bounds.midY..<bounds.maxY).contains(titlebarBottom) {
                    lower = min(lower, titlebarBottom)
                }
            }
            let point = window.mouseLocationOutsideOfEventStream
            let inside = window.isKeyWindow && bounds.contains(point) && point.y >= lower
            guard inside != hovering else { return }
            hovering = inside
            Task { [weak self] in
                guard let self, hostWindow != nil, hovering == inside else { return }
                onHover?(inside)
            }
        }

        func disconnect() {
            hoverTimer?.invalidate()
            hoverTimer = nil
            NotificationCenter.default.removeObserver(self)
            if let window = hostWindow, let original {
                Self.attachedSurfaces.removeObject(forKey: window)
                window.backgroundColor = original.background
                window.titlebarAppearsTransparent = original.transparentTitlebar
                window.titlebarSeparatorStyle = original.separator
                for (type, wasHidden) in originalWindowButtons {
                    window.standardWindowButton(type)?.isHidden = wasHidden
                }
            }
            originalWindowButtons.removeAll()
            hostWindow = nil
            original = nil
            hovering = false
        }
    }
}
#endif
