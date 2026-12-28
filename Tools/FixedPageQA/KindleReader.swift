import AppKit
import SwiftUI
import ScreenCaptureKit

@main @MainActor struct KindleQA {
    static func main() {
        let app = NSApplication.shared
        app.setActivationPolicy(.regular)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 760, height: 900),
                              styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.title = "Kindle QA"
        window.contentView = NSHostingView(rootView: KindleReader().frame(width: 760, height: 900))
        window.center()
        window.makeKeyAndOrderFront(nil)
        app.activate(ignoringOtherApps: true)
        withExtendedLifetime(window) { app.run() }
    }
}

private struct KindleReader: View {
    @State private var session: EBookSession?

    var body: some View {
        GeometryReader { geometry in
            ZStack {
                Color.white
                if let session { session.readingSurface(acceptsArrows: true) }
            }
            .task {
                do { try await run(geometry.size); print("FINISHED") }
                catch { print("FAIL", error) }
                NSApp.terminate(nil)
            }
        }
    }

    func run(_ size: CGSize) async throws {
        let env = ProcessInfo.processInfo.environment
        guard let path = env["KINDLE_FILE"], let output = env["KINDLE_OUTPUT"] else { throw CocoaError(.fileNoSuchFile) }
        let file = URL(fileURLWithPath: path)
        let folder = URL(fileURLWithPath: output)
        print("START", size)
        let library = ReaderLibrary(root: folder.appending(path: "Library"))
        UserDefaults.standard.set(false, forKey: "readerCloudSyncEnabled")
        UserDefaults.standard.set(false, forKey: "EBookMetalEnabled")
        let book = try await library.importBook(from: file)
        print("BOOK", book.format, size)
        guard book.epubRevisionID == nil else { throw CocoaError(.fileReadCorruptFile) }
        let reader = EBookSession(library: library, readingLease: nil)
        defer { reader.stop() }
        reader.setViewport(size)
        var settings = ReaderWebAppearance(columns: .single)
        settings.pageTurnEffect = .instant
        await reader.open(file: file, book: book, edition: nil, initialPosition: nil, appearance: settings,
                          location: { _, _, _ in }, restored: nil, external: { _ in })
        if let error = reader.error { print("OPEN", error) }
        guard reader.ready else { throw CocoaError(.fileReadUnknown) }
        session = reader
        NSApp.activate(ignoringOtherApps: true)
        var origin: (Int, Int)?
        for step in 0...3 {
            if step == 1 { try await reader.kindleProbe(section: env["KINDLE_SECTION"].flatMap(Int.init)) }
            if step > 1 { reader.turnWithArrow(step == 2) }
            try await Task.sleep(for: .milliseconds(1200))
            guard let layout = reader.layout else { throw CocoaError(.fileReadUnknown) }
            let text = layout.visibleText(onPage: reader.pageIndex)
            print("PAGE", step, layout.textBackend, layout.chapter.spineIndex, reader.pageIndex, layout.pages.count, text.count, reader.error ?? "-")
            let location = (layout.chapter.spineIndex, reader.pageIndex)
            if step == 1 { origin = location }
            if let origin, step > 1, (location == origin) != (step == 3) {
                throw CocoaError(.fileReadCorruptFile)
            }
            let content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true)
            guard let window = content.windows.first(where: { $0.owningApplication?.processID == getpid() && $0.title == "Kindle QA" }) else { throw CocoaError(.fileNoSuchFile) }
            let filter = SCContentFilter(desktopIndependentWindow: window)
            let config = SCStreamConfiguration()
            config.width = Int(window.frame.width * CGFloat(filter.pointPixelScale))
            config.height = Int(window.frame.height * CGFloat(filter.pointPixelScale))
            config.showsCursor = false
            config.ignoreShadowsSingleWindow = true
            let frame = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
            guard let png = NSBitmapImageRep(cgImage: frame).representation(using: .png, properties: [:]) else {
                throw CocoaError(.fileWriteUnknown)
            }
            try png.write(to: folder.appending(path: "page-\(step).png"))
        }
    }
}
