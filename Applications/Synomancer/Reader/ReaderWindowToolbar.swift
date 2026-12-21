#if os(macOS)
import AppKit
import SwiftUI

extension EnvironmentValues {
    @Entry var readerPDFToolbarVisible = true
    @Entry var readerWindowIsFullScreen = false
    @Entry var readerWindowWidth: CGFloat = 0
    @Entry var readerWindowTitlebarHeight: CGFloat = 0
    @Entry var readerUsesNativeEbookTitlebar = false
}

struct ReaderPDFToolbarHeld: PreferenceKey {
    static let defaultValue = false

    static func reduce(value: inout Bool, nextValue: () -> Bool) {
        value = nextValue() || value
    }
}

struct ReaderPDFWindowAppearance: ViewModifier {
    let active: Bool
    @AppStorage("reader.pdf.pinsToolbar") private var pinned = true
    @AppStorage("reader.pdf.theme") private var theme = "system"
    @State private var hovering = false
    @State private var held = false

    private var colorScheme: ColorScheme? {
        guard active else { return nil }
        switch theme {
        case "dark": return .dark
        case "light": return .light
        default: return nil
        }
    }

    func body(content: Content) -> some View {
        content
            .preferredColorScheme(colorScheme)
            .environment(\.readerPDFToolbarVisible, !active || pinned || hovering || held)
            .onPreferenceChange(ReaderPDFToolbarHeld.self) { held = $0 }
            .onContinuousHover { phase in
                guard active && !pinned else { return }
                if case .active(let point) = phase {
                    hovering = point.y <= (hovering || held ? ReaderPresentation.toolbarHeight + 12 : 8)
                } else {
                    hovering = false
                }
            }
            .onChange(of: pinned) { hovering = false }
            .onChange(of: active) { hovering = false }
    }
}

struct ReaderEbookToolbarTheme: PreferenceKey {
    static var defaultValue: ReaderWebAppearance.Theme? { nil }

    static func reduce(value: inout ReaderWebAppearance.Theme?, nextValue: () -> ReaderWebAppearance.Theme?) {
        if let theme = nextValue() { value = theme }
    }
}

extension View {
    func readerTitlebarControls() -> some View {
        background { ReaderTitlebarControlRegion().accessibilityHidden(true) }
    }
}

private struct ReaderTitlebarControlRegion: NSViewRepresentable {
    func makeNSView(context: Context) -> Region { Region() }
    func updateNSView(_ view: Region, context: Context) {}

    final class Region: NSView {
        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        static func find(in view: NSView) -> [Region] {
            if let region = view as? Region { return region.isHiddenOrHasHiddenAncestor ? [] : [region] }
            return view.subviews.flatMap { find(in: $0) }
        }
    }
}

struct ReaderWindowReadingChrome<Tabs: View>: ViewModifier {
    @Binding var windowWidth: CGFloat
    let immersive: Bool
    let isEPUB: Bool
    let showsWorkspaceTitle: Bool
    let showsTabs: Bool
    var revealControls: (() -> Void)? = nil
    @ViewBuilder let tabs: () -> Tabs
    @State private var titlebarHeight: CGFloat = 0
    @State private var isFullScreen = false
    @State private var ebookTheme: ReaderWebAppearance.Theme?

    // The native title bar inherits the window appearance even with a custom toolbar background.
    private var epubColorScheme: ColorScheme? {
        guard isEPUB else { return nil }
        return !isFullScreen && ebookTheme == .dark ? .dark : .light
    }

    private var toolbarBackground: AnyShapeStyle {
        if let ebookTheme { return AnyShapeStyle(Color(cgColor: ReaderEPUBTypography.background(ebookTheme))) }
        return AnyShapeStyle(.background)
    }

    func body(content: Content) -> some View {
        content
            .environment(\.readerWindowIsFullScreen, isFullScreen)
            .environment(\.readerWindowWidth, windowWidth)
            .environment(\.readerWindowTitlebarHeight, titlebarHeight)
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { windowWidth = $0 }
            .background {
                ReaderWindowButtons(hidden: immersive, compactTitlebar: showsTabs,
                                    supportsTitlebarMouseActions: !immersive,
                                    titlebarChanged: { height, fullScreen in
                                        titlebarHeight = height
                                        isFullScreen = fullScreen
                                    }, revealControls: revealControls)
                    .frame(width: 0, height: 0)
                    .accessibilityHidden(true)
            }
            .toolbar(removing: showsWorkspaceTitle ? nil : .title)
            .onPreferenceChange(ReaderEbookToolbarTheme.self) { ebookTheme = $0 }
            .toolbarBackground(toolbarBackground, for: .windowToolbar)
            .toolbarColorScheme(ebookTheme.map { $0 == .dark ? .dark : .light }, for: .windowToolbar)
            .toolbarBackgroundVisibility(immersive && ebookTheme == nil ? .hidden : .visible, for: .windowToolbar)
            .toolbar { readingToolbar }
            .preferredColorScheme(epubColorScheme)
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

/// Store global coordinates because native frame autosave can move a restored
/// window to the active display even when its original display is still present.
struct ReaderWindowFrame: NSViewRepresentable {
    let id: String

    func makeNSView(context: Context) -> Attachment {
        let view = Attachment()
        view.key = ReaderWindow.frameKey(for: id)
        return view
    }

    func updateNSView(_ view: Attachment, context: Context) {}

    final class Attachment: NSView {
        var key = ""

        private let events = [NSWindow.willCloseNotification, NSWindow.willEnterFullScreenNotification,
                              NSWindow.willMiniaturizeNotification, NSWindow.didEndLiveResizeNotification]

        override func viewWillMove(toWindow newWindow: NSWindow?) {
            if let window {
                let center = NotificationCenter.default
                for name in events { center.removeObserver(self, name: name, object: window) }
                center.removeObserver(self, name: NSApplication.willTerminateNotification, object: nil)
            }
            super.viewWillMove(toWindow: newWindow)
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard let window else { return }
            if let saved = UserDefaults.standard.string(forKey: key),
               let frame = Self.restoredFrame(NSRectFromString(saved), screens: NSScreen.screens.map(\.visibleFrame),
                                              fallback: window.screen?.visibleFrame ?? NSScreen.main?.visibleFrame) {
                window.setFrame(frame, display: false)
            }
            let center = NotificationCenter.default
            for name in events {
                center.addObserver(self, selector: #selector(save), name: name, object: window)
            }
            center.addObserver(self, selector: #selector(save), name: NSApplication.willTerminateNotification, object: nil)
        }

        @objc private func save(_ notification: Notification) {
            guard let window, !window.isMiniaturized,
                  notification.name == NSWindow.willEnterFullScreenNotification || !window.styleMask.contains(.fullScreen) else { return }
            UserDefaults.standard.set(NSStringFromRect(window.frame), forKey: key)
        }

        static func restoredFrame(_ frame: CGRect, screens: [CGRect], fallback: CGRect?) -> CGRect? {
            guard !frame.isEmpty, frame.minX.isFinite, frame.minY.isFinite,
                  frame.width.isFinite, frame.height.isFinite else { return nil }
            let center = CGPoint(x: frame.midX, y: frame.midY)
            guard let screen = screens.first(where: { $0.contains(center) }) ?? fallback else { return nil }
            let width = min(frame.width, screen.width)
            let height = min(frame.height, screen.height)
            return CGRect(x: min(max(frame.minX, screen.minX), screen.maxX - width),
                          y: min(max(frame.minY, screen.minY), screen.maxY - height),
                          width: width, height: height)
        }
    }
}

struct ReaderWindowButtons: NSViewRepresentable {
    let hidden: Bool
    let compactTitlebar: Bool
    var supportsTitlebarMouseActions = false
    var titlebarChanged: ((CGFloat, Bool) -> Void)?
    var revealControls: (() -> Void)?

    func makeNSView(context: Context) -> Attachment { Attachment() }

    func updateNSView(_ view: Attachment, context: Context) {
        view.configureToolbar(compact: compactTitlebar)
        view.setButtonsHidden(hidden)
        view.setTitlebarMouseActions(supportsTitlebarMouseActions)
        view.setImmersionReveal(hidden ? revealControls : nil)
        view.titlebarChanged = titlebarChanged
        view.updateTitlebar()
    }

    static func dismantleNSView(_ view: Attachment, coordinator: ()) {
        view.restoreToolbarStyle()
        view.titlebarChanged = nil
        view.setTitlebarMouseActions(false)
        view.setImmersionReveal(nil)
        view.setButtonsHidden(false)
    }

    final class Attachment: NSView {
        var titlebarChanged: ((CGFloat, Bool) -> Void)?
        private var contentLayoutObservation: NSKeyValueObservation?
        private var titlebarHeight: CGFloat?
        private var fullScreen = false
        private var compactTitlebar = false
        private var originalToolbarStyle: NSWindow.ToolbarStyle?
        private var hidesButtons = false
        private var originalVisibility: [NSWindow.ButtonType: Bool] = [:]
        private var enablesTitlebarMouseActions = false
        private var titlebarMouseMonitor: Any?
        private var immersionMonitor: Any?
        private var revealControls: (() -> Void)?
        private var frameBeforeFill: CGRect?
        private var titlebarDragOrigin: (mouse: CGPoint, window: CGPoint)?

        override func viewWillMove(toWindow newWindow: NSWindow?) {
            if window !== newWindow {
                if let window {
                    for name in [NSWindow.didEnterFullScreenNotification, NSWindow.didExitFullScreenNotification] {
                        NotificationCenter.default.removeObserver(self, name: name, object: window)
                    }
                }
                contentLayoutObservation = nil
                restoreToolbarStyle()
                titlebarHeight = nil
                removeTitlebarMouseMonitor()
                removeImmersionMonitor()
                restoreButtons()
                frameBeforeFill = nil
            }
            super.viewWillMove(toWindow: newWindow)
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            configureToolbar(compact: compactTitlebar)
            setButtonsHidden(hidesButtons)
            setTitlebarMouseActions(enablesTitlebarMouseActions)
            setImmersionReveal(revealControls)
            if let window, titlebarChanged != nil {
                for name in [NSWindow.didEnterFullScreenNotification, NSWindow.didExitFullScreenNotification] {
                    NotificationCenter.default.addObserver(self, selector: #selector(fullScreenChanged(_:)),
                                                           name: name, object: window)
                }
            }
            contentLayoutObservation = window?.observe(\.contentLayoutRect) { [weak self] _, _ in
                Task { @MainActor in self?.updateTitlebar() }
            }
            updateTitlebar()
        }

        func restoreToolbarStyle() {
            if let originalToolbarStyle { window?.toolbarStyle = originalToolbarStyle }
            originalToolbarStyle = nil
        }

        func configureToolbar(compact: Bool) {
            compactTitlebar = compact
            guard let window else { return }
            if compact {
                if originalToolbarStyle == nil { originalToolbarStyle = window.toolbarStyle }
                if window.toolbarStyle != .unifiedCompact { window.toolbarStyle = .unifiedCompact }
            } else {
                restoreToolbarStyle()
            }
            guard let toolbar = window.toolbar else { return }
            toolbar.allowsDisplayModeCustomization = false
            if toolbar.displayMode != .iconOnly { toolbar.displayMode = .iconOnly }
        }

        @objc private func fullScreenChanged(_ notification: Notification) {
            updateTitlebar()
        }

        func updateTitlebar() {
            guard let window, let content = window.contentView, titlebarChanged != nil else { return }
            let top = content.convert(content.bounds, to: nil).maxY
            let height = max(0, top - window.contentLayoutRect.maxY)
            let isFullScreen = window.styleMask.contains(.fullScreen)
            guard titlebarHeight != height || fullScreen != isFullScreen else { return }
            titlebarHeight = height
            fullScreen = isFullScreen
            Task { @MainActor [weak self] in
                guard let self, titlebarHeight == height, fullScreen == isFullScreen else { return }
                titlebarChanged?(height, isFullScreen)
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

        func setImmersionReveal(_ action: (() -> Void)?) {
            revealControls = action
            guard action != nil, window != nil else {
                removeImmersionMonitor()
                return
            }
            guard immersionMonitor == nil else { return }
            immersionMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .mouseMoved, .mouseEntered]) { [weak self] event in
                guard let self, let window, window.isKeyWindow else { return event }
                if event.window !== window {
                    if event.type != .keyDown, window.styleMask.contains(.fullScreen),
                       let toolbarWindow = window.standardWindowButton(.closeButton)?.window,
                       toolbarWindow === event.window {
                        revealControls?()
                    }
                    return event
                }
                // In full screen, let focused controls and the window's exit command handle Escape.
                if event.type == .keyDown, event.keyCode == 53, !window.styleMask.contains(.fullScreen),
                   event.modifierFlags.intersection([.command, .control, .option, .shift]).isEmpty {
                    revealControls?()
                    return nil
                }
                if event.type == .mouseMoved, let content = window.contentView {
                    let top = content.convert(content.bounds, to: nil).maxY
                    // Leave an activation strip even when the toolbar is hidden beyond the safe area.
                    if event.locationInWindow.y >= min(window.contentLayoutRect.maxY, top) - 12,
                       event.locationInWindow.y < top {
                        revealControls?()
                    }
                }
                return event
            }
        }

        private func removeImmersionMonitor() {
            if let immersionMonitor { NSEvent.removeMonitor(immersionMonitor) }
            immersionMonitor = nil
        }

        func setTitlebarMouseActions(_ enabled: Bool) {
            enablesTitlebarMouseActions = enabled
            guard enabled, window != nil else {
                removeTitlebarMouseMonitor()
                return
            }
            guard titlebarMouseMonitor == nil else { return }
            titlebarMouseMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .leftMouseDragged, .leftMouseUp]) { [weak self] event in
                guard let self else { return event }
                return handleTitlebarMouse(event)
            }
        }

        private func handleTitlebarMouse(_ event: NSEvent) -> NSEvent? {
            guard let window, event.window === window else { return event }
            switch event.type {
            case .leftMouseDown:
                titlebarDragOrigin = nil
                guard window.isMovable, !window.styleMask.contains(.fullScreen),
                      event.modifierFlags.intersection([.command, .control, .option, .shift]).isEmpty,
                      isBlankTitlebar(at: event.locationInWindow, in: window) else { return event }
                if event.clickCount == 2 {
                    fillOrRestore(window)
                } else if event.clickCount == 1 {
                    titlebarDragOrigin = (window.convertPoint(toScreen: event.locationInWindow), window.frame.origin)
                }
                return nil
            case .leftMouseDragged:
                guard let origin = titlebarDragOrigin else { return event }
                let mouse = window.convertPoint(toScreen: event.locationInWindow)
                let position = CGPoint(x: origin.window.x + mouse.x - origin.mouse.x,
                                       y: origin.window.y + mouse.y - origin.mouse.y)
                window.setFrameOrigin(position)
                return nil
            case .leftMouseUp:
                guard titlebarDragOrigin != nil else { return event }
                titlebarDragOrigin = nil
                return nil
            default:
                return event
            }
        }

        private func removeTitlebarMouseMonitor() {
            if let titlebarMouseMonitor { NSEvent.removeMonitor(titlebarMouseMonitor) }
            titlebarMouseMonitor = nil
            titlebarDragOrigin = nil
        }

        private func isBlankTitlebar(at point: CGPoint, in window: NSWindow) -> Bool {
            // Standalone PDFs can have a native title bar without an NSToolbar.
            // Its title sits above the content view unless full-size content is enabled.
            guard window.styleMask.contains(.titled), let content = window.contentView,
                  point.y >= window.contentLayoutRect.maxY, point.y < window.frame.height else { return false }

            let buttons: [NSWindow.ButtonType] = [.closeButton, .miniaturizeButton, .zoomButton]
            let systemButtons = buttons.compactMap { window.standardWindowButton($0) }
            if systemButtons.contains(where: { $0.convert($0.bounds, to: nil).contains(point) }) { return false }

            if content.superview?.hitTest(point) is NSControl { return false }
            let hitRole = (window.accessibilityHitTest(window.convertPoint(toScreen: point)) as? any NSAccessibilityProtocol)?.accessibilityRole()
            if hitRole == .popUpButton || hitRole == .menuButton { return false }

            guard let toolbar = window.toolbar, toolbar.isVisible else { return true }
            return !(toolbar.visibleItems ?? []).contains { item in
                guard let view = item.view, view.convert(view.bounds, to: nil).contains(point) else { return false }
                // The SwiftUI tab host can extend past the controls into the empty title bar.
                let regions = ReaderTitlebarControlRegion.Region.find(in: view)
                return regions.isEmpty || regions.contains { $0.convert($0.bounds, to: nil).contains(point) }
            }
        }

        private func fillOrRestore(_ window: NSWindow) {
            guard window.styleMask.contains(.resizable), let screen = window.screen else { return }
            let filledFrame = screen.visibleFrame
            if window.frame.equalTo(filledFrame), let previous = frameBeforeFill {
                frameBeforeFill = nil
                window.setFrame(previous, display: true, animate: true)
            } else if !window.frame.equalTo(filledFrame) {
                frameBeforeFill = window.frame
                window.setFrame(filledFrame, display: true, animate: true)
            }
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
