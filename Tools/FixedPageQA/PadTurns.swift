import SwiftUI
import Metal

struct PadTurns: App {
    var body: some Scene { WindowGroup { PadTurnRoot() } }
}

@MainActor private struct PadTurnRoot: View {
    @State private var session: EBookSession?

    var body: some View {
        GeometryReader { geometry in
            ZStack {
                Color.white
                if let session { session.readingSurface(acceptsArrows: true) }
            }
            .task {
                do {
                    try await run(geometry.size)
                    print("FINISHED")
                    exit(0)
                } catch {
                    print("FAIL", error)
                    exit(1)
                }
            }
        }
    }

    func run(_ size: CGSize) async throws {
        UIApplication.shared.isIdleTimerDisabled = true
        guard let input = CommandLine.arguments.last?.split(separator: ":"),
              input.count == 2, let section = Int(input[1]) else { throw CocoaError(.fileReadUnknown) }
        let file = URL.cachesDirectory.appending(path: "TurnBooks").appending(path: String(input[0]))
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let library = ReaderLibrary(root: root.appendingPathComponent("Library"))
        let book = try await library.importBook(from: file)
        let reader = EBookSession(library: library, readingLease: nil)
        defer { reader.stop() }
        reader.setViewport(size)
        var settings = ReaderWebAppearance(columns: .single)
        settings.pageTurnEffect = .curl
        await reader.open(file: file, book: book, edition: nil, initialPosition: nil, appearance: settings,
                          location: { _, _, _ in }, restored: nil, external: { _ in })
        guard reader.ready else { throw CocoaError(.fileReadCorruptFile) }
        session = reader
        try await Task.sleep(for: .milliseconds(450))
        try await reader.kindleProbe(section: section)
        try await Task.sleep(for: .seconds(1))
        guard let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first,
              let layout = reader.layout, layout.chapter.spineIndex == section, layout.pages.count > 1
        else { throw CocoaError(.fileReadUnknown) }
        print("SIZE", size, layout.pages.count)
        for right in [true, false] {
            reader.turnWithArrow(right)
            try await Task.sleep(for: .milliseconds(700))
        }
        print("SCREEN", scene.screen.maximumFramesPerSecond, footprint())
        for index in 0..<8 {
            print("ARROW", index, CACurrentMediaTime(), footprint())
            reader.turnWithArrow(index.isMultiple(of: 2))
            print("DISPATCH", CACurrentMediaTime())
            for _ in 0..<22 {
                try await Task.sleep(for: .milliseconds(20))
                print("MEM", footprint())
            }
            guard reader.pageIndex == (index.isMultiple(of: 2) ? 1 : 0),
                  reader.layout?.chapter.spineIndex == section else { throw CocoaError(.fileReadUnknown) }
        }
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
