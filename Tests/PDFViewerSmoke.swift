#if os(macOS)
import AppKit
@preconcurrency import ScreenCaptureKit
import PDFRenderer
import PDFViewer
import PDFCore
import SwiftUI

@main struct PDFViewerSmoke {
    private final class PostSelectionView: PDFView {
        var callbacks = 0

        override func drawPagePost(_ page: PDFPage) {
            callbacks += 1
            super.drawPagePost(page)
        }
    }

    // NSView.cacheDisplay omits the contents of CAMetalLayer drawables.
    // Capture only this test process's own borderless window, including GPU layers.
    @MainActor static func pixels(_ window: NSWindow, in area: CGRect) async throws -> NSBitmapImageRep? {
        guard let view = window.contentView else { return nil }
        guard #available(macOS 14.4, *) else {
            guard let rep = view.bitmapImageRepForCachingDisplay(in: area) else { return nil }
            view.cacheDisplay(in: area, to: rep)
            return rep
        }
        let content = try await SCShareableContent.currentProcess
        guard let target = content.windows.first(where: {
            $0.windowID == CGWindowID(window.windowNumber) && $0.owningApplication?.processID == getpid()
        }) else { return nil }
        let configuration = SCStreamConfiguration()
        configuration.showsCursor = false
        configuration.ignoreShadowsSingleWindow = true
        configuration.width = Int(view.bounds.width * window.backingScaleFactor)
        configuration.height = Int(view.bounds.height * window.backingScaleFactor)
        let image = try await SCScreenshotManager.captureImage(
            contentFilter: SCContentFilter(desktopIndependentWindow: target), configuration: configuration)
        let crop = area.applying(CGAffineTransform(scaleX: CGFloat(image.width) / view.bounds.width,
                                                   y: CGFloat(image.height) / view.bounds.height))
        return image.cropping(to: crop).map(NSBitmapImageRep.init(cgImage:))
    }

    @MainActor static func main() async throws {
        let app = NSApplication.shared
        app.setActivationPolicy(.prohibited)
        if CommandLine.arguments[1] == "--signatures" {
            let directory = URL(fileURLWithPath: CommandLine.arguments[2])
            for path in CommandLine.arguments.dropFirst(3) {
                let source = URL(fileURLWithPath: path)
                try await verifySignature(source, directory.appendingPathComponent("signature-" + source.lastPathComponent))
            }
            return
        }
        if CommandLine.arguments[1] == "--shapes" {
            for path in CommandLine.arguments.dropFirst(2) {
                try await verifyShapes(URL(fileURLWithPath: path))
            }
            return
        }
        let file = URL(fileURLWithPath: CommandLine.arguments[1])
        let sample = try PDFReadingDocument(data: Data(contentsOf: file))
        let page = try await sample.text(1)
        guard !page.clusters.isEmpty else { throw PDFUnsupported("empty sample") }
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 720, height: 800),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        _ = try mount(Data(contentsOf: file), in: window)
        window.orderBack(nil)
        defer { window.close() }
        for width in [720, 640, 720] {
            window.setContentSize(NSSize(width: width, height: 800))
            var displayed = false
            for _ in 0..<80 {
                try await Task.sleep(for: .milliseconds(100))
                guard let view = window.contentView else { continue }
                let area = view.bounds.insetBy(dx: 70, dy: 100)
                guard let image = try await pixels(window, in: area) else { continue }
                var ink = 0, paper = 0
                for y in stride(from: 0, to: image.pixelsHigh, by: 6) {
                    for x in stride(from: 0, to: image.pixelsWide, by: 6) {
                        guard let c = image.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { continue }
                        if c.redComponent < 0.65 { ink += 1 }
                        if c.redComponent > 0.90 { paper += 1 }
                    }
                }
                if ink > 150 && paper > 500 {
                    print("Metal window displayed", width, ink, paper)
                    displayed = true
                    break
                }
            }
            guard displayed else { throw PDFUnsupported("no Metal page pixels after resize") }
        }
        try await verifyNarration(file, window: window)
        try await verifyPostSelection(file, window: window)
        try await verifyLayouts(file, window: window)
        try await verifyComparison(file, window: window)
        try await verifyZoom(file, window: window)
        try await verifyBookmark(file, window: window)
        try await verifyCitation(file, window: window)
    }

    @MainActor static func mount(_ bytes: Data, in window: NSWindow,
                                makeView: (CGRect) -> PDFView = { PDFView(frame: $0) }) throws -> PDFView {
        guard let doc = PDFDocument(data: bytes), let frame = window.contentView?.bounds else {
            throw PDFUnsupported("native window")
        }
        let view = makeView(frame)
        window.contentView = view
        view.document = doc
        view.autoScales = true
        view.layoutSubtreeIfNeeded()
        return view
    }

    private static func yellowSamples(_ image: NSBitmapImageRep) -> Int {
        var count = 0
        for y in stride(from: 0, to: image.pixelsHigh, by: 3) {
            for x in stride(from: 0, to: image.pixelsWide, by: 3) {
                if let c = image.colorAt(x: x, y: y)?.usingColorSpace(.sRGB),
                   c.redComponent - c.blueComponent > 0.2, c.redComponent > 0.8 { count += 1 }
            }
        }
        return count
    }

    @MainActor static func center(_ host: PDFView, on page: PDFPage, at point: CGPoint) throws {
        host.go(to: page)
        guard let canvas = host.documentView, let scroll = canvas.enclosingScrollView else {
            throw PDFUnsupported("native page canvas")
        }
        let target = canvas.convert(host.convert(point, from: page), from: host)
        let clip = scroll.contentView
        var bounds = clip.bounds
        bounds.origin = CGPoint(x: target.x - bounds.width / 2, y: target.y - bounds.height / 2)
        clip.scroll(to: clip.constrainBoundsRect(bounds).origin)
        scroll.reflectScrolledClipView(clip)
    }

    @MainActor static func verifyComparison(_ file: URL, window: NSWindow) async throws {
        let bytes = try Data(contentsOf: file)
        let pair = NSView(frame: window.contentView!.bounds)
        window.contentView = pair
        let panes = [0, 1].map { i in
            let pane = PDFView(frame: CGRect(x: CGFloat(i) * pair.bounds.midX, y: 0,
                                             width: pair.bounds.midX, height: pair.bounds.height))
            pair.addSubview(pane)
            pane.document = PDFDocument(data: bytes)
            pane.displayMode = .singlePage
            pane.autoScales = true
            return pane
        }
        for (leader, target) in [(0, 1), (0, 4), (1, 2)] {
            let source = panes[leader], follower = panes[1 - leader]
            guard let doc = source.document, let page = doc.page(at: target - 1) else {
                throw PDFUnsupported("comparison page")
            }
            source.go(to: page)
            guard let current = source.currentPage,
                  let match = follower.document?.page(at: doc.index(for: current)) else {
                throw PDFUnsupported("comparison target")
            }
            follower.go(to: match)
            guard source.visiblePages.contains(page), follower.visiblePages.contains(match),
                  source.document !== follower.document else { throw PDFUnsupported("comparison panes") }
        }
    }

    @MainActor static func verifyNarration(_ file: URL, window: NSWindow) async throws {
        let bytes = try Data(contentsOf: file)
        let source = try PDFReadingDocument(data: bytes)
        let host = try mount(bytes, in: window)
        let page = source.count
        guard let spoken = host.document?.page(at: page - 1),
              let selection = spoken.selection(for: spoken.bounds(for: .cropBox)) else {
            throw PDFUnsupported("speech highlight range")
        }
        host.go(to: spoken)
        selection.color = .yellow
        host.highlightedSelections = [selection]
        func coloredPixels() async throws -> Int {
            let area = host.bounds.insetBy(dx: 24, dy: 48)
            guard let pixels = try await Self.pixels(window, in: area) else { throw PDFUnsupported("speech window") }
            return yellowSamples(pixels)
        }
        try await Task.sleep(for: .milliseconds(300))
        let active = try await coloredPixels()
        host.highlightedSelections = nil
        try await Task.sleep(for: .milliseconds(200))
        let cleared = try await coloredPixels()
        guard active > cleared + 15, host.currentPage === spoken else { throw PDFUnsupported("speech highlight") }
        print("Narration followed page", page, "and cleared", active - cleared, "highlight samples")
        host.setCurrentSelection(selection, animate: false)
        try await Task.sleep(for: .milliseconds(200))
        let selected = try await coloredPixels()
        host.clearSelection()
        try await Task.sleep(for: .milliseconds(200))
        let deselected = try await coloredPixels()
        guard selected > deselected + 15 else { throw PDFUnsupported("native text selection or selection clearing") }
        print("Text selection on page", page, "displayed and cleared", selected - deselected, "highlight samples")
    }

    @MainActor static func verifyPostSelection(_ file: URL, window: NSWindow) async throws {
        guard let host = try mount(Data(contentsOf: file), in: window, makeView: { PostSelectionView(frame: $0) })
                        as? PostSelectionView,
              let document = host.document, let page = document.page(at: document.pageCount - 1),
              let selection = page.selection(for: page.bounds(for: .cropBox)) else {
            throw PDFUnsupported("post-page selection range")
        }
        host.go(to: page)
        selection.color = NSColor.yellow.withAlphaComponent(0.55)
        let callbacks = host.callbacks
        host.setCurrentSelection(selection, animate: false)
        try await Task.sleep(for: .milliseconds(300))
        let area = host.bounds.insetBy(dx: 24, dy: 48)
        guard let selected = try await pixels(window, in: area), host.callbacks > callbacks else {
            throw PDFUnsupported("post-page selection callback")
        }
        host.clearSelection()
        try await Task.sleep(for: .milliseconds(200))
        guard let cleared = try await pixels(window, in: area), yellowSamples(selected) > yellowSamples(cleared) + 15 else {
            throw PDFUnsupported("post-page selection display or clearing")
        }
        if let directory = ProcessInfo.processInfo.environment["SYNOMANCER_QA_DIR"],
           let png = selected.representation(using: .png, properties: [:]) {
            try png.write(to: URL(fileURLWithPath: directory).appendingPathComponent("post-selection-\(document.pageCount).png"))
        }
        print("Post-page selection on page", document.pageCount, "displayed and cleared",
              yellowSamples(selected) - yellowSamples(cleared), "highlight samples")
    }

    @MainActor static func verifyLayouts(_ file: URL, window: NSWindow) async throws {
        let original = try Data(contentsOf: file)
        let source = try PDFReadingDocument(data: original)
        guard source.count > 5 else { throw PDFUnsupported("layout sample") }
        let geometry = try await source.geometry(4)
        let size = geometry.size
        let box = CGRect(x: size.width * 0.2, y: size.height * 0.45, width: size.width * 0.6, height: size.height * 0.1)
        let point = CGPoint(x: box.midX, y: box.midY).applying(geometry.userToPage.inverted())
        let editor = try PDFEditingDocument(data: original)
        try await editor.apply([.init(page: 4, action: .square(box, width: 12, color: .yellow))], expected: editor.revision)
        let data = await editor.data
        let host = try mount(data, in: window)
        guard let target = host.document?.page(at: 3) else { throw PDFUnsupported("layout target") }
        for (mode, cover) in [(PDFDisplayMode.twoUp, false), (.twoUp, true), (.twoUpContinuous, false),
                              (.twoUpContinuous, true), (.singlePageContinuous, false), (.singlePage, false)] {
            host.displayMode = mode
            host.displaysAsBook = cover
            try Self.center(host, on: target, at: point)
            var found = false
            for _ in 0..<70 {
                try await Task.sleep(for: .milliseconds(60))
                guard host.visiblePages.contains(target) else { continue }
                let area = host.bounds.insetBy(dx: 40, dy: 80)
                guard let bitmap = try await pixels(window, in: area) else { continue }
                var left = 0, right = 0
                for y in stride(from: 0, to: bitmap.pixelsHigh, by: 4) {
                    for x in stride(from: 0, to: bitmap.pixelsWide, by: 4) {
                        guard let c = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB),
                              c.redComponent > 0.85, c.greenComponent > 0.65, c.greenComponent - c.blueComponent > 0.40
                        else { continue }
                        if x < bitmap.pixelsWide / 2 { left += 1 } else { right += 1 }
                    }
                }
                if (mode == .twoUp || mode == .twoUpContinuous) ? (cover ? left > right + 30 : right > left + 30) : min(left, right) > 30 {
                    found = true
                    break
                }
            }
            guard found else { throw PDFUnsupported("layout \(mode) cover \(cover)") }
        }
        print("Verified four display modes, first-page cover and left/right bookmark positions")
    }

    @MainActor static func verifyZoom(_ file: URL, window: NSWindow) async throws {
        let original = try Data(contentsOf: file)
        let geometry = try await PDFReadingDocument(data: original).geometry(4)
        let size = geometry.size
        let center = CGPoint(x: size.width / 2, y: size.height / 2)
        let point = center.applying(geometry.userToPage.inverted())
        let editor = try PDFEditingDocument(data: original)
        let unit = size.width / 100
        let box = CGRect(x: center.x - 6 * unit, y: center.y - 3 * unit, width: 12 * unit, height: 6 * unit)
        var edits = [PDFEdit]()
        for row in 0..<4 {
            for column in 0..<4 {
                let rect = CGRect(x: (CGFloat(column) + 0.5) * size.width / 4,
                                  y: (CGFloat(row) + 0.5) * size.height / 4, width: unit * 3, height: unit * 3)
                edits.append(.init(page: 4, action: .square(rect, width: unit / 2, color: .red)))
            }
        }
        edits.append(.init(page: 4, action: .square(box, width: unit, color: .yellow)))
        try await editor.apply(edits, expected: editor.revision)
        let data = await editor.data
        let host = try mount(data, in: window)
        guard let target = host.document?.page(at: 3) else { throw PDFUnsupported("zoom target") }
        let fitted = (host.bounds.width - 32) / size.width
        host.scaleFactor = fitted
        try Self.center(host, on: target, at: point)
        func marker() async throws -> CGRect? {
            let area = CGRect(x: host.bounds.midX - 30, y: host.bounds.midY - 150, width: 60, height: 300)
            guard let image = try await Self.pixels(window, in: area) else { return nil }
            let scale = CGFloat(image.pixelsWide) / area.width
            var bounds = CGRect.null
            for y in stride(from: 0, to: image.pixelsHigh, by: 2) {
                var hits = 0
                for x in stride(from: 0, to: image.pixelsWide, by: 3) {
                    if let c = image.colorAt(x: x, y: y)?.usingColorSpace(.sRGB),
                       c.redComponent > 0.85, c.greenComponent > 0.65, c.greenComponent - c.blueComponent > 0.40 {
                        hits += 1
                    }
                }
                if hits * 3 >= image.pixelsWide * 3 / 4 {
                    bounds = bounds.union(CGRect(x: 0, y: CGFloat(y) / scale, width: 1, height: 1))
                }
            }
            return bounds.isNull ? nil : bounds
        }
        // Two yellow horizontal strokes span 7% of the fitted page width,
        // including half the stroke width at each end. Measure in view points.
        let fittedHeight = (host.bounds.width - 32) * 0.07
        var initial: CGRect?
        for _ in 0..<80 {
            try await Task.sleep(for: .milliseconds(80))
            if let rect = try await marker(), abs(rect.height - fittedHeight) <= 3 {
                initial = rect
                break
            }
        }
        guard let start = initial else { throw PDFUnsupported("initial zoom marker") }
        var drift: CGFloat = 0
        for step in Array(1...12) + Array((0..<12).reversed()) {
            host.scaleFactor = fitted * (1 + CGFloat(step) / 4)
            try await Task.sleep(for: .milliseconds(120))
            let expected = fittedHeight * (1 + CGFloat(step) / 4)
            func checkMarker() async throws {
                guard let rect = try await marker(), abs(rect.height - expected) <= 3 else {
                    throw PDFUnsupported("missing or stale zoom marker at \(100 + step * 25)%")
                }
                drift = max(drift, abs(rect.midY - start.midY))
                guard drift <= 3 else { throw PDFUnsupported("PDF zoom anchor moved by \(drift) points") }
            }
            try await checkMarker()
            if step == 12 || step == 0 {
                try await Task.sleep(for: .milliseconds(750))
                try await checkMarker()
            }
        }
        print("Dense annotation zoom 100% to 400% and back, maximum vertical drift", drift)
    }

    @MainActor static func verifyBookmark(_ file: URL, window: NSWindow) async throws {
        let original = try Data(contentsOf: file)
        let source = try PDFReadingDocument(data: original)
        guard source.count > 3 else { throw PDFUnsupported("multi-page bookmark sample") }
        let page = source.count - 1
        let geometry = try await source.geometry(page)
        let size = geometry.size
        let previousSize = window.frame.size
        window.setContentSize(CGSize(width: 720, height: 400))
        defer { window.setContentSize(previousSize) }
        let editor = try PDFEditingDocument(data: original)
        let box = CGRect(x: size.width * 0.25, y: size.height * 0.73 - 35, width: size.width * 0.5, height: 70)
        let point = CGPoint(x: box.midX, y: box.midY).applying(geometry.userToPage.inverted())
        try await editor.apply([.init(page: page, action: .square(box, width: 9, color: .yellow))],
                               expected: editor.revision)
        try await editor.organize(.moveEarlier, page: page, expected: editor.revision)
        let bytes = await editor.data
        func openBookmark() throws -> PDFView {
            let host = try mount(bytes, in: window)
            guard let target = host.document?.page(at: page - 2) else { throw PDFUnsupported("moved page") }
            host.scaleFactor = (host.bounds.width - 32) / size.width
            try Self.center(host, on: target, at: point)
            return host
        }
        var host = try openBookmark()
        var reopened = false, resized = false
        for _ in 0..<120 {
            try await Task.sleep(for: .milliseconds(80))
            let area = host.bounds.insetBy(dx: 60, dy: 90)
            guard host.currentPage === host.document?.page(at: page - 2), let pixels = try await Self.pixels(window, in: area) else { continue }
            // Window pixels can be converted through the display profile.
            // Check the two long yellow edges as well as the total coverage.
            var yellow = 0
            var rows = [Int]()
            for y in stride(from: 0, to: pixels.pixelsHigh, by: 5) {
                var row = 0
                for x in stride(from: 0, to: pixels.pixelsWide, by: 5) {
                    if let color = pixels.colorAt(x: x, y: y)?.usingColorSpace(.sRGB),
                       color.redComponent > 0.85, color.greenComponent > 0.65,
                       color.greenComponent - color.blueComponent > 0.40 { row += 1 }
                }
                yellow += row
                if row * 5 > pixels.pixelsWide / 3 { rows.append(y) }
            }
            if yellow > 100, let first = rows.first, let last = rows.last, last - first > 30 {
                if !reopened {
                    reopened = true
                    host = try openBookmark()
                    continue
                }
                if !resized {
                    resized = true
                    window.setContentSize(CGSize(width: 840, height: 400))
                    continue
                }
                func pageScroll(_ view: NSView) -> NSScrollView? {
                    if let scroll = view as? NSScrollView, scroll.contentView.bounds.height > 200,
                       (scroll.documentView?.bounds.height ?? 0) > 1000 { return scroll }
                    for child in view.subviews {
                        if let result = pageScroll(child) { return result }
                    }
                    return nil
                }
                guard let scroll = pageScroll(host) else { throw PDFUnsupported("missing page scroll view") }
                let clip = scroll.contentView
                let start = clip.bounds.origin
                clip.scroll(to: CGPoint(x: start.x, y: start.y + 30))
                scroll.reflectScrolledClipView(clip)
                try await Task.sleep(for: .milliseconds(100))
                guard let target = host.document?.page(at: page - 2), host.currentPage === target else {
                    throw PDFUnsupported("bookmark no longer current")
                }
                let scrolled = host.convert(CGPoint(x: host.bounds.midX, y: host.bounds.midY), to: target)
                guard abs(scrolled.applying(geometry.userToPage).y - box.midY) > 5
                else { throw PDFUnsupported("missing progress after scrolling within a page") }
                print("Visible page point after bookmark, move, reopen, resize and scroll", page, "to", page - 1, "yellow samples", yellow)
                return
            }
        }
        throw PDFUnsupported("bookmark did not reveal the moved page")
    }

    static func verifySignature(_ source: URL, _ signed: URL) async throws {
        let data = try Data(contentsOf: signed)
        let reader = try PDFReadingDocument(data: data)
        guard let item = try await reader.annotations(1).last, item.kind == "Stamp", item.contents == "签名"
        else { throw PDFUnsupported("missing signature annotation") }
        let size = try await reader.geometry(1).size
        let width = size.width * 2
        let original = try await PDFMetalDocument(data: Data(contentsOf: source)).pageImage(page: 1, width: width)
        let updated = try await PDFMetalDocument(data: data).pageImage(page: 1, width: width)
        guard updated.width == original.width, updated.height == original.height,
              updated.bitsPerPixel == 32, original.bitsPerPixel == 32,
              let a = original.dataProvider?.data, let b = updated.dataProvider?.data,
              let left = CFDataGetBytePtr(a), let right = CFDataGetBytePtr(b) else {
            throw PDFUnsupported("signature raster")
        }
        defer { withExtendedLifetime((a, b)) {} }
        let box = item.bounds.applying(.init(scaleX: CGFloat(updated.width) / size.width,
                                             y: CGFloat(updated.height) / size.height)).integral
        var changed = 0
        for y in 0..<updated.height {
            for x in 0..<updated.width {
                let i = y * original.bytesPerRow + 4 * x
                let j = y * updated.bytesPerRow + 4 * x
                if left[i] == right[j], left[i + 1] == right[j + 1],
                   left[i + 2] == right[j + 2], left[i + 3] == right[j + 3] { continue }
                guard box.contains(CGPoint(x: x, y: y)) else { throw PDFUnsupported("signature changed outside its box") }
                changed += 1
            }
        }
        guard changed > 0, CGFloat(changed) < box.width * box.height / 2 else {
            throw PDFUnsupported("missing or opaque signature")
        }
        print("MVG reopened transparent signature", signed.lastPathComponent, changed)
    }

    // PDFReadingCheck writes these four shapes before its final document link.
    static func verifyShapes(_ file: URL) async throws {
        let data = try Data(contentsOf: file)
        let reader = try PDFReadingDocument(data: data)
        for n in 1...reader.count {
            let items = try await reader.annotations(n)
            guard items.suffix(5).map(\.kind) == ["Circle", "Line", "PolyLine", "Polygon", "Link"] else { continue }
            let size = try await reader.geometry(n).size
            let image = try await PDFMetalDocument(data: data).pageImage(page: n, width: 2 * size.width)
            guard let buffer = image.dataProvider?.data else { throw PDFUnsupported("missing shape pixels") }
            let pixels = buffer as Data
            func red(_ x: CGFloat, _ y: CGFloat) -> Bool {
                let cx = Int(x * CGFloat(image.width) / size.width)
                let cy = Int(y * CGFloat(image.height) / size.height)
                guard cx >= 2, cy >= 2, cx + 2 < image.width, cy + 2 < image.height else { return false }
                for row in (cy - 2)...(cy + 2) {
                    for col in (cx - 2)...(cx + 2) {
                        let i = row * image.bytesPerRow + col * 4
                        if pixels[i+2] > 160 && pixels[i+1] < 110 && pixels[i] < 110 { return true }
                    }
                }
                return false
            }
            guard red(80, 82), red(34, 61), red(10, 67), red(150, 39) else {
                throw PDFUnsupported("missing saved shape appearance")
            }
            print("MVG rendered reopened shapes", file.lastPathComponent, n)
            return
        }
        throw PDFUnsupported("missing saved shapes")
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
