#if os(macOS)
import AppKit
import MetalKit
import PDFViewer
import PDFRenderer
@preconcurrency import ScreenCaptureKit
import SwiftUI

@main @MainActor struct PDFViewportMac {
    final class Probe {
        var zoom: Binding<Double>?
        var page: Int?
        var reports = 0
    }

    static func views(_ view: NSView) -> [NSView] {
        [view] + view.subviews.flatMap { views($0) }
    }

    @available(macOS 14.4, *)
    static func run(_ file: URL, mode: PDFDisplayMode) async throws {
        let probe = Probe()
        let nav = PDFViewerNavigation(request: nil, page: nil, initialPoint: nil, targetPoint: nil, bookmarks: {}) { page, _, _, _, _ in
            probe.page = page
            probe.reports += 1
        }
        let data = try Data(contentsOf: file)
        let access = PDFViewerFileAccess(readEdition: { (data, data.count) }, write: { _, _, _ in throw PDFUnsupported("read only") })
        let viewer = PDFViewer(file: file, initialPage: 3, access: access, navigation: nav, onClose: { _ in })
            .displayMode(.constant(mode)).displaysAsBook(.constant(false))
            .readerWorkspace { workspace in
                let _ = (probe.zoom = workspace.zoom)
                workspace.document
            }
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 960, height: 700),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let host = NSHostingView(rootView: viewer)
        window.contentView = host
        window.center()
        window.orderBack(nil)
        defer { window.close() }
        for _ in 0..<100 where probe.page == nil { try await Task.sleep(for: .milliseconds(80)) }
        try await Task.sleep(for: .milliseconds(500))
        print("initial", mode, probe.page ?? -1, probe.zoom != nil); fflush(nil)
        guard let zoom = probe.zoom, probe.page != nil,
              let target = try await SCShareableContent.currentProcess.windows.first(where: {
                  $0.windowID == CGWindowID(window.windowNumber)
              }) else { throw PDFUnsupported("opening page or test window") }
        let filter = SCContentFilter(desktopIndependentWindow: target)
        let config = SCStreamConfiguration()
        config.width = 320
        config.height = 234
        config.showsCursor = false
        config.ignoreShadowsSingleWindow = true
        func visible() -> [MTKView] {
            views(host).compactMap { $0 as? MTKView }.filter { $0.layer?.isOpaque == true && !$0.visibleRect.isEmpty }
        }
        let original = visible()
        guard !original.isEmpty else { throw PDFUnsupported("initial Metal canvas") }
        var samples = 0, blanks = 0, detached = 0
        func sample() async throws {
            let image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
            let bitmap = NSBitmapImageRep(cgImage: image)
            var ink = 0, paper = 0
            for y in stride(from: 6, to: bitmap.pixelsHigh - 6, by: 4) {
                for x in stride(from: 10, to: bitmap.pixelsWide - 10, by: 4) {
                    guard let c = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { continue }
                    if c.redComponent < 0.65 { ink += 1 }
                    if c.redComponent > 0.90 { paper += 1 }
                }
            }
            samples += 1
            if ink < 8 || paper < 80 { blanks += 1; print("blank", samples, ink, paper, visible().count) }
        }
        try await sample()
        for value in [1.25, 1.5, 1.75, 2, 1.75, 1.5, 1.25, 1] {
            zoom.wrappedValue = value
            for _ in 0..<5 {
                try await sample()
                if !visible().contains(where: { v in original.contains(where: { $0 === v }) }) { detached += 1 }
                try await Task.sleep(for: .milliseconds(12))
            }
        }
        try await Task.sleep(for: .milliseconds(400))
        guard let scroll = visible().first?.enclosingScrollView, let document = scroll.documentView else {
            throw PDFUnsupported("no visible canvas")
        }
        let clip = scroll.contentView
        let start = clip.bounds.origin
        // Scroll toward the preceding spread. The bottom of page three
        // in the annotated fixture contains an entire viewport of white paper.
        let delta = min(1150, start.y - document.bounds.minY)
        guard delta > 100 else { throw PDFUnsupported("insufficient scroll distance") }
        for i in 0...48 {
            clip.scroll(to: CGPoint(x: start.x, y: start.y - delta * CGFloat(24 - abs(24-i)) / 24))
            scroll.reflectScrolledClipView(clip)
            try await sample()
        }
        try await Task.sleep(for: .milliseconds(500))
        print(mode, "samples", samples, "blank", blanks, "zoom detached", detached,
              "reports", probe.reports, "page", probe.page ?? -1, "zoom", zoom.wrappedValue)
        fflush(nil)
        guard blanks == 0, detached == 0, probe.page == 3, zoom.wrappedValue == 1 else {
            throw PDFUnsupported("viewport continuity")
        }
    }

    static func main() async {
        do { try await check() }
        catch { print(error); exit(1) }
    }

    static func check() async throws {
        NSApplication.shared.setActivationPolicy(.prohibited)
        guard #available(macOS 14.4, *) else { throw PDFUnsupported("window capture unavailable") }
        guard CommandLine.arguments.count == 2 else { throw PDFUnsupported("expected the annotated six-page PDF") }
        for mode in [PDFDisplayMode.singlePageContinuous, .twoUpContinuous] {
            try await run(URL(fileURLWithPath: CommandLine.arguments[1]), mode: mode)
        }
    }
}
#endif
