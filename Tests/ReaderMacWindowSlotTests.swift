#if os(macOS)
import AppKit
import SwiftUI

/// Build with ReaderMacWindowSlot.swift and run in a macOS login session.
@main
struct ReaderMacWindowSlotTests {
    @MainActor
    static func main() async {
        _ = NSApplication.shared
        func makeWindow() -> NSWindow {
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 320, height: 180),
                                  styleMask: [.titled, .closable], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            return window
        }

        let pdf = ReaderMacWindowSlot()
        let epub = ReaderMacWindowSlot()
        var opens = 0
        for _ in 0..<20 { pdf.reveal { opens += 1 } }
        epub.reveal { opens += 1 }
        precondition(opens == 2)

        var closes = 0
        let first = makeWindow()
        let second = makeWindow()
        let duplicate = makeWindow()
        precondition(pdf.claim(first) { closes += 1 })
        precondition(pdf.claim(first) { preconditionFailure("Reattachment replaced owner callback") })
        precondition(epub.claim(second) { closes += 1 })
        precondition(!pdf.claim(duplicate) { preconditionFailure("Duplicate consumed reader") })
        duplicate.close()
        precondition(closes == 0 && pdf.owner === first && epub.owner === second)
        pdf.reveal { opens += 1 }
        precondition(opens == 2 && first.isVisible)
        first.close()
        precondition(closes == 1 && pdf.owner == nil && epub.owner === second)
        pdf.reveal { opens += 1 }
        precondition(opens == 3)
        let replacement = makeWindow()
        precondition(pdf.claim(replacement) { closes += 1 })
        NotificationCenter.default.post(name: NSWindow.willCloseNotification, object: first)
        precondition(pdf.owner === replacement && closes == 1)
        replacement.close()
        second.close()
        precondition(closes == 3)

        let suite = "ReaderFrameTests." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let screen = NSScreen.main!.visibleFrame
        let external = CGRect(x: -2560, y: 37, width: 2560, height: 1050)
        let laptop = CGSize(width: 1728, height: 1032)
        precondition(ReaderMacWindowSlot.defaultFrame(builtIn: laptop, available: external) ==
                     CGRect(x: -2144, y: 46, width: 1728, height: 1032))
        precondition(ReaderMacWindowSlot.defaultFrame(builtIn: nil, available: external) == external)
        precondition(ReaderMacWindowSlot.epubWindowFitsHalfBuiltInScreen(windowWidth: 863, availableWidth: laptop.width))
        precondition(ReaderMacWindowSlot.epubWindowFitsHalfBuiltInScreen(windowWidth: 864, availableWidth: laptop.width))
        precondition(!ReaderMacWindowSlot.epubWindowFitsHalfBuiltInScreen(windowWidth: 864.5, availableWidth: laptop.width))
        precondition(!ReaderMacWindowSlot.epubWindowFitsHalfBuiltInScreen(windowWidth: 520, availableWidth: nil))
        precondition(!ReaderMacWindowSlot.epubWindowFitsHalfBuiltInScreen(windowWidth: 0, availableWidth: laptop.width))
        precondition(ReaderMacWindowSlot.epubAutomaticUsesSinglePage(viewportWidth: 879, fitsHalfBuiltInScreen: false))
        precondition(!ReaderMacWindowSlot.epubAutomaticUsesSinglePage(viewportWidth: 880, fitsHalfBuiltInScreen: false))
        precondition(ReaderMacWindowSlot.epubAutomaticUsesSinglePage(viewportWidth: 1000, fitsHalfBuiltInScreen: true))
        let smaller = CGRect(x: 0, y: 0, width: 1280, height: 800)
        precondition(ReaderMacWindowSlot.defaultFrame(builtIn: laptop, available: smaller) == smaller)
        let slot = ReaderMacWindowSlot(defaults: defaults)
        let older = ReaderMacWindowSlot(defaults: defaults)
        let latest = ReaderMacWindowSlot(defaults: defaults)
        let background = makeWindow()
        let foreground = makeWindow()
        let library = makeWindow()
        older.reveal { background.orderFront(nil) }
        latest.reveal { foreground.orderFront(nil) }
        precondition(older.claim(background) {})
        precondition(latest.claim(foreground) {})
        library.makeKeyAndOrderFront(nil)
        latest.readerMounted(in: foreground, key: "latest")
        precondition(NSApp.orderedWindows.first === foreground)
        older.readerMounted(in: background, key: "older")
        precondition(NSApp.orderedWindows.first === foreground)
        library.makeKeyAndOrderFront(nil)
        latest.readerMounted(in: foreground, key: "latest")
        precondition(NSApp.orderedWindows.first === library)
        older.reveal { preconditionFailure("Should reuse the mounted window") }
        precondition(NSApp.orderedWindows.first === background)

        older.reveal(openingFile: true) { preconditionFailure("Should reuse the mounted window") }
        library.makeKeyAndOrderFront(nil)
        older.fileOpenFinished()
        precondition(NSApp.orderedWindows.first === background)

        older.reveal(openingFile: true) { preconditionFailure("Should reuse the mounted window") }
        latest.reveal(openingFile: true) { preconditionFailure("Should reuse the mounted window") }
        library.makeKeyAndOrderFront(nil)
        older.fileOpenFinished()
        precondition(NSApp.orderedWindows.first === library)
        latest.fileOpenFinished()
        precondition(NSApp.orderedWindows.first === foreground)

        older.reveal(openingFile: true) { preconditionFailure("Should reuse the mounted window") }
        latest.reveal { preconditionFailure("Should reuse the mounted window") }
        older.fileOpenFinished()
        precondition(NSApp.orderedWindows.first === foreground)
        for window in [background, foreground, library] { window.close() }
        print("PASS foreground after mounting, file-open completion, reattachment and explicit reopen")

        for (index, key) in ["pdf", "epub"].enumerated() {
            let original = makeWindow()
            precondition(slot.claim(original) {})
            slot.readerMounted(in: original, key: key)
            original.setFrame(CGRect(x: screen.minX + 40 + CGFloat(index * 35), y: screen.minY + 60,
                                     width: 520 + CGFloat(index * 90), height: 410), display: true)
            original.makeKeyAndOrderFront(nil)
            let saved = original.frame
            original.close()
            precondition(NSRectFromString(defaults.string(forKey: key)!) == saved)

            let defaultPlacement = ReaderMacWindowSlot.initialPlacement(displayHeight: 1080)
            let target = WindowPlacement(CGPoint(x: saved.minX, y: 1080 - saved.maxY), size: saved.size)
            var placement: WindowPlacement?
            slot.reveal(key: key) {
                placement = ReaderMacWindowSlot.initialPlacement(displayHeight: 1080)
                ReaderMacWindowSlot(defaults: defaults).reveal(key: "new-book") {
                    precondition(ReaderMacWindowSlot.initialPlacement(displayHeight: 1080) == defaultPlacement)
                }
                precondition(ReaderMacWindowSlot.initialPlacement(displayHeight: 1080) == target)
            }
            precondition(placement == target)
            precondition(ReaderMacWindowSlot.initialPlacement(displayHeight: 1080) == defaultPlacement)

            let loading = makeWindow()
            precondition(slot.claim(loading) {})
            loading.close()
            let reopened = makeWindow()
            precondition(slot.claim(reopened) {})
            let rejected = makeWindow()
            precondition(!slot.claim(rejected) {})
            slot.readerMounted(in: rejected, key: key)
            rejected.close()
            precondition(NSRectFromString(defaults.string(forKey: key)!) == saved)

            var attached = false
            reopened.contentView = NSHostingView(rootView: ProgressView().background(
                ReaderMacWindowAttachment(preparing: true) { _ in attached = true }
            ))
            reopened.makeKeyAndOrderFront(nil)
            let attachDeadline = ContinuousClock.now + .seconds(3)
            while !attached && ContinuousClock.now < attachDeadline {
                try? await Task.sleep(for: .milliseconds(10))
            }
            precondition(attached && reopened.alphaValue == 0 && reopened.ignoresMouseEvents)
            precondition(reopened.frame != saved)
            var ready = false
            reopened.contentView = NSHostingView(rootView: Color.white.background(
                ReaderMacWindowAttachment { window in
                    precondition(window.alphaValue == 0 && window.ignoresMouseEvents)
                    slot.readerMounted(in: window, key: key)
                    ready = true
                }
            ))
            let deadline = ContinuousClock.now + .seconds(3)
            while !ready && ContinuousClock.now < deadline {
                try? await Task.sleep(for: .milliseconds(10))
            }
            precondition(ready && reopened.alphaValue == 1 && !reopened.ignoresMouseEvents)
            precondition(reopened.frame == saved, "Mounted reader lost saved geometry")
            reopened.setFrameOrigin(CGPoint(x: saved.minX + 40, y: saved.minY + 10))
            let moved = reopened.frame
            precondition(moved != saved)
            slot.readerMounted(in: reopened, key: key)
            precondition(reopened.frame == moved, "Reattachment must not undo user movement")
            reopened.contentView = nil
            reopened.close()
            precondition(NSRectFromString(defaults.string(forKey: key)!) == moved)
        }
        precondition(defaults.string(forKey: "pdf") != defaults.string(forKey: "epub"))
        let removedDisplay = CGRect(x: -1600, y: 0, width: 1600, height: 900)
        let fallback = CGRect(x: 0, y: 0, width: 1280, height: 800)
        precondition(ReaderMacWindowSlot.restoredFrame(removedDisplay, screens: [fallback], fallback: fallback) == fallback)
        precondition(ReaderMacWindowSlot.restoredFrame(removedDisplay, screens: [removedDisplay, fallback],
                                                        fallback: fallback) == removedDisplay)
        print("PASS owner-only restore, close after detach, distinct books and display fallback")

        for flags in 0..<64 {
            let close = ReaderMacWindowSlot.shouldCloseEmpty(
                snapshotReady: flags & 1 != 0, hasBooks: flags & 2 != 0,
                pending: flags & 4 != 0, openingFile: flags & 8 != 0,
                handoff: flags & 16 != 0, showingError: flags & 32 != 0)
            precondition(close == (flags == 1))
        }
        print("PASS simultaneous opens, ownership, duplicate dismissal, reopen, stale close and 64 empty-reader states")
    }
}
#endif
