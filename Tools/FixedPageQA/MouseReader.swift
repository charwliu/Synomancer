// macOS QA entry point. The real window receives AppKit events, never direct selection calls.
import AppKit
import SwiftUI

@main struct MouseQA: App {
    var body: some Scene {
        Window("EPUB Mouse QA", id: "qa") { MouseReader() }
            .defaultSize(width: 720, height: 930)
    }
}

private struct MouseReader: View {
    @State private var session: EBookSession?
    @State private var status = "Opening…"

    var body: some View {
        GeometryReader { geometry in
            if let session {
                session.readingSurface(acceptsArrows: true, pageMode: true)
                    .onChange(of: session.selection) { _, next in print("SELECT", next as Any) }
                    .onChange(of: session.marks) { _, marks in
                        print("MARKS", marks.map { ($0.color.rawValue, $0.style?.rawValue) })
                    }
            } else {
                Text(status).task {
                    do { try await open(size: geometry.size) }
                    catch { status = error.localizedDescription; print("FAIL", error) }
                }
            }
        }
    }

    private func open(size: CGSize) async throws {
        UserDefaults.standard.set(false, forKey: "readerCloudSyncEnabled")
        guard let file = Bundle.main.url(forResource: "PBRT4", withExtension: "epub") else {
            throw CocoaError(.fileNoSuchFile)
        }
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let library = ReaderLibrary(root: root)
        let book = try await library.importBook(from: file)
        let reader = EBookSession(library: library, readingLease: nil)
        reader.setViewport(size)
        await reader.open(file: file, book: book, edition: nil, initialPosition: nil,
                          appearance: .init(columns: .single), location: { _, _, _ in },
                          restored: nil, external: { _ in })
        guard reader.ready, reader.requiresMetal else { throw CocoaError(.fileReadCorruptFile) }
        try await reader.showPassage("The GetCommandLineArguments() function")
        session = reader
        print("READY", size, reader.pageIndex)
        NSApp.activate(ignoringOtherApps: true)
    }
}
