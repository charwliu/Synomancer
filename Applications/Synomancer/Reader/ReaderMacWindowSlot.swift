#if os(macOS)
import AppKit
import SwiftUI

/// Window dismissal and Quit must leave all panes mounted until the
/// revision-checked tab action has saved or explicitly discarded the edits.
struct ReaderPDFWindowProtection: ViewModifier {
    enum State { case clean, modified, busy }
    let state: State
    let review: () -> Void

    func body(content: Content) -> some View {
        content.dismissalConfirmationDialog("Review PDF Before Closing", shouldPresent: state != .clean) {
            // Every non-cancel action authorizes immediate dismissal, even
            // if its asynchronous save later fails.
            Button("Review PDF", role: .cancel, action: review)
        } message: {
            if state == .modified {
                Text("Save the PDF or close its tab to discard changes before closing this window.")
            } else {
                Text("Finish the current PDF operation before closing.")
            }
        }
    }
}

/// Resolve the host after SwiftUI has installed this branch of the scene.
struct ReaderMacWindowAttachment: NSViewRepresentable {
    var preparing = false
    let attached: (NSWindow) -> Void

    func makeNSView(context: Context) -> Attachment {
        let view = Attachment()
        view.preparing = preparing
        view.attached = attached
        return view
    }

    func updateNSView(_ view: Attachment, context: Context) {
        view.preparing = preparing
        view.attached = attached
    }

    final class Attachment: NSView {
        var preparing = false
        var attached: ((NSWindow) -> Void)?

        override func viewWillMove(toWindow newWindow: NSWindow?) {
            // SwiftUI can order the placeholder on the active display before
            // the asynchronous admission callback. Hide it synchronously.
            if preparing, let newWindow {
                newWindow.alphaValue = 0
                newWindow.ignoresMouseEvents = true
            }
            super.viewWillMove(toWindow: newWindow)
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard let window else { return }
            Task { @MainActor [weak self, weak window] in
                guard let self, let window, self.window === window else { return }
                self.attached?(window)
            }
        }
    }
}

/// One slot per reading destination. Only the attached owner may mount the
/// reader and drain its queue. Closing by scene value could close both copies.
@MainActor
final class ReaderMacWindowSlot: NSObject {
    private(set) weak var owner: NSWindow?
    private var opening: ContinuousClock.Instant?
    private var didClose: (() -> Void)?

    private var frameKey: String?
    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        super.init()
    }

    // WindowPlacementContext does not expose the WindowGroup value. Scope
    // the geometry to this openWindow call, including nested opens.
    private static var openingFrame: CGRect?
    // SwiftUI can finish mounting multiple requested windows out of order.
    private static weak var pendingFront: ReaderMacWindowSlot?

    static func defaultFrame(builtIn: CGSize?, available: CGRect) -> CGRect {
        let desired = builtIn ?? available.size
        let width = min(desired.width, available.width)
        let height = min(desired.height, available.height)
        return CGRect(x: available.minX + floor((available.width - width) / 2),
                      y: available.minY + floor((available.height - height) / 2),
                      width: width, height: height)
    }

    static var builtInScreen: NSScreen? {
        NSScreen.screens.first { screen in
            guard let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else { return false }
            return CGDisplayIsBuiltin(number.uint32Value) != 0
        }
    }

    static func epubWindowFitsHalfBuiltInScreen(windowWidth: CGFloat, availableWidth: CGFloat?) -> Bool {
        guard let availableWidth, availableWidth.isFinite, availableWidth > 0,
              windowWidth.isFinite, windowWidth > 0 else { return false }
        return windowWidth <= availableWidth / 2
    }

    static func epubAutomaticUsesSinglePage(viewportWidth: CGFloat, fitsHalfBuiltInScreen: Bool) -> Bool {
        fitsHalfBuiltInScreen || viewportWidth < 880
    }

    static func initialPlacement(displayHeight: CGFloat) -> WindowPlacement {
        let frame: CGRect
        if let openingFrame {
            frame = openingFrame
        } else {
            let screens = NSScreen.screens
            guard let active = NSScreen.main ?? screens.first else { return WindowPlacement() }
            frame = defaultFrame(builtIn: builtInScreen?.visibleFrame.size, available: active.visibleFrame)
        }
        // SwiftUI uses a top-left origin. AppKit stores the lower-left corner.
        return WindowPlacement(CGPoint(x: frame.minX, y: displayHeight - frame.maxY), size: frame.size)
    }

    private func savedFrame(_ key: String, fallback: CGRect?) -> CGRect? {
        guard let saved = defaults.string(forKey: key) else { return nil }
        return Self.restoredFrame(NSRectFromString(saved), screens: NSScreen.screens.map(\.visibleFrame),
                                  fallback: fallback)
    }

    func reveal(key: String? = nil, create: () -> Void) {
        Self.pendingFront = self
        if let owner {
            if frameKey != nil { Self.pendingFront = nil }
            if owner.isMiniaturized { owner.deminiaturize(nil) }
            owner.makeKeyAndOrderFront(nil)
            return
        }
        // openWindow has no failure callback. Allow a later explicit retry
        // if macOS never attached a window. Admission is still exclusive.
        let now = ContinuousClock.now
        if let opening, now - opening < .seconds(5) { return }
        opening = now
        let previous = Self.openingFrame
        Self.openingFrame = key.flatMap { savedFrame($0, fallback: NSScreen.main?.visibleFrame) }
        defer { Self.openingFrame = previous }
        create()
    }

    func claim(_ window: NSWindow, onClose: @escaping () -> Void) -> Bool {
        if let owner { return owner === window }
        opening = nil
        owner = window
        didClose = onClose
        NotificationCenter.default.addObserver(self, selector: #selector(closing(_:)),
                                               name: NSWindow.willCloseNotification, object: window)
        return true
    }

    // Observe the owner, not the lifetime of the SwiftUI attachment. A
    // rejected duplicate or a loading window must never write a frame.
    func readerMounted(in window: NSWindow, key: String) {
        guard owner === window, frameKey == nil else { return }
        frameKey = key
        window.contentView?.layoutSubtreeIfNeeded()
        // Only correct a deferred scene creation or a changed screen layout.
        if !window.styleMask.contains(.fullScreen), !window.isMiniaturized,
           let frame = savedFrame(key, fallback: window.screen?.visibleFrame ?? NSScreen.main?.visibleFrame),
           window.frame != frame {
            window.setFrame(frame, display: false, animate: false)
        }
        // Finish the target display's layout before exposing the first frame.
        window.contentView?.layoutSubtreeIfNeeded()
        window.displayIfNeeded()
        window.ignoresMouseEvents = false
        window.alphaValue = 1
        // Finder delivers the URL to the library scene, which can become key
        // while this window still hosts its invisible placeholder.
        if Self.pendingFront === self {
            Self.pendingFront = nil
            if !window.isMiniaturized { window.makeKeyAndOrderFront(nil) }
        }
        let center = NotificationCenter.default
        for name in [NSWindow.willEnterFullScreenNotification, NSWindow.willMiniaturizeNotification,
                     NSWindow.didEndLiveResizeNotification] {
            center.addObserver(self, selector: #selector(saveFrame(_:)), name: name, object: window)
        }
        center.addObserver(self, selector: #selector(saveFrame(_:)), name: NSApplication.willTerminateNotification, object: nil)
    }

    @objc private func saveFrame(_ event: Notification) {
        guard let frameKey, let owner, !owner.isMiniaturized,
              event.name == NSWindow.willEnterFullScreenNotification || !owner.styleMask.contains(.fullScreen) else { return }
        defaults.set(NSStringFromRect(owner.frame), forKey: frameKey)
    }

    // Keep global coordinates so a second display remains the destination.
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

    @objc private func closing(_ notification: Notification) {
        guard let window = notification.object as? NSWindow, owner === window else { return }
        saveFrame(notification)
        NotificationCenter.default.removeObserver(self)
        frameKey = nil
        if Self.pendingFront === self { Self.pendingFront = nil }
        owner = nil
        let action = didClose
        didClose = nil
        action?()
    }

    static func shouldCloseEmpty(snapshotReady: Bool, hasBooks: Bool, pending: Bool,
                                 openingFile: Bool, handoff: Bool, showingError: Bool) -> Bool {
        snapshotReady && !hasBooks && !pending && !openingFile && !handoff && !showingError
    }
}
#endif
