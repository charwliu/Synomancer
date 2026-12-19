import SwiftUI

struct ReaderNoteLinkHit {
    let match: ReaderNoteWikiLink.Match
    let source: Data
    let rect: CGRect

    func refersToSameLink(as other: Self) -> Bool { match == other.match && source == other.source }
}

#if os(macOS)
import AppKit

@MainActor
final class ReaderNoteLinkHover: NSObject {
    weak var view: NSView?
    var linkAt: (CGPoint) -> ReaderNoteLinkHit? = { _ in nil }
    var preview: (ReaderNoteLinkHit) -> ReaderNoteLinkPreviewPresentation? = { _ in nil }

    private var timer: Timer?
    private var eventMonitor: Any?
    private var hover: (hit: ReaderNoteLinkHit, began: ContinuousClock.Instant)?
    private var leftAt: ContinuousClock.Instant?
    private var shown: ReaderNoteLinkHit?
    private lazy var popover: NSPopover = {
        let popover = NSPopover()
        popover.behavior = .semitransient
        popover.contentSize = ReaderNoteLinkPreviewView.size
        return popover
    }()

    func observeWindow(_ window: NSWindow?) {
        stop()
        guard let window else { return }
        NotificationCenter.default.addObserver(self, selector: #selector(focusChanged(_:)), name: NSWindow.didBecomeKeyNotification, object: window)
        NotificationCenter.default.addObserver(self, selector: #selector(focusChanged(_:)), name: NSWindow.didResignKeyNotification, object: window)
        eventMonitor = NSEvent.addLocalMonitorForEvents(matching: .flagsChanged) { [weak self] event in
            self?.updateTimer()
            return event
        }
        updateTimer()
    }

    func invalidate() {
        hover = nil
        close()
    }

    private func stop() {
        timer?.invalidate()
        timer = nil
        if let eventMonitor { NSEvent.removeMonitor(eventMonitor) }
        eventMonitor = nil
        NotificationCenter.default.removeObserver(self)
        invalidate()
    }

    @objc private func focusChanged(_ notification: Notification) {
        Task { @MainActor [weak self] in self?.updateTimer() }
    }

    private func updateTimer() {
        pollPointer()
        let holdingCommand = NSEvent.modifierFlags.contains(.command) && view?.window?.isKeyWindow == true
        if timer == nil, holdingCommand || popover.isShown {
            let timer = Timer(timeInterval: 1 / 30, target: self, selector: #selector(timerFired(_:)),
                              userInfo: nil, repeats: true)
            self.timer = timer
            RunLoop.main.add(timer, forMode: .common)
        } else if !holdingCommand, !popover.isShown {
            timer?.invalidate()
            timer = nil
        }
    }

    @objc private func timerFired(_ timer: Timer) { pollPointer() }

    private func pollPointer() {
        guard let view, let window = view.window,
              window.isKeyWindow || popover.contentViewController?.view.window?.isKeyWindow == true else {
            invalidate()
            timer?.invalidate()
            timer = nil
            return
        }
        let now = ContinuousClock.now
        if popover.isShown, popover.contentViewController?.view.window?.frame.contains(NSEvent.mouseLocation) == true {
            leftAt = nil
            return
        }
        let point = view.convert(window.mouseLocationOutsideOfEventStream, from: nil)
        guard NSEvent.modifierFlags.contains(.command), view.visibleRect.contains(point), let hit = linkAt(point) else {
            hover = nil
            if popover.isShown {
                if let leftAt, leftAt.duration(to: now) > .milliseconds(180) { close() }
                else if leftAt == nil { leftAt = now }
            }
            if !popover.isShown, !NSEvent.modifierFlags.contains(.command) {
                timer?.invalidate()
                timer = nil
            }
            return
        }
        leftAt = nil
        if let shown, hit.refersToSameLink(as: shown), popover.isShown { return }
        guard let hover, hit.refersToSameLink(as: hover.hit) else {
            close()
            self.hover = (hit, now)
            return
        }
        guard hover.began.duration(to: now) > .milliseconds(250), let content = preview(hit) else { return }
        let hosted = ReaderNoteLinkPreviewView(preview: content.preview, close: { [weak self] in
            self?.invalidate()
        }, open: { [weak self] destination in
            self?.invalidate()
            content.open(destination)
        })
        popover.contentViewController = NSHostingController(rootView: hosted.appInterfaceLocale())
        popover.show(relativeTo: hit.rect, of: view, preferredEdge: .maxY)
        shown = hit
    }

    private func close() {
        shown = nil
        leftAt = nil
        if popover.isShown { popover.close() }
        popover.contentViewController = nil
    }
}
#else
import UIKit

@MainActor
final class ReaderNoteLinkTouch: NSObject, UIGestureRecognizerDelegate, @preconcurrency UIEditMenuInteractionDelegate,
                                 UIPopoverPresentationControllerDelegate {
    weak var view: UITextView?
    var linkAt: (CGPoint) -> ReaderNoteLinkHit? = { _ in nil }
    var preview: (ReaderNoteLinkHit) -> ReaderNoteLinkPreviewPresentation? = { _ in nil }
    var open: (ReaderNoteLinkHit) -> Void = { _ in }

    private lazy var press = UILongPressGestureRecognizer(target: self, action: #selector(showMenu(_:)))
    private lazy var editMenu = UIEditMenuInteraction(delegate: self)
    private var pressed: ReaderNoteLinkHit?
    private weak var hosted: UIViewController?

    func install(on view: UITextView, tap: UITapGestureRecognizer) {
        self.view = view
        view.addInteraction(editMenu)
        press.minimumPressDuration = 0.38
        press.delegate = self
        press.isEnabled = false
        view.addGestureRecognizer(press)
        tap.require(toFail: press)
    }

    func enable(_ enabled: Bool) {
        if press.isEnabled != enabled { press.isEnabled = enabled }
        if !enabled { invalidate() }
    }

    func invalidate() {
        pressed = nil
        editMenu.dismissMenu()
        dismissPreview()
    }

    func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        guard let view else { return false }
        return linkAt(gestureRecognizer.location(in: view)) != nil
    }

    @objc private func showMenu(_ recognizer: UILongPressGestureRecognizer) {
        guard recognizer.state == .began, let view, let hit = linkAt(recognizer.location(in: view)) else { return }
        pressed = hit
        editMenu.presentEditMenu(with: .init(identifier: nil, sourcePoint: .init(x: hit.rect.midX, y: hit.rect.midY)))
    }

    func editMenuInteraction(_ interaction: UIEditMenuInteraction, menuFor configuration: UIEditMenuConfiguration,
                             suggestedActions: [UIMenuElement]) -> UIMenu? {
        guard let pressed else { return nil }
        let preview = UIAction(title: String(appLocalized: "Preview"), image: UIImage(systemName: "eye"),
                               identifier: UIAction.Identifier("PreviewNoteLink")) { [weak self] _ in
            self?.showPreview(for: pressed)
        }
        let open = UIAction(title: String(appLocalized: "Open Linked Note"), image: UIImage(systemName: "link")) { [weak self] _ in
            self?.open(pressed)
        }
        return UIMenu(children: [preview, open])
    }

    func editMenuInteraction(_ interaction: UIEditMenuInteraction, targetRectFor configuration: UIEditMenuConfiguration) -> CGRect {
        pressed?.rect ?? .null
    }

    private func showPreview(for hit: ReaderNoteLinkHit) {
        guard let view, let content = preview(hit) else { return }
        var responder: UIResponder? = view.next
        while let current = responder, !(current is UIViewController) { responder = current.next }
        guard let origin = responder as? UIViewController else { return }
        let previewView = ReaderNoteLinkPreviewView(preview: content.preview, close: { [weak self] in
            self?.dismissPreview()
        }, open: { [weak self] destination in
            self?.dismissPreview { content.open(destination) }
        })
        let controller = UIHostingController(rootView: previewView.appInterfaceLocale())
        controller.modalPresentationStyle = .popover
        controller.preferredContentSize = ReaderNoteLinkPreviewView.size
        if let popover = controller.popoverPresentationController {
            popover.sourceView = view
            popover.sourceRect = hit.rect
            popover.delegate = self
        }
        hosted = controller
        origin.present(controller, animated: true)
    }

    private func dismissPreview(completion: (() -> Void)? = nil) {
        if let hosted, hosted.presentingViewController != nil { hosted.dismiss(animated: true, completion: completion) }
        else { completion?() }
        hosted = nil
    }
}
#endif
