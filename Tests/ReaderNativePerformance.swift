import AppKit
import PDFKit
import SwiftUI
import Synchronization

/// Entry point for the isolated macOS reader benchmark.
@main
@MainActor
struct ReaderNativePerformance {
    private struct Frame {
        let layout: ObjectIdentifier
        let page: Int
        let uptime: TimeInterval
    }

    private struct PDFFrame: Hashable, Sendable {
        let view: ObjectIdentifier
        let page: ObjectIdentifier
    }

    private struct InvalidRun: Error, LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    private static var frame: Frame?
    private static var imageLayout: ObjectIdentifier?
    private static weak var pdfView: ReaderPDFNavigationView?
    private nonisolated static let pdfFrames = Mutex<Set<PDFFrame>>([])
    private static var advancePDF: (() -> Void)?
    private nonisolated static let ocrStarted = DispatchSemaphore(value: 0)

    static func didDraw(_ page: ReaderEPUBPageView) {
        let layout = ObjectIdentifier(page.layout)
        if page.layout.chapter.isFixedPage {
            guard imageLayout == layout else { return }
        } else {
            guard let text = page.layout.logicalRange(onPage: page.index), !text.isEmpty else { return }
        }
        guard frame?.layout != layout || frame?.page != page.index else { return }
        frame = Frame(layout: layout, page: page.index, uptime: ProcessInfo.processInfo.systemUptime)
    }

    static func didDrawImage(in layout: ObjectIdentifier) {
        imageLayout = layout
    }

    static func attachPDF(_ view: ReaderPDFNavigationView, advance: @escaping () -> Void) {
        pdfView = view
        advancePDF = advance
    }

    nonisolated static func didDrawPDFPage(_ page: ObjectIdentifier, in view: ObjectIdentifier) {
        _ = pdfFrames.withLock { $0.insert(PDFFrame(view: view, page: page)) }
    }

    nonisolated static func willRecognizePDFImage() {
        ocrStarted.signal()
    }

    static func main() {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        Task {
            do {
                try await run(Array(CommandLine.arguments.dropFirst()))
                Darwin.exit(EXIT_SUCCESS)
            } catch {
                FileHandle.standardError.write(Data("Reader benchmark: \(error.localizedDescription)\n".utf8))
                Darwin.exit(EXIT_FAILURE)
            }
        }
        app.run()
    }

    private static func run(_ arguments: [String]) async throws {
        guard arguments.count == 3 || arguments.count == 4 else { throw InvalidRun(message: "Invalid arguments") }
        let (mode, root, value) = (arguments[0], URL(fileURLWithPath: arguments[1], isDirectory: true), arguments[2])
        let library = ReaderLibrary(root: root)
        if mode == "seed" {
            let book = try await library.importBook(from: URL(fileURLWithPath: value))
            let file = try await library.file(for: book)
            try validate(book, file: file, branch: arguments.dropFirst(3).first ?? "epub")
            print("seed \(book.id)")
            return
        }
        guard let book = try await library.snapshot().books.first(where: { $0.id == value }) else {
            throw InvalidRun(message: "Seeded book missing")
        }
        let file = try await library.file(for: book)
        if book.format == .pdf {
            switch mode {
            case "open":
                try await measurePDF(file: file, book: book, library: library, turns: try turnCount(arguments))
            case "ocr":
                guard let pages = arguments.dropFirst(3).first.flatMap(Int.init), (1...500).contains(pages) else {
                    throw InvalidRun(message: "Invalid OCR page count")
                }
                try await measureRecognition(file: file, count: pages)
            case "cancel-ocr":
                try await measureRecognitionCancellation(file: file)
            default:
                throw InvalidRun(message: "Unknown PDF benchmark mode")
            }
            return
        }
        guard await ReaderEPUBSession.canOpenNative(file: file, format: book.format) else {
            throw InvalidRun(message: "Book cannot open in the native reader")
        }
        let session = ReaderEPUBSession(library: library, readingLease: nil)
        let window = host(session.readingSurface(acceptsArrows: true, pageMode: true))
        defer { session.stop(); window.orderOut(nil) }
        var appearance = ReaderWebAppearance()
        appearance.pageTurnEffect = .instant
        appearance.columns = .single
        var location: ReaderLocation?
        await session.open(file: file, book: book, edition: nil, initialPosition: nil, appearance: appearance,
                           location: { next, _, _ in location = next }, restored: nil, external: { _ in })
        try await wait(session, for: "first native page") {
            window.displayIfNeeded()
            return location != nil && drawnCurrentPage(session) != nil
        }
        print("ready \(ProcessInfo.processInfo.systemUptime)")
        if mode == "open" {
            for _ in 0..<(try turnCount(arguments)) {
                let previous = location
                let start = ProcessInfo.processInfo.systemUptime
                session.navigate("next", "")
                try await wait(session, for: "page after next-page command") {
                    window.displayIfNeeded()
                    return location != previous && (drawnCurrentPage(session)?.uptime ?? 0) >= start
                }
                print("turn \(ProcessInfo.processInfo.systemUptime - start)")
            }
        } else if mode == "search", let query = arguments.dropFirst(3).first {
            let index = session.textIndex
            try await wait(session, for: "search index") {
                !index.isWorking && index.unitCount > 0 && index.indexedUnits == index.unitCount
            }
            print("indexed \(index.indexedUnits)")
            let start = ProcessInfo.processInfo.systemUptime
            session.search(query)
            try await wait(session, for: "search result") { !index.matches.isEmpty }
            let elapsed = ProcessInfo.processInfo.systemUptime - start
            guard index.matches.first?.match.localizedCaseInsensitiveContains(query) == true else {
                throw InvalidRun(message: "First search result did not contain the query")
            }
            print("search \(elapsed)")
        } else {
            throw InvalidRun(message: "Unknown benchmark mode")
        }
    }

    private static func validate(_ book: ReaderBook, file: URL, branch: String) throws {
        switch branch {
        case "scan-pdf":
            guard book.format == .pdf, let document = PDFDocument(url: file), document.pageCount == 500,
                  let page = document.page(at: 0), (page.string ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            else { throw InvalidRun(message: "The OCR fixture must be a 500-page scan without a text layer") }
        case "epub", "fixed-images":
            guard book.format == .epub else { throw InvalidRun(message: "Imported file is not EPUB") }
            if branch == "fixed-images", try ReaderEPUBPackage(file: file).layout != "pre-paginated" {
                throw InvalidRun(message: "The image fixture is not a fixed-layout EPUB")
            }
        case "mobi6", "kf8":
            let kindle = try ReaderKindleFile(file: file)
            guard kindle.usesKF8 == (branch == "kf8"),
                  book.format == (file.pathExtension == "azw3" ? .azw3 : .mobi)
            else { throw InvalidRun(message: "Imported file does not match expected Kindle branch") }
        default:
            throw InvalidRun(message: "Unknown fixture branch")
        }
    }

    private static func host<Content: View>(_ content: Content) -> NSWindow {
        let window = NSWindow(contentRect: CGRect(x: 120, y: 120, width: 940, height: 690),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = NSHostingView(rootView: content)
        window.orderBack(nil)
        return window
    }

    private static func turnCount(_ arguments: [String]) throws -> Int {
        guard let turns = Int(arguments.count == 4 ? arguments[3] : "1"), (1...30).contains(turns) else {
            throw InvalidRun(message: "Invalid number of page turns")
        }
        return turns
    }

    private static func measurePDF(file: URL, book: ReaderBook, library: ReaderLibrary, turns: Int) async throws {
        var currentPage: Int?
        let window = host(ReaderPDFView(file: file, book: book, jump: nil, library: library, onLocation: { location, _, _ in
            currentPage = location.pageIndex
        }))
        defer { window.orderOut(nil) }

        func ready(_ index: Int) -> Bool {
            window.displayIfNeeded()
            guard currentPage == index, let pdfView, !pdfView.isRestoringReadingPage,
                  let document = pdfView.document, let page = pdfView.currentPage,
                  document.index(for: page) == index else { return false }
            let frame = PDFFrame(view: ObjectIdentifier(pdfView), page: ObjectIdentifier(page))
            return pdfFrames.withLock { $0.contains(frame) }
        }

        try await wait(for: "visible PDF page 1") { ready(0) }
        print("ready \(ProcessInfo.processInfo.systemUptime)")
        for index in 1...turns {
            guard let advancePDF else { throw InvalidRun(message: "Missing native PDF page-turn command") }
            let start = ProcessInfo.processInfo.systemUptime
            advancePDF()
            try await wait(for: "visible PDF page \(index + 1)") { ready(index) }
            print("turn \(ProcessInfo.processInfo.systemUptime - start)")
        }
    }

    private nonisolated static func scannedPage(_ index: Int) -> ReaderPDFRecognitionTarget {
        .init(pageID: ReaderPDFAnchor.originalID(at: index), index: index, region: nil)
    }

    private static func measureRecognition(file: URL, count: Int) async throws {
        try await Task.detached(priority: .utility) {
            let profile = ReaderPDFRecognition.profile(for: ["en-US"])
            let start = ProcessInfo.processInfo.systemUptime
            for index in 0..<count {
                let lines = try autoreleasepool {
                    try ReaderPDFRecognition.recognize(source: file, target: scannedPage(index), profile: profile)
                }
                guard lines.contains(where: { $0.text.localizedCaseInsensitiveContains("reading room") }) else {
                    throw InvalidRun(message: "Expected OCR text is missing on scanned page \(index + 1)")
                }
            }
            print("ocr \(ProcessInfo.processInfo.systemUptime - start)")
            print("ocr_pages \(count)")
        }.value
    }

    private static func measureRecognitionCancellation(file: URL) async throws {
        let worker = Task.detached(priority: .utility) {
            try ReaderPDFRecognition.recognize(source: file, target: scannedPage(0), languages: ["en-US"])
        }
        let started = await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                continuation.resume(returning: ocrStarted.wait(timeout: .now() + 10) == .success)
            }
        }
        guard started else {
            worker.cancel()
            throw InvalidRun(message: "OCR did not reach the Vision request")
        }
        let start = ProcessInfo.processInfo.systemUptime
        worker.cancel()
        do {
            _ = try await worker.value
            throw InvalidRun(message: "OCR finished without acknowledging cancellation")
        } catch is CancellationError {
            print("ocr_cancel \(ProcessInfo.processInfo.systemUptime - start)")
        }
    }

    private static func drawnCurrentPage(_ session: ReaderEPUBSession) -> Frame? {
        guard session.ready, let layout = session.layout, let frame,
              frame.layout == ObjectIdentifier(layout), frame.page == session.pageIndex else { return nil }
        return frame
    }

    private static func wait(_ session: ReaderEPUBSession? = nil, for label: String, until condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(45)
        repeat {
            if let error = session?.error ?? session?.textIndex.error { throw InvalidRun(message: error) }
            if condition() { return }
            try await Task.sleep(for: .milliseconds(1))
        } while ContinuousClock.now < deadline
        throw InvalidRun(message: "Timed out waiting for \(label)")
    }
}
