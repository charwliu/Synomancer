#if os(iOS)
import FileProvider
import QuickLook
import SwiftUI
import UniformTypeIdentifiers

@MainActor
enum MyFilesLocation {
    private static var registration: Task<Void, Error>?

    static func register() async throws {
        if let registration { return try await registration.value }
        let task = Task {
            if try await !NSFileProviderManager.domains().contains(where: { $0.identifier == MyFilesStore.domainID }) {
                try await NSFileProviderManager.add(MyFilesStore.domain)
            }
        }
        registration = task
        do {
            try await task.value
        } catch {
            registration = nil
            throw error
        }
    }

    static func signal(_ parent: String) async throws {
        try await register()
        guard let manager = NSFileProviderManager(for: MyFilesStore.domain) else {
            throw NSFileProviderError(.providerNotFound)
        }
        try await manager.signalEnumerator(for: .workingSet)
        try await manager.signalEnumerator(for: NSFileProviderItemIdentifier(parent))
    }
}

struct MyFilesView: View {
    private let parent: String
    private let title: String
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @State private var entries: [MyFilesEntry] = []
    @State private var importing = false
    @State private var creatingFolder = false
    @State private var folderName = ""
    @State private var busy = false
    @State private var preview: URL?
    @State private var errorMessage: String?

    init(parent: String = MyFilesStore.rootID, title: String = String(localized: "My Files")) {
        self.parent = parent
        self.title = title
    }

    var body: some View {
        List(entries) { entry in
            if entry.isFolder {
                NavigationLink {
                    MyFilesView(parent: entry.id, title: entry.name)
                } label: {
                    Label(entry.name, systemImage: "folder")
                }
            } else {
                Button { open(entry) } label: {
                    Label(entry.name, systemImage: "doc")
                }
            }
        }
        .overlay {
            if entries.isEmpty {
                ContentUnavailableView("No Files", systemImage: "folder")
            }
        }
        .navigationTitle(title)
        .toolbar {
            if parent == MyFilesStore.rootID {
                ToolbarItem(placement: .cancellationAction) { Button("Done") { dismiss() } }
            }
            ToolbarItem(placement: .primaryAction) {
                Menu {
                    Button("Import Files", systemImage: "square.and.arrow.down") { importing = true }
                    Button("New Folder", systemImage: "folder.badge.plus") {
                        folderName = ""
                        creatingFolder = true
                    }
                } label: {
                    Label("Add", systemImage: "plus")
                }
                .disabled(busy)
            }
        }
        .alert("New Folder", isPresented: $creatingFolder) {
            TextField("Name", text: $folderName)
            Button("Cancel", role: .cancel) {}
            Button("Create") {
                let name = folderName
                write {
                    _ = try MyFilesStore().put(parent: parent, name: name, folder: true, contents: nil)
                }
            }
        }
        .alert("My Files", isPresented: Binding(get: { errorMessage != nil }, set: { if !$0 { errorMessage = nil } })) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(errorMessage ?? "")
        }
        .fileImporter(isPresented: $importing, allowedContentTypes: [.item], allowsMultipleSelection: true) { result in
            write {
                for url in try result.get() {
                    let scoped = url.startAccessingSecurityScopedResource()
                    defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                    let store = try MyFilesStore()
                    var coordinationError: NSError?
                    var result: Result<MyFilesEntry, Error>?
                    NSFileCoordinator().coordinate(readingItemAt: url, options: [], error: &coordinationError) { source in
                        result = Result {
                            try store.put(parent: parent, name: url.lastPathComponent, folder: false, contents: source)
                        }
                    }
                    if let coordinationError { throw coordinationError }
                    guard let result else { throw CocoaError(.fileReadUnknown) }
                    _ = try result.get()
                }
            }
        }
        .quickLookPreview($preview)
        .onChange(of: preview) { previous, _ in
            if let previous { try? FileManager.default.removeItem(at: previous.deletingLastPathComponent()) }
        }
        .task(id: scenePhase) {
            guard scenePhase == .active else { return }
            repeat {
                do { try refresh() } catch {
                    errorMessage = error.localizedDescription
                    return
                }
                try? await Task.sleep(for: .seconds(2))
            } while !Task.isCancelled
        }
    }

    private func refresh() throws {
        let state = try MyFilesStore().snapshot()
        if parent != MyFilesStore.rootID { _ = try state.entry(parent) }
        entries = state.entries.values.filter { $0.parent == parent }.sorted {
            $0.name.localizedStandardCompare($1.name) == .orderedAscending
        }
    }

    private func write(_ action: @escaping () throws -> Void) {
        busy = true
        Task {
            defer { busy = false }
            do { try action() } catch { errorMessage = error.localizedDescription }
            do {
                try refresh()
                try await MyFilesLocation.signal(parent)
            } catch {
                if errorMessage == nil { errorMessage = error.localizedDescription }
            }
        }
    }

    private func open(_ entry: MyFilesEntry) {
        do {
            let directory = URL.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
            let url = directory.appending(path: entry.name)
            do {
                _ = try MyFilesStore().copyContents(entry.id, to: url)
                preview = url
            } catch {
                try? FileManager.default.removeItem(at: directory)
                throw error
            }
        } catch { errorMessage = error.localizedDescription }
    }
}
#endif
