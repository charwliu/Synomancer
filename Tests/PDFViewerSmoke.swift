#if os(macOS)
import AppKit
@preconcurrency import ScreenCaptureKit
import PDFRenderer
import PDFViewer
import SwiftUI

private struct CommandKey: PreferenceKey {
    static let defaultValue: PDFViewerCommands? = nil
    static func reduce(value: inout PDFViewerCommands?, nextValue: () -> PDFViewerCommands?) {
        value = nextValue() ?? value
    }
}

@MainActor private final class Probe {
    var commands: PDFViewerCommands?
    var spokenPage: Int?
}

@main struct PDFViewerSmoke {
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
        let viewer = PDFViewer(file: file, initialPage: 1, onClose: { _ in })
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 720, height: 800),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let display = NSHostingView(rootView: viewer)
        window.contentView = display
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
        try await verifyLayouts(file, window: window)
        try await verifyComparison(file, window: window)
        try await verifyZoom(file, window: window)
        try await verifyBookmark(file, window: window)
        try await verifyCitation(file, window: window)
    }

    @MainActor static func verifyComparison(_ file: URL, window: NSWindow) async throws {
        let channel = PDFViewerComparison()
        let bytes = try Data(contentsOf: file)
        let access = PDFViewerFileAccess(readEdition: { (bytes, bytes.count) },
                                        write: { _, _, _ in throw PDFUnsupported("unexpected comparison save") })
        var pages = [0, 0]
        func pane(_ index: Int, leader: Int, target: Int?) -> PDFViewer {
            let request = index == leader ? target : nil
            let navigation = PDFViewerNavigation(request: request.map { "sync-\($0)" }, page: request,
                                                 bookmarks: {}) { page, _, _, _ in pages[index] = page ?? 0 }
            return PDFViewer(file: file, access: access, navigation: navigation, onClose: { _ in })
                .displayMode(.constant(.singlePage))
                .hostedInTab(menu: nil, comparison: channel, focused: leader == index)
        }
        func pair(_ leader: Int, _ target: Int?) -> some View {
            HStack {
                pane(0, leader: leader, target: target)
                pane(1, leader: leader, target: target)
            }
        }
        let host = NSHostingView(rootView: pair(0, nil))
        window.contentView = host
        for (leader, target) in [(0, 1), (0, 4), (1, 2)] {
            host.rootView = pair(leader, target)
            for _ in 0..<100 where pages != [target, target] { try await Task.sleep(for: .milliseconds(50)) }
            guard pages == [target, target] else { throw PDFUnsupported("split viewer pages \(pages)") }
        }
        print("Verified two independent panes following page changes in both directions")
    }

    @MainActor static func verifyNarration(_ file: URL, window: NSWindow) async throws {
        let bytes = try Data(contentsOf: file)
        let source = try PDFReadingDocument(data: bytes)
        let access = PDFViewerFileAccess(readEdition: { (bytes, bytes.count) },
                                         write: { _, _, _ in throw PDFUnsupported("unexpected narration save") })
        let page = source.count
        let geometry = try await source.geometry(page)
        let text = try await source.lines(page)
        let regions = text.map { $0.bounds.applying(geometry.userToPage) }
        guard let line = regions.max(by: { $0.width < $1.width }) else { throw PDFUnsupported("no spoken line") }
        let previous = window.frame.size
        window.setContentSize(CGSize(width: 720, height: 400))
        defer { window.setContentSize(previous) }
        var visible: Int?
        let probe = Probe()
        func viewer(_ reading: Bool) -> some View {
            let navigation = PDFViewerNavigation(request: nil, page: nil, bookmarks: {}) { current, _, _, _ in
                visible = current
            }
            return PDFViewer(file: file, access: access, navigation: navigation, onClose: { _ in })
                .narration(.init(playing: reading, paused: false, failure: nil,
                                 highlight: reading ? .init(page: page, regions: [line]) : nil,
                                 start: { _, number, _ in probe.spokenPage = number }, pauseOrResume: {}, stop: {}, retry: {}))
                .backgroundPreferenceValue(PDFViewerCommandsPreference.self) { commands in
                    Color.clear.preference(key: CommandKey.self, value: commands)
                }
                .onPreferenceChange(CommandKey.self) { commands in
                    Task { @MainActor in probe.commands = commands }
                }
        }
        let host = NSHostingView(rootView: viewer(false))
        window.contentView = host
        for _ in 0..<100 where visible == nil { try await Task.sleep(for: .milliseconds(50)) }
        guard visible == 1 else { throw PDFUnsupported("speech initial page") }
        for _ in 0..<100 where probe.commands == nil { try await Task.sleep(for: .milliseconds(50)) }
        guard let commands = probe.commands, commands.editable, !commands.modified, !commands.busy,
              commands.canClose(false), commands[.saveAs] != nil, commands[.exportFlattened] != nil, commands[.save] == nil,
              commands[.undo] == nil, commands[.redo] == nil, commands[.find] != nil,
              commands[.pages] != nil, commands[.readPage] != nil else { throw PDFUnsupported("viewer commands") }
        host.rootView = viewer(true)
        for _ in 0..<100 where visible != page { try await Task.sleep(for: .milliseconds(50)) }
        guard visible == page else { throw PDFUnsupported("speech did not follow page") }
        commands[.readPage]?()
        guard probe.spokenPage == page else { throw PDFUnsupported("stale page command") }
        print("Verified viewer commands on page", page)
        func coloredPixels() async throws -> Int {
            let area = host.bounds.insetBy(dx: 24, dy: 48)
            guard let pixels = try await Self.pixels(window, in: area) else { throw PDFUnsupported("speech window") }
            var count = 0
            for y in stride(from: 0, to: pixels.pixelsHigh, by: 3) {
                for x in stride(from: 0, to: pixels.pixelsWide, by: 3) {
                    if let c = pixels.colorAt(x: x, y: y)?.usingColorSpace(.sRGB),
                       c.redComponent - c.blueComponent > 0.2, c.redComponent > 0.8 { count += 1 }
                }
            }
            return count
        }
        try await Task.sleep(for: .milliseconds(300))
        let active = try await coloredPixels()
        host.rootView = viewer(false)
        try await Task.sleep(for: .milliseconds(200))
        let cleared = try await coloredPixels()
        guard active > cleared + 15, visible == page else { throw PDFUnsupported("speech highlight") }
        print("Narration followed page", page, "and cleared", active - cleared, "highlight samples")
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
        let access = PDFViewerFileAccess(readEdition: { (data, original.count) },
                                        write: { _, _, _ in throw PDFUnsupported("unexpected layout save") })
        var reported: Int?
        func viewer(_ mode: PDFDisplayMode, cover: Bool, request: String? = nil) -> PDFViewer {
            let navigation = PDFViewerNavigation(request: request, page: 4, initialPoint: nil,
                targetPoint: point, bookmarks: {}) { current, _, _, _, _ in reported = current }
            return PDFViewer(file: file, access: access, navigation: navigation, onClose: { _ in })
                .displayMode(.constant(mode)).displaysAsBook(.constant(cover))
        }
        let host = NSHostingView(rootView: viewer(.singlePage, cover: false))
        window.contentView = host
        for _ in 0..<100 where reported == nil { try await Task.sleep(for: .milliseconds(50)) }
        guard reported == 1 else { throw PDFUnsupported("missing single page") }
        for (mode, cover) in [(PDFDisplayMode.twoUp, false), (.twoUp, true), (.twoUpContinuous, false),
                              (.twoUpContinuous, true), (.singlePageContinuous, false), (.singlePage, false)] {
            reported = nil
            host.rootView = viewer(mode, cover: cover, request: "layout-bookmark")
            var found = false
            for _ in 0..<70 {
                try await Task.sleep(for: .milliseconds(60))
                guard reported == 4 else { continue }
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
                if mode.showsSpread ? (cover ? left > right + 30 : right > left + 30) : min(left, right) > 30 {
                    found = true
                    break
                }
            }
            guard found else { throw PDFUnsupported("layout \(mode) cover \(cover) page \(String(describing: reported))") }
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
        let access = PDFViewerFileAccess(readEdition: { (data, original.count) },
                                         write: { _, _, _ in throw PDFUnsupported("unexpected zoom save") })
        let navigation = PDFViewerNavigation(request: nil, page: 4, initialPoint: point,
                                              targetPoint: nil, bookmarks: {}) { _, _, _, _, _ in }
        let host = NSHostingView(rootView: PDFViewer(file: file, initialPage: 4, access: access,
                                                    navigation: navigation, onClose: { _ in }))
        window.contentView = host
        // Find the percentage button between the two equal-width magnifiers.
        // Verify the actual scale independently from the marker height after each press.
        func controls(_ view: NSView) -> [NSButton] {
            let buttons = view.subviews.compactMap { $0 as? NSButton }
            if buttons.count >= 3 {
                for i in 1..<(buttons.count - 1) {
                    let left = buttons[i - 1].frame.width
                    let right = buttons[i + 1].frame.width
                    if left == right, left > 0, buttons[i].frame.width > left * 1.5,
                       buttons[i].frame.width < left * 4 { return Array(buttons[(i - 1)...(i + 1)]) }
                }
            }
            for child in view.subviews {
                let result = controls(child)
                if !result.isEmpty { return result }
            }
            return []
        }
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
        var previous = 0
        for step in Array(1...12) + Array((0..<12).reversed()) {
            let buttons = controls(host)
            guard buttons.count == 3 else { throw PDFUnsupported("zoom controls") }
            buttons[step > previous ? 2 : 0].performClick(nil)
            previous = step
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
        let access = PDFViewerFileAccess(readEdition: { (bytes, original.count) },
                                         write: { _, _, _ in throw PDFUnsupported("unexpected save") })
        var position: Int?
        var received = false
        var scrolled: CGPoint?
        func viewer(_ request: String?, reopening: Bool = false) -> PDFViewer {
            let navigation = PDFViewerNavigation(request: request, page: page, initialPoint: reopening ? point : nil,
                                                 targetPoint: point, bookmarks: {}) { current, count, user, key, visible in
                position = current
                if reopening, user, key == nil, current == page { scrolled = visible }
                if count == source.count, current == page, visible == point,
                   reopening ? !user : (key == "bookmark" && user) { received = true }
            }
            return PDFViewer(file: file, initialPage: reopening ? page : 1, access: access,
                             navigation: navigation, onClose: { _ in })
        }
        var host = NSHostingView(rootView: viewer(nil))
        window.contentView = host
        for _ in 0..<100 where position == nil { try await Task.sleep(for: .milliseconds(60)) }
        guard position == 1 else { throw PDFUnsupported("initial library location") }
        host.rootView = viewer("bookmark")
        var reopened = false
        var resized = false
        for _ in 0..<120 {
            try await Task.sleep(for: .milliseconds(80))
            let area = host.bounds.insetBy(dx: 60, dy: 90)
            guard received, position == page, let pixels = try await Self.pixels(window, in: area) else { continue }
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
                    received = false
                    host = NSHostingView(rootView: viewer(nil, reopening: true))
                    window.contentView = host
                    continue
                }
                if !resized {
                    resized = true
                    received = false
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
                scrolled = nil
                clip.scroll(to: CGPoint(x: start.x, y: start.y + 30))
                scroll.reflectScrolledClipView(clip)
                for _ in 0..<40 where scrolled == nil { try await Task.sleep(for: .milliseconds(50)) }
                guard let scrolled, position == page,
                      abs(scrolled.applying(geometry.userToPage).y - box.midY) > 5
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
