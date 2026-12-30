#if os(macOS)
import AppKit
import SwiftUI

/// Standalone process. Exercise AppKit dismissal without touching a user's PDFs.
@main
struct ReaderPDFWindowTests: App {
    @State private var modified = true
    @State private var attempts = 0
    @State private var finish: (@MainActor () -> Void)?
    private let title = "PDF dismissal test"

    var body: some Scene {
        Window(title, id: "pdf-test") {
            Text("PDF").frame(width: 420, height: 260)
                .background(ReaderPDFWindowProtection(intercept: modified) { close in
                    attempts += 1
                    finish = close
                })
                .task {
                    try? await Task.sleep(for: .milliseconds(500))
                    guard let window = NSApp.windows.first(where: { $0.title == title }) else { exit(1) }
                    window.performClose(nil)
                    guard attempts == 1, window.isVisible, window.attachedSheet == nil else { exit(2) }
                    // A cancelled request must not authorize the next close.
                    finish = nil
                    window.performClose(nil)
                    guard attempts == 2, window.isVisible, let approved = finish else { exit(3) }
                    modified = false
                    try? await Task.sleep(for: .milliseconds(200))
                    approved()
                    try? await Task.sleep(for: .seconds(2))
                    exit(5)
                }
                .onReceive(NotificationCenter.default.publisher(for: NSWindow.willCloseNotification)) { notice in
                    guard (notice.object as? NSWindow)?.title == title else { return }
                    guard !modified, attempts == 2 else { exit(4) }
                    print("PASS clean PDF closes")
                    exit(0)
                }
        }
    }
}
#endif
