#if os(macOS)
import AppKit
import SwiftUI

/// Standalone process only. Exercises real AppKit dismissal and termination.
@main
struct ReaderPDFWindowTests: App {
    @State private var state = ReaderPDFWindowProtection.State.modified
    @State private var reviews = 0
    private let title = "PDF dismissal test"

    var body: some Scene {
        Window(title, id: "pdf-test") {
            Text("PDF").frame(width: 420, height: 260)
                .modifier(ReaderPDFWindowProtection(state: state) { reviews += 1 })
                .onAppear {
                    DispatchQueue.global().asyncAfter(deadline: .now() + 30) { exit(5) }
                    later { run() }
                }
                .onReceive(NotificationCenter.default.publisher(for: NSWindow.willCloseNotification)) { notice in
                    guard (notice.object as? NSWindow)?.title == title else { return }
                    guard state == .clean, reviews == 2 else { exit(4) }
                    print("PASS clean PDF closes")
                    exit(0)
                }
        }
    }

    // Termination may run a nested modal loop before returning to SwiftUI.
    private func later(_ action: @escaping @MainActor () -> Void) {
        let timer = Timer(timeInterval: 0.7, repeats: false) { _ in MainActor.assumeIsolated { action() } }
        RunLoop.main.add(timer, forMode: .common)
        RunLoop.main.add(timer, forMode: .modalPanel)
    }

    private func review(_ view: NSView) -> NSButton? {
        if let button = view as? NSButton, button.title == "Review PDF" { return button }
        for child in view.subviews {
            if let found = review(child) { return found }
        }
        return nil
    }

    private func run() {
        guard let window = NSApp.windows.first(where: { $0.title == title }) else { exit(1) }
        func verify(_ count: Int, then next: @escaping @MainActor () -> Void) {
            later {
                guard window.isVisible, let content = window.attachedSheet?.contentView,
                      let button = review(content) else { exit(2) }
                button.performClick(nil)
                later {
                    guard reviews == count, window.isVisible, window.attachedSheet == nil else { exit(3) }
                    next()
                }
            }
        }
        verify(1) {
            print("PASS modified PDF survives window close")
            state = .busy
            later {
                verify(2) {
                    print("PASS busy PDF survives Quit")
                    state = .clean
                    later { window.performClose(nil) }
                }
                NSApp.terminate(nil)
            }
        }
        window.performClose(nil)
    }
}
#endif
