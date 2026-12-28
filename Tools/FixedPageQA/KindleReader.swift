import AppKit
import SwiftUI
import ScreenCaptureKit
import Metal

@main @MainActor struct KindleQA {
    static func main() {
        let app = NSApplication.shared
        app.setActivationPolicy(.regular)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 760, height: 900),
                              styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.title = "Kindle QA"
        if ProcessInfo.processInfo.environment["TURN_HZ"] != nil {
            // Ignore unrelated hardware input in this automated window only.
            window.ignoresMouseEvents = true
            _ = NSEvent.addLocalMonitorForEvents(matching: [.scrollWheel, .keyDown, .leftMouseDown]) {
                $0.window === window ? nil : $0
            }
        }
        window.contentView = NSHostingView(rootView: KindleReader().environment(\.scenePhase, .active).frame(width: 760, height: 900))
        window.center()
        if let hz = ProcessInfo.processInfo.environment["TURN_HZ"].flatMap(Int.init),
           let screen = NSScreen.screens.first(where: { $0.maximumFramesPerSecond == hz }) {
            window.setFrameOrigin(CGPoint(x: screen.frame.midX - 380, y: screen.frame.midY - 450))
        }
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
        let book = try await library.importBook(from: file)
        print("BOOK", book.format, size)
        guard book.format == .epub || book.epubRevisionID == nil else { throw CocoaError(.fileReadCorruptFile) }
        let unsupported = EBookSession(library: library, readingLease: nil, metalAvailable: { false })
        await unsupported.open(file: file, book: book, edition: nil, initialPosition: nil, appearance: .init(),
                               location: { _, _, _ in }, restored: nil, external: { _ in })
        guard !unsupported.ready, unsupported.layout == nil, unsupported.error?.contains("Metal") == true else {
            throw CocoaError(.fileReadCorruptFile)
        }
        unsupported.stop()
        print("NO_METAL rejected")
        let reader = EBookSession(library: library, readingLease: nil)
        defer { reader.stop() }
        reader.setViewport(size)
        var settings = ReaderWebAppearance(columns: .single)
        settings.pageTurnEffect = env["TURN_HZ"] == nil ? .instant : .curl
        await reader.open(file: file, book: book, edition: nil, initialPosition: nil, appearance: settings,
                          location: { _, _, _ in }, restored: nil, external: { _ in })
        if let error = reader.error { print("OPEN", error) }
        guard reader.ready else { throw CocoaError(.fileReadUnknown) }
        session = reader
        NSApp.activate(ignoringOtherApps: true)
        let content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true)
        guard let window = content.windows.first(where: { $0.owningApplication?.processID == getpid() && $0.title == "Kindle QA" }) else { throw CocoaError(.fileNoSuchFile) }
        let filter = SCContentFilter(desktopIndependentWindow: window)
        let config = SCStreamConfiguration()
        config.width = Int(window.frame.width * CGFloat(filter.pointPixelScale))
        config.height = Int(window.frame.height * CGFloat(filter.pointPixelScale))
        config.showsCursor = false
        config.ignoreShadowsSingleWindow = true
        func capture() async throws -> CGImage {
            try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
        }
        func save(_ frame: CGImage, _ name: String) throws {
            guard let png = NSBitmapImageRep(cgImage: frame).representation(using: .png, properties: [:]) else {
                throw CocoaError(.fileWriteUnknown)
            }
            try png.write(to: folder.appending(path: name + ".png"))
        }
        var references = [[UInt8]]()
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
            if step == 0 { print("METAL", reader.requiresMetal) }
            let frame = try await capture()
            try save(frame, "page-\(step)")
            if step == 1 || step == 2 { references.append(try samples(frame)) }
        }
        guard references.count == 2, references[0] != references[1],
              references.allSatisfy({ $0.filter { $0 < 160 }.count > 40 }) else {
            print("EMPTY OR IDENTICAL PAGES")
            throw CocoaError(.fileReadCorruptFile)
        }
        if let hz = env["TURN_HZ"].flatMap(Int.init) {
            guard NSApp.windows.first(where: { $0.title == "Kindle QA" })?.screen?.maximumFramesPerSecond == hz
            else { throw CocoaError(.fileReadUnknown) }
            config.minimumFrameInterval = CMTime(value: 1, timescale: 120)
            config.pixelFormat = kCVPixelFormatType_32BGRA
            config.queueDepth = 5
            let observer = TurnObserver()
            let stream = SCStream(filter: filter, configuration: config, delegate: nil)
            try stream.addStreamOutput(observer, type: .screen, sampleHandlerQueue: DispatchQueue(label: "turn.capture"))
            try await stream.startCapture()
            try await Task.sleep(for: .milliseconds(400))
            print("SCREEN", hz, footprint())
            for turn in 0..<8 {
                print("ARROW", turn, CACurrentMediaTime(), footprint())
                reader.turnWithArrow(turn.isMultiple(of: 2))
                print("DISPATCH", CACurrentMediaTime())
                for _ in 0..<22 {
                    try await Task.sleep(for: .milliseconds(20))
                    print("MEM", footprint())
                }
                guard reader.pageIndex == (turn.isMultiple(of: 2) ? 1 : 0),
                      try samples(await capture()) == references[1 - turn % 2] else { throw CocoaError(.fileReadUnknown) }
            }
            try await stream.stopCapture()
            return
        }
        guard let layout = reader.layout, let range = layout.logicalRange(onPage: reader.pageIndex),
              range.count > 80 else { throw CocoaError(.fileReadUnknown) }
        let start = range.lowerBound + range.count / 3
        reader.beginSpineSelection(start..<start + 2, on: layout)
        for length in stride(from: 4, through: 32, by: 2) {
            reader.extendSpineSelection(to: start + length, on: layout)
            try await Task.sleep(for: .milliseconds(25))
            guard reader.selectionRange(in: layout) == start..<start + length else {
                throw CocoaError(.fileReadCorruptFile)
            }
        }
        try await Task.sleep(for: .milliseconds(300))
        try save(try await capture(), "drag")
        reader.cancelSpineSelection()
        try await Task.sleep(for: .milliseconds(300))
        try save(try await capture(), "clear")
        let device = MTLCreateSystemDefaultDevice()
        let initial = footprint()
        var peak = initial
        let stress = env["KINDLE_STRESS"] == "1"
        print("BASE", initial, device?.currentAllocatedSize ?? 0)
        for turn in 0..<(stress ? 40 : 8) {
            let startTime = CACurrentMediaTime()
            reader.turnWithArrow(turn.isMultiple(of: 2))
            if stress {
                try await Task.sleep(for: .milliseconds(160))
                guard reader.pageIndex == (turn.isMultiple(of: 2) ? 1 : 0) else { throw CocoaError(.fileReadUnknown) }
                let current = footprint()
                peak = max(peak, current)
                print("SAMPLE", turn, reader.pageIndex, current, device?.currentAllocatedSize ?? 0)
                continue
            }
            let expected = references[1 - turn % 2]
            var attempts = 0
            while true {
                let actual = try samples(await capture())
                let elapsed = (CACurrentMediaTime() - startTime) * 1000
                peak = max(peak, footprint())
                attempts += 1
                guard actual.count == expected.count, elapsed < 3000 else { throw CocoaError(.fileReadUnknown) }
                if actual == expected {
                    print("TURN", turn, elapsed, attempts, footprint(), device?.currentAllocatedSize ?? 0)
                    break
                }
            }
            try await Task.sleep(for: .milliseconds(120))
        }
        print("MEMORY", initial, peak, footprint())
        reader.select(start..<start + 32, on: layout)
        reader.addTextMark(color: .green)
        reader.dismissSelection()
        try await Task.sleep(for: .milliseconds(600))
        guard let mark = reader.marks.first, mark.color == .green else { throw CocoaError(.fileWriteUnknown) }
        try save(try await capture(), "green")
        reader.removeTextMark(mark)
        try await Task.sleep(for: .milliseconds(600))
        try save(try await capture(), "removed")
    }

    // Compare the window's content at fixed pixel positions, ignoring the title bar.
    private func samples(_ image: CGImage) throws -> [UInt8] {
        guard image.bitsPerPixel == 32, let data = image.dataProvider?.data,
              let bytes = CFDataGetBytePtr(data) else { throw CocoaError(.fileReadUnknown) }
        var values = [UInt8]()
        for y in stride(from: image.height / 10, to: image.height, by: 17) {
            for x in stride(from: 0, to: image.width, by: 17) {
                values.append(bytes[y * image.bytesPerRow + x * 4 + 1])
            }
        }
        return values
    }
}

private func footprint() -> Int {
    var info = task_vm_info_data_t()
    var count = mach_msg_type_number_t(MemoryLayout.size(ofValue: info) / MemoryLayout<integer_t>.size)
    let result = withUnsafeMutablePointer(to: &info) { pointer in
        pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
            task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
        }
    }
    return result == KERN_SUCCESS ? Int(info.phys_footprint) : 0
}

private final class TurnObserver: NSObject, SCStreamOutput {
    nonisolated func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer,
                            of type: SCStreamOutputType) {
        guard let buffer = sampleBuffer.imageBuffer, CVPixelBufferLockBaseAddress(buffer, .readOnly) == kCVReturnSuccess else { return }
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        guard let bytes = CVPixelBufferGetBaseAddress(buffer)?.assumingMemoryBound(to: UInt8.self) else { return }
        var hash: UInt64 = 0
        let row = CVPixelBufferGetBytesPerRow(buffer)
        for y in stride(from: 90, to: CVPixelBufferGetHeight(buffer) - 50, by: 23) {
            for x in stride(from: 40, to: CVPixelBufferGetWidth(buffer) - 40, by: 19) {
                hash = hash &* 31 &+ UInt64(bytes[y * row + x * 4 + 1])
            }
        }
        print("CONTENT", sampleBuffer.presentationTimeStamp.seconds, hash)
    }
}
