
// Inject into EBookReadingSurface.swift in a disposable Release build only.
@MainActor
struct TurnSelectionQA: App {
    #if os(macOS)
    @NSApplicationDelegateAdaptor(TurnSelectionWindow.self) var delegate
    #endif
    var body: some Scene {
        #if os(macOS)
        SwiftUI.Settings { EmptyView() }
        #else
        WindowGroup { TurnSelectionRun() }
        #endif
    }
}

#if os(macOS)
@MainActor
final class TurnSelectionWindow: NSObject, NSApplicationDelegate {
    var window: NSWindow?
    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
        let host = NSHostingController(rootView: TurnSelectionRun().environment(\.scenePhase, .active))
        let window = NSWindow(contentViewController: host)
        window.setContentSize(NSSize(width: 920, height: 830))
        window.center()
        self.window = window
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }
}
#endif

@MainActor
private struct TurnSelectionRun: View {
    @State private var session: EBookSession?
    var body: some View {
        ZStack {
            if let session { session.readingSurface(acceptsArrows: true) }
            else { ProgressView() }
        }
        .frame(minWidth: 700, minHeight: 600)
        .task {
            do { try await run(); print("DRAG_OK"); exit(0) }
            catch { print("DRAG_FAIL", error); exit(1) }
        }
    }

    func run() async throws {
        #if os(iOS)
        UIApplication.shared.isIdleTimerDisabled = true
        let file = URL.documentsDirectory.appending(path: "book.epub")
        #else
        NSApp.activate(ignoringOtherApps: true)
        guard CommandLine.arguments.count > 1 else { throw CocoaError(.fileNoSuchFile) }
        let file = URL(fileURLWithPath: CommandLine.arguments[1]).appending(path: "book.epub")
        #endif
        UserDefaults.standard.set(false, forKey: "readerCloudSyncEnabled")
        let base = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: base) }
        let library = ReaderLibrary(root: base)
        let book = try await library.importBook(from: file)
        let package = try EPUBPackage.openReflow(file: file, format: .epub)
        guard let i = package.spine.firstIndex(where: { $0.resource.reference?.path.hasSuffix("ch07.xhtml") == true }),
              let start = EBookAnchor.location(in: try package.chapter(at: i), range: 0..<0, revision: book.id,
                 spineID: package.spine[i].resource.id, sectionCount: package.spine.count) else { throw CocoaError(.fileReadCorruptFile) }
        let reader = EBookSession(library: library, readingLease: nil)
        defer { reader.stop() }
        session = reader
        try await Task.sleep(for: .milliseconds(350))
        print("OPEN_START", CACurrentMediaTime())
        await reader.open(file: file, book: book, edition: nil, initialPosition: start,
                          appearance: .init(flow: .paginated, columns: .single),
                          location: { _,_,_ in }, restored: nil, external: { _ in })
        print("READY", reader.ready, reader.error ?? "-", reader.pageIndex)
        try await TurnSample.wait(reader)
        print("FIRST_READY", TurnSample.published)
        #if os(macOS)
        if CommandLine.arguments.contains("--reflow") {
            reader.navigate("next", "")
            try await Task.sleep(for: .milliseconds(250))
            guard let location = reader.layout?.logicalRange(onPage: reader.pageIndex)?.lowerBound,
                  let window = NSApp.keyWindow else { throw CocoaError(.fileReadUnknown) }
            let startTime = CACurrentMediaTime()
            for width in [970, 990, 1060] {
                window.setContentSize(NSSize(width: width, height: 830))
                try await Task.sleep(for: .milliseconds(30))
            }
            var settings = ReaderWebAppearance(flow: .paginated, columns: .double)
            settings.textSize += 2
            reader.applyAppearance(settings)
            let deadline = CACurrentMediaTime() + 12
            while CACurrentMediaTime() < deadline {
                if let layout = reader.layout, layout.configuration.viewport.width == 1060,
                   layout.configuration.appearance.textSize == settings.textSize, layout.configuration.columnCount == 2,
                   layout.logicalRange(onPage: reader.pageIndex)?.contains(location) == true { break }
                try await Task.sleep(for: .milliseconds(10))
            }
            guard CACurrentMediaTime() < deadline else { throw CocoaError(.fileReadUnknown) }
            print("REFLOW_READY", location, CACurrentMediaTime() - startTime, CACurrentMediaTime())
            try await Task.sleep(for: .milliseconds(2400))
            return
        }
        #endif
        var n = 0
        for _ in 0..<12 {
            if n == 3 { break }
            n += 1
            TurnSample.skip = n == 2
            let last = reader.pageIndex
            TurnSample.page = -1
            reader.navigate("next", "")
            try await TurnSample.wait(reader)
            guard reader.pageIndex == last + 1, let layout = reader.layout, layout.chapter.spineIndex == i else {
                print("page", last, reader.pageIndex); throw CocoaError(.fileReadUnknown)
            }
            guard let range = layout.logicalRange(onPage: reader.pageIndex), range.count > 128 else {
                print("SKIP illustration", reader.pageIndex)
                n -= 1
                continue
            }
            let at = TurnSample.published
            for delay in (n == 2 ? [0] : [0, 5, 15]) {
                let remaining = at + Double(delay) - CACurrentMediaTime()
                if remaining > 0 { try await Task.sleep(for: .seconds(remaining)) }
                try await TurnSample.drag(reader, layout, range, delay: delay)
            }
        }
        #if os(macOS)
        let deadline = CACurrentMediaTime() + 45
        while !TurnSample.indexDone && CACurrentMediaTime() < deadline {
            try await Task.sleep(for: .milliseconds(100))
        }
        guard TurnSample.indexDone, (reader.ebookPageCount ?? 0) > 0 else { throw CocoaError(.fileReadUnknown) }
        #endif
        guard n == 3 else { throw CocoaError(.fileReadUnknown) }
    }
}

@MainActor
enum TurnSample {
    static var indexDone = false
    static var skip = false
    static var page = -1
    static var published = 0.0
    static var times = [Double]()
    static var costs = [Double]()
    static var active = false
    static var previous: Range<Int>?
    static func painted(_ range: Range<Int>, since: Double) {
        guard active, previous != range else { return }
        previous = range
        let now = CACurrentMediaTime()
        times.append(now)
        costs.append((now - since) * 1000)
    }
    static func wait(_ reader: EBookSession) async throws {
        let start = CACurrentMediaTime()
        while page != reader.pageIndex || !reader.ready {
            guard CACurrentMediaTime() - start < 12 else { throw CocoaError(.fileReadUnknown) }
            try await Task.sleep(for: .milliseconds(1))
        }
    }
    static func drag(_ reader: EBookSession, _ layout: EBookLayout, _ range: Range<Int>, delay: Int) async throws {
        #if os(macOS)
        guard let window = NSApp.keyWindow, NSApp.isActive else { throw CocoaError(.userCancelled) }
        var lastPoint = CGPoint.zero
        func post(_ type: NSEvent.EventType, _ point: CGPoint) {
            let local = CGPoint(x: point.x, y: window.contentLayoutRect.height - point.y)
            if let event = NSEvent.mouseEvent(with: type, location: local, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
                eventNumber: 0, clickCount: 1, pressure: 1) {
                NSApp.postEvent(event, atStart: false)
            }
            lastPoint = point
        }
        #else
        let clock = EBookSelectionClock()
        #endif
        let index = reader.pageIndex
        let start = CACurrentMediaTime()
        times = []; costs = []; previous = nil; active = true
        var hits = 0, updates = 0
        var mainGaps = [Double]()
        var last = start
        #if os(macOS)
        guard let rect = layout.selectionRects(for: range, onPage: index).first else { throw CocoaError(.fileReadUnknown) }
        post(.leftMouseDown, CGPoint(x: rect.minX + 1, y: rect.minY + rect.height / 2))
        #else
        reader.beginSpineSelection(range.lowerBound..<(range.lowerBound + 1), on: layout)
        #endif
        while CACurrentMediaTime() - start < 1.2 {
            let now = CACurrentMediaTime()
            mainGaps.append((now - last) * 1000)
            last = now
            let progress = (now - start) / 1.2
            let end = range.lowerBound + 2 + Int(Double(range.count - 3) * progress)
            #if os(macOS)
            if let rect = layout.selectionRects(for: end..<(end + 1), onPage: index).first {
                post(.leftMouseDragged, CGPoint(x: rect.minX + rect.width / 2, y: rect.minY + rect.height / 2))
                hits += 1
            }
            #else
            clock.submit {
                updates += 1
                if let rect = layout.selectionRects(for: end..<(end + 1), onPage: index).first,
                   let hit = layout.hit(at: .init(x: rect.minX + rect.width / 2, y: rect.minY + rect.height / 2), onPage: index) {
                    reader.extendSpineSelection(to: hit.logicalOffset, on: layout)
                    hits += 1
                } else { reader.extendSpineSelection(to: end, on: layout) }
            }
            #endif
            try await Task.sleep(for: .milliseconds(4))
        }
        #if os(macOS)
        post(.leftMouseUp, lastPoint)
        updates = times.count
        #else
        clock.finish(cancelled: false)
        #endif
        try await Task.sleep(for: .milliseconds(35))
        active = false
        guard times.count > 10, hits > 5, reader.pageIndex == index, reader.selection?.isEmpty == false else {
            print("insufficient", times.count, hits, updates); throw CocoaError(.fileReadUnknown)
        }
        let gaps = zip(times, times.dropFirst()).map { ($1 - $0) * 1000 }.sorted()
        func ms(_ x: Double) -> String { String(format: "%.2f", x) }
        print("DRAG", index, delay, "skip", skip, "start", ms((start-published)*1000), "first", ms((times[0]-start)*1000),
              "canvas", times.count, "hits", hits, "updates", updates, "p95", ms(gaps[gaps.count*95/100]),
              "max", ms(gaps.last!), "main", ms(mainGaps.max()!), "paint", ms(costs.max()!))
        reader.dismissSelection()
    }
}
