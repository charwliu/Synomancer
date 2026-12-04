import AppKit
import SwiftUI

/// Entry point for the isolated macOS reader benchmark.
@main
@MainActor
struct ReaderNativePerformance {
    private struct Frame {
        let layout: ObjectIdentifier
        let page: Int
        let uptime: TimeInterval
    }

    private struct InvalidRun: Error, LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    private static var frame: Frame?

    static func didDraw(_ page: ReaderEPUBPageView) {
        guard let text = page.layout.logicalRange(onPage: page.index), !text.isEmpty else { return }
        let layout = ObjectIdentifier(page.layout)
        guard frame?.layout != layout || frame?.page != page.index else { return }
        frame = Frame(layout: layout, page: page.index, uptime: ProcessInfo.processInfo.systemUptime)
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
            if let branch = arguments.dropFirst(3).first, branch != "epub" {
                let kindle = try ReaderKindleFile(file: file)
                guard kindle.usesKF8 == (branch == "kf8"),
                      book.format == (file.pathExtension == "azw3" ? .azw3 : .mobi)
                else { throw InvalidRun(message: "Imported file does not match expected Kindle branch") }
            } else if book.format != .epub {
                throw InvalidRun(message: "Imported file is not EPUB")
            }
            print("seed \(book.id)")
            return
        }
        guard let book = try await library.snapshot().books.first(where: { $0.id == value }) else {
            throw InvalidRun(message: "Seeded book missing")
        }
        let file = try await library.file(for: book)
        guard await ReaderEPUBSession.canOpenNative(file: file, format: book.format) else {
            throw InvalidRun(message: "Book cannot open in the native reader")
        }
        let session = ReaderEPUBSession(library: library, readingLease: nil)
        let window = NSWindow(contentRect: CGRect(x: 120, y: 120, width: 940, height: 690),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = NSHostingView(rootView: session.readingSurface(acceptsArrows: true, pageMode: true))
        window.orderBack(nil)
        defer { session.stop(); window.orderOut(nil) }
        var appearance = ReaderWebAppearance()
        appearance.pageTurnEffect = .instant
        var location: ReaderLocation?
        await session.open(file: file, book: book, edition: nil, initialPosition: nil, appearance: appearance,
                           location: { next, _, _ in location = next }, restored: nil, external: { _ in })
        try await wait(session, for: "first native page") {
            window.displayIfNeeded()
            return location != nil && drawnCurrentPage(session) != nil
        }
        guard let opening = location, let firstDraw = drawnCurrentPage(session) else {
            throw InvalidRun(message: "Missing first page")
        }
        print("ready \(firstDraw.uptime)")
        if mode == "open" {
            let start = ProcessInfo.processInfo.systemUptime
            session.navigate("next", "")
            try await wait(session, for: "page after next-page command") {
                window.displayIfNeeded()
                return location != opening && (drawnCurrentPage(session)?.uptime ?? 0) >= start
            }
            guard let next = drawnCurrentPage(session) else { throw InvalidRun(message: "Missing next page") }
            print("turn \(next.uptime - start)")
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

    private static func drawnCurrentPage(_ session: ReaderEPUBSession) -> Frame? {
        guard session.ready, let layout = session.layout, let frame,
              frame.layout == ObjectIdentifier(layout), frame.page == session.pageIndex else { return nil }
        return frame
    }

    private static func wait(_ session: ReaderEPUBSession, for label: String, until condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(45)
        repeat {
            if let error = session.error ?? session.textIndex.error { throw InvalidRun(message: error) }
            if condition() { return }
            try await Task.sleep(for: .milliseconds(1))
        } while ContinuousClock.now < deadline
        throw InvalidRun(message: "Timed out waiting for \(label)")
    }
}
