#if os(iOS)
import FileProvider
import PhotosUI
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
    @Environment(\.scenePhase) private var scenePhase
    @State private var entries: [MyFilesEntry] = []
    @State private var importing = false
    @State private var photos: [PhotosPickerItem] = []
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
        List {
            Section {
                PhotosPicker(selection: $photos, selectionBehavior: .ordered,
                             matching: .images, preferredItemEncoding: .current) {
                    Label("Photo Albums", systemImage: "photo.on.rectangle.angled")
                }
                .disabled(busy)
                Button("Files", systemImage: "folder") { importing = true }
                    .disabled(busy)
                if parent == MyFilesStore.rootID {
                    NavigationLink {
                        MyFilesCloudFolder()
                    } label: {
                        Label("Synomancer in iCloud", systemImage: "icloud")
                    }
                }
            }
            Section {
                if entries.isEmpty {
                    Label("No Files", systemImage: "folder")
                        .foregroundStyle(.secondary)
                }
                ForEach(entries) { entry in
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
            }
        }
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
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
        .onChange(of: photos) { _, selection in
            guard !selection.isEmpty else { return }
            photos = []
            write {
                let store = try MyFilesStore()
                for item in selection {
                    guard let photo = try await item.loadTransferable(type: MyFilesPhoto.self) else {
                        throw CocoaError(.fileReadUnsupportedScheme)
                    }
                    defer { try? FileManager.default.removeItem(at: photo.file.deletingLastPathComponent()) }
                    _ = try store.put(parent: parent, name: photo.file.lastPathComponent,
                                      folder: false, contents: photo.file)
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

    private func write(_ action: @escaping () async throws -> Void) {
        busy = true
        Task {
            defer { busy = false }
            do { try await action() } catch { errorMessage = error.localizedDescription }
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

private struct MyFilesPhoto: Transferable {
    let file: URL

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(importedContentType: .image) { received in
            let directory = URL.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
            let file = directory.appending(path: received.file.lastPathComponent)
            let manager = FileManager.default
            try manager.createDirectory(at: directory, withIntermediateDirectories: false)
            do {
                try manager.copyItem(at: received.file, to: file)
            } catch {
                try? manager.removeItem(at: directory)
                throw error
            }
            return Self(file: file)
        }
    }
}

private struct MyFilesCloudFolder: View {
    private struct Entry: Identifiable, Sendable {
        let id: URL
        let isFolder: Bool
    }

    var directory: URL? = nil
    @State private var entries: [Entry]?
    @State private var loadError: String?
    @State private var openError: String?
    @State private var preview: URL?

    var body: some View {
        List {
            if let entries {
                if entries.isEmpty {
                    Label("No Files", systemImage: "folder").foregroundStyle(.secondary)
                }
                ForEach(entries) { entry in
                    if entry.isFolder {
                        NavigationLink {
                            MyFilesCloudFolder(directory: entry.id)
                        } label: {
                            Label(entry.id.lastPathComponent, systemImage: "folder")
                        }
                    } else {
                        Button {
                            open(entry.id)
                        } label: {
                            Label(entry.id.lastPathComponent, systemImage: "doc")
                        }
                    }
                }
            } else if let loadError {
                Text(loadError).foregroundStyle(.secondary)
                Button("Try Again") { Task { await refresh() } }
            } else {
                ProgressView()
            }
        }
        .navigationTitle(directory?.lastPathComponent ?? String(localized: "Synomancer in iCloud"))
        .navigationBarTitleDisplayMode(.inline)
        .task { await refresh() }
        .refreshable { await refresh() }
        .quickLookPreview($preview)
        .alert("Synomancer in iCloud", isPresented: Binding(get: { openError != nil }, set: { if !$0 { openError = nil } })) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(openError ?? "")
        }
    }

    private func refresh() async {
        let directory = directory
        let identifier = ReaderCloudController.containerIdentifier
        do {
            entries = try await Task.detached(priority: .utility) {
                let manager = FileManager.default
                guard let folder = directory ?? manager.url(forUbiquityContainerIdentifier: identifier)?
                    .appending(path: "Documents", directoryHint: .isDirectory) else {
                    throw ReaderFailure.unavailableCloudAccount
                }
                let keys: Set<URLResourceKey> = [.isDirectoryKey, .isSymbolicLinkKey]
                let urls: [URL]
                do {
                    urls = try manager.contentsOfDirectory(at: folder, includingPropertiesForKeys: Array(keys),
                                                           options: .skipsHiddenFiles)
                } catch let error as CocoaError where directory == nil && error.code == .fileReadNoSuchFile {
                    return []
                }
                return try urls.compactMap { url in
                    let values = try url.resourceValues(forKeys: keys)
                    guard values.isSymbolicLink != true else { return nil }
                    return Entry(id: url, isFolder: values.isDirectory == true)
                }.sorted { $0.id.lastPathComponent.localizedStandardCompare($1.id.lastPathComponent) == .orderedAscending }
            }.value
            loadError = nil
        } catch {
            entries = nil
            loadError = error.localizedDescription
        }
    }

    private func open(_ url: URL) {
        do {
            let values = try url.resourceValues(forKeys: [.ubiquitousItemDownloadingStatusKey])
            if values.ubiquitousItemDownloadingStatus == .notDownloaded {
                try FileManager.default.startDownloadingUbiquitousItem(at: url)
                throw ReaderFailure.cloudFileNotReady
            }
            preview = url
        } catch {
            openError = error.localizedDescription
        }
    }
}
#endif
