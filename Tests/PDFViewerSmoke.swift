#if os(macOS)
import AppKit
import PDFMVGRenderer
import SwiftUI

@main struct PDFViewerSmoke {
    @MainActor static func main() async throws {
        let app = NSApplication.shared
        app.setActivationPolicy(.prohibited)
        let file = URL(fileURLWithPath: CommandLine.arguments[1])
        let sample = try PDFReadingDocument(data: Data(contentsOf: file))
        let page = try await sample.text(1)
        guard !page.clusters.isEmpty else { throw PDFUnsupported("empty sample") }
        let viewer = PDFViewer(file: file, initialPage: 1, onClose: { _ in })
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 720, height: 800),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: viewer)
        window.orderBack(nil)
        defer { window.close() }
        for _ in 0..<80 {
            try await Task.sleep(for: .milliseconds(100))
            guard let view = window.contentView else { continue }
            let area = view.bounds.insetBy(dx: 70, dy: 100)
            guard let image = view.bitmapImageRepForCachingDisplay(in: area) else { continue }
            view.cacheDisplay(in: area, to: image)
            var ink = 0, paper = 0
            for y in stride(from: 0, to: image.pixelsHigh, by: 6) {
                for x in stride(from: 0, to: image.pixelsWide, by: 6) {
                    guard let c = image.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { continue }
                    if c.redComponent < 0.65 { ink += 1 }
                    if c.redComponent > 0.90 { paper += 1 }
                }
            }
            if ink > 150 && paper > 500 {
                print("MVG window displayed", ink, paper)
                return
            }
        }
        throw PDFUnsupported("no page pixels displayed")
    }
}
#endif
