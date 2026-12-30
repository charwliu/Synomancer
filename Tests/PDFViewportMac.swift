#if os(macOS)
import AppKit
import PDFCore
import PDFViewer
import PDFRenderer
@preconcurrency import ScreenCaptureKit
import SwiftUI

@main @MainActor struct PDFViewportMac {
    @available(macOS 14.4, *)
    static func run(_ file: URL, mode: PDFDisplayMode) async throws {
        guard let pdf = PDFDocument(url: file), let page = pdf.page(at: 2) else {
            throw PDFUnsupported("missing annotated page")
        }
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 960, height: 700),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let host = PDFView(frame: window.contentView!.bounds)
        window.contentView = host
        window.center()
        window.orderBack(nil)
        defer { window.close() }
        host.displayMode = mode
        host.document = pdf
        host.go(to: page)
        let fitted = host.scaleFactorForSizeToFit
        host.scaleFactor = fitted
        try await Task.sleep(for: .milliseconds(500))
        guard host.visiblePages.contains(page),
              let target = try await SCShareableContent.currentProcess.windows.first(where: {
                  $0.windowID == CGWindowID(window.windowNumber)
              }) else { throw PDFUnsupported("opening page or test window") }
        let filter = SCContentFilter(desktopIndependentWindow: target)
        let config = SCStreamConfiguration()
        config.width = 320
        config.height = 234
        config.showsCursor = false
        config.ignoreShadowsSingleWindow = true
        func visible() -> [NSView] {
            host.documentView?.subviews.filter { !$0.visibleRect.isEmpty } ?? []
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
            host.scaleFactor = fitted * CGFloat(value)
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
              "zoom", host.scaleFactor)
        guard blanks == 0, detached == 0, host.visiblePages.contains(page), abs(host.scaleFactor - fitted) < 0.001 else {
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
