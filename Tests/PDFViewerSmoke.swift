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
                try await verifyCitation(file, window: window)
                return
            }
        }
        throw PDFUnsupported("no page pixels displayed")
    }

    @MainActor static func verifyCitation(_ file: URL, window: NSWindow) async throws {
        let data = try Data(contentsOf: file)
        let reader = try PDFReadingDocument(data: data)
        let renderer = try PDFMetalDocument(data: data)
        var sizes = [CGSize]()
        for n in 1...reader.count { sizes.append(try await reader.geometry(n).size) }
        let n = reader.count
        let text = try await reader.text(n)
        guard let last = text.clusters.last else { throw PDFUnsupported("citation fixture") }
        let range = String(decoding: text.text.utf8.prefix(last.utf8.upperBound), as: UTF8.self).utf16.count
        let fragments = try text.passage(utf16: [0..<range])
        let quads = fragments.flatMap(\.quads)
        guard let quad = quads.first else { throw PDFUnsupported("citation geometry") }
        let rect = quad.points.reduce(CGRect.null) { $0.union(CGRect(origin: $1, size: .zero)) }
        let cited = ReaderCitedPDF(data: data, sizes: sizes, page: n, focus: rect, highlights: [n: quads.map(\.points)])
        var visible: CGRect?
        let preview = ReaderCitedPDFView(citation: cited, image: { index, width in
            try await renderer.pageImage(page: index, width: width)
        }, onVisible: { visible = $0 })
        let host = NSHostingView(rootView: preview)
        window.contentView = host
        for _ in 0..<100 {
            try await Task.sleep(for: .milliseconds(60))
            guard visible?.intersects(rect) == true,
                  let pixels = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { continue }
            host.cacheDisplay(in: host.bounds, to: pixels)
            var yellow = 0
            for y in stride(from: 0, to: pixels.pixelsHigh, by: 4) {
                for x in stride(from: 0, to: pixels.pixelsWide, by: 4) {
                    if let c = pixels.colorAt(x: x, y: y)?.usingColorSpace(.sRGB),
                       c.redComponent > c.blueComponent + 0.16 && c.greenComponent > c.blueComponent + 0.12 {
                        yellow += 1
                    }
                }
            }
            if yellow > 5 {
                print("Independent MVG citation visible on page", n, "highlight samples", yellow)
                return
            }
        }
        throw PDFUnsupported("cited page or highlight not visible")
    }
}
#endif
