// Run in a macOS desktop session. The fixture enters and exits native full screen.
// swiftc -swift-version 6 Applications/Synomancer/Reader/ReaderWindowToolbar.swift Tests/ReaderEPUBWindowToolbarTests.swift -o .build/test-epub-toolbar
// .build/test-epub-toolbar
import SwiftUI

enum ReaderPresentation { static let toolbarHeight: CGFloat = 52 }
enum ReaderWebAppearance { enum Theme { case light, dark } }
enum ReaderEPUBTypography {
    static func background(_ theme: ReaderWebAppearance.Theme) -> CGColor {
        (theme == .light ? NSColor.white : NSColor.black).cgColor
    }
}

@main
struct ReaderEPUBWindowToolbarTests: App {
    var body: some Scene {
        WindowGroup { Fixture() }
            .windowToolbarStyle(.unified)
    }
}

private struct Fixture: View {
    @State private var width: CGFloat = 0
    @State private var hidden = false

    var body: some View {
        Color.white
            .preference(key: ReaderEbookToolbarTheme.self, value: .light)
            .toolbar {
                ToolbarItem(placement: .principal) {
                    Text("EPUB").foregroundStyle(Color.black)
                        .readerTitlebarControls()
                        .opacity(hidden ? 0 : 1)
                }
                .sharedBackgroundVisibility(.hidden)
            }
            .modifier(ReaderPDFWindowAppearance(active: false))
            .modifier(ReaderWindowReadingChrome(windowWidth: $width, immersive: hidden, isEPUB: true,
                                                showsWorkspaceTitle: false, showsTabs: false,
                                                revealControls: { hidden = false }) { EmptyView() })
            .task { await run() }
    }

    private func run() async {
        NSApp.setActivationPolicy(.regular)
        NSApp.appearance = NSAppearance(named: .darkAqua)
        NSApp.activate(ignoringOtherApps: true)
        try? await Task.sleep(for: .milliseconds(600))
        guard let window = NSApp.windows.first(where: { $0.toolbar != nil }) else { exit(1) }
        window.collectionBehavior = .fullScreenPrimary
        window.makeKeyAndOrderFront(nil)
        let initial = window.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .aqua
        window.toggleFullScreen(nil)
        try? await Task.sleep(for: .seconds(1.6))
        guard window.styleMask.contains(.fullScreen),
              let bar = window.standardWindowButton(.closeButton)?.window, bar !== window,
              let root = bar.contentView?.superview else { exit(2) }

        let visible = checkBar(root, expectsTitle: true)
        hidden = true
        try? await Task.sleep(for: .milliseconds(500))
        let idle = checkBar(root, expectsTitle: false)
        if let event = NSEvent.mouseEvent(with: .mouseMoved, location: NSPoint(x: 100, y: 20),
                                          modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                          windowNumber: bar.windowNumber, context: nil, eventNumber: 1,
                                          clickCount: 0, pressure: 0) {
            NSApp.sendEvent(event)
        }
        try? await Task.sleep(for: .milliseconds(500))
        let revealed = !hidden && checkBar(root, expectsTitle: true)
        window.toggleFullScreen(nil)
        try? await Task.sleep(for: .seconds(1.3))
        let restored = !window.styleMask.contains(.fullScreen) &&
            window.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .aqua
        print("Initial", initial, "visible", visible, "idle", idle, "revealed", revealed, "restored", restored)
        exit(initial && visible && idle && revealed && restored ? 0 : 3)
    }

    private func checkBar(_ root: NSView, expectsTitle: Bool) -> Bool {
        guard let bitmap = root.bitmapImageRepForCachingDisplay(in: root.bounds) else { return false }
        root.cacheDisplay(in: root.bounds, to: bitmap)
        let center = bitmap.pixelsWide / 2
        guard let background = bitmap.colorAt(x: center / 2, y: bitmap.pixelsHigh / 2)?.usingColorSpace(.sRGB),
              min(background.redComponent, background.greenComponent, background.blueComponent) > 0.98,
              background.alphaComponent > 0.98 else { return false }
        let hasTitle = (0..<bitmap.pixelsHigh).contains { y in
            (center - 50..<center + 50).contains { x in
                (bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB)?.redComponent ?? 1) < 0.45
            }
        }
        return hasTitle == expectsTitle
    }
}
