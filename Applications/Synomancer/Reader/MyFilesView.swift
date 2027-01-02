#if os(iOS)
import FileProvider
import PhotosUI
import QuickLook
import SwiftUI
import UniformTypeIdentifiers

private extension MyFilesEntry {
    var browserDate: Date? { modified }
    var browserSize: Int? { isFolder ? nil : size }
}

enum MyFilesDestination: Hashable {
    case bookInbox
    case iCloudDriveBooks(String)
}

@MainActor
enum MyFilesLocation {
    private static var registration: Task<Void, Error>?
    private static var inboxPresenter: ReaderBookFolder.Presenter?

    static func register() async throws {
        if let registration { return try await registration.value }
        let task = Task {
            let inbox = try await Task.detached(priority: .utility) {
                try ReaderLibrary.prepareSiblingInbox(in: .documentsDirectory)
            }.value
            if try await !NSFileProviderManager.domains().contains(where: { $0.identifier == MyFilesStore.domainID }) {
                try await NSFileProviderManager.add(MyFilesStore.domain)
            }
            do { try await installWelcomeGuide() }
            catch { NSLog("Synomancer welcome guide: %@", error.localizedDescription) }
            let presenter = ReaderBookFolder.Presenter(inbox) {
                Task { @MainActor in try? await signal() }
            }
            NSFileCoordinator.addFilePresenter(presenter)
            inboxPresenter = presenter
            if let manager = NSFileProviderManager(for: MyFilesStore.domain) {
                do { try await manager.signalEnumerator(for: .workingSet) }
                catch { NSLog("Synomancer Files refresh: %@", error.localizedDescription) }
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

    private static func installWelcomeGuide() async throws {
        let key = "myFilesWelcomeGuideInstalled"
        guard !UserDefaults.standard.bool(forKey: key),
              let url = Bundle.main.url(forResource: "ReaderWelcomeGuide", withExtension: "bundle"),
              let guide = Bundle(url: url)?.url(forResource: "Synomancer 使用手册", withExtension: "pdf") else { return }
        try await Task.detached(priority: .utility) {
            _ = try MyFilesStore().put(parent: MyFilesStore.rootID, name: guide.lastPathComponent, folder: false,
                                       contents: guide, creationRequest: "synomancer-welcome-guide", keepBoth: true)
        }.value
        UserDefaults.standard.set(true, forKey: key)
    }

    static func signal() async throws {
        try await register()
        guard let manager = NSFileProviderManager(for: MyFilesStore.domain) else {
            throw NSFileProviderError(.providerNotFound)
        }
        try await manager.signalEnumerator(for: .workingSet)
    }
}

struct MyFilesView: View {
    private struct Transfer: Identifiable {
        let id = UUID()
        let copy: Bool
        let selected: [MyFilesEntry]
        let folders: [MyFilesEntry]
    }

    private let parent: String
    private let title: String
    private let iCloudDriveBooksID: String?
    @Environment(\.scenePhase) private var scenePhase
    @State private var entries: [MyFilesEntry] = []
    @State private var importing = false
    @State private var photos: [PhotosPickerItem] = []
    @State private var creatingFolder = false
    @State private var folderName = ""
    @State private var busy = false
    @State private var preview: URL?
    @State private var errorMessage: String?
    @State private var selecting = false
    @State private var selection = Set<String>()
    @State private var transfer: Transfer?
    @State private var externalTransfer: Transfer?
    @State private var confirmsDeletion = false
    @State private var share: MyFilesShare?
    private var options = MyFilesBrowsingOptions()

    private var visible: [MyFilesEntry] {
        options.visible(entries, name: \.name, folder: \.isFolder, modified: \.browserDate, size: \.browserSize)
    }

    private var selected: [MyFilesEntry] { visible.filter { selection.contains($0.id) } }

    init(parent: String = MyFilesStore.rootID, title: String = String(localized: "My Files"), iCloudDriveBooksID: String? = nil) {
        self.parent = parent
        self.title = title
        self.iCloudDriveBooksID = iCloudDriveBooksID
    }

    var body: some View {
        presentFileActions(browser)
            .refreshable { _ = await refreshListing() }
            .task(id: scenePhase) {
                guard scenePhase == .active else { return }
                repeat {
                    if !busy, !(await refreshListing()) { return }
                    try? await Task.sleep(for: .seconds(2))
                } while !Task.isCancelled
            }
    }

    private var browser: some View {
        MyFilesBrowser(entries: visible, layout: options.layout, searching: !options.query.isEmpty) {
            locationTiles
        } item: { entry in
            fileItem(entry)
        }
        .searchable(text: options.$query, prompt: Text("Search Files"))
        .onChange(of: options.query) { selection.formIntersection(visible.map(\.id)) }
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            MyFilesSelectionControls(count: selected.count, total: visible.count, selecting: selecting, busy: busy) {
                selection = selected.count == visible.count ? [] : Set(visible.map(\.id))
            } toggle: {
                selecting.toggle()
                selection.removeAll()
            }
            if !selecting {
                ToolbarItemGroup(placement: .primaryAction) {
                    options.menu.disabled(busy)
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
        }
        .safeAreaInset(edge: .bottom) {
            if selecting {
                MyFilesBatchBar(count: selected.count, canMerge: canMerge, busy: busy, transfer: chooseDestination,
                                duplicate: { performTransfer(selected, to: parent, copy: true) }, merge: mergeSelected,
                                delete: { confirmsDeletion = true }, share: shareSelected)
            }
        }
    }

    @ViewBuilder
    private var locationTiles: some View {
        let photoTile = MyFilesLocationTile(title: "Photo Albums", icon: "photo.on.rectangle.angled")
        if !selecting {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 98, maximum: 137), spacing: 12)], alignment: .leading) {
                if parent == MyFilesStore.rootID {
                    NavigationLink(value: MyFilesDestination.bookInbox) {
                        MyFilesLocationTile(title: "Inbox", icon: "tray.fill")
                    }
                    .accessibilityIdentifier("MyFilesBookInbox")
                }
                PhotosPicker(selection: $photos, selectionBehavior: .ordered,
                             matching: .images, preferredItemEncoding: .current) {
                    photoTile
                }
                Button { importing = true } label: {
                    MyFilesLocationTile(title: "Import Files", icon: "folder.badge.plus")
                }
                if parent == MyFilesStore.rootID {
                    NavigationLink {
                        MyFilesCloudFolder()
                    } label: {
                        MyFilesLocationTile(title: "Synomancer In Cloud", icon: "icloud")
                    }
                    if let iCloudDriveBooksID {
                        NavigationLink(value: MyFilesDestination.iCloudDriveBooks(iCloudDriveBooksID)) {
                            MyFilesLocationTile(title: "Books in iCloud", icon: "books.vertical")
                        }
                    }
                }
            }
            .buttonStyle(.plain)
            .disabled(busy)
        }
    }

    private func fileItem(_ entry: MyFilesEntry) -> some View {
        let checked = selection.contains(entry.id)
        let label = MyFilesItemLabel(name: entry.name, isFolder: entry.isFolder, modified: entry.browserDate,
                                     size: entry.browserSize, layout: options.layout, checked: selecting ? checked : nil,
                                     thumbnail: .store(entry))
        return Group {
            if selecting {
                Button {
                    if checked { selection.remove(entry.id) } else { selection.insert(entry.id) }
                } label: { label }
            } else if entry.isFolder {
                NavigationLink {
                    MyFilesView(parent: entry.id, title: entry.name)
                } label: { label }
            } else {
                Button { open(entry) } label: { label }
            }
        }
        .buttonStyle(.plain)
        .disabled(busy)
        .contextMenu {
            if !selecting {
                if !entry.isFolder { Button("Quick Look", systemImage: "eye") { open(entry) } }
                Button("Select", systemImage: "checkmark.circle") {
                    selection = [entry.id]
                    selecting = true
                }
                Button("Duplicate", systemImage: "plus.square.on.square") {
                    performTransfer([entry], to: parent, copy: true)
                }
            }
        }
    }

    private func presentFileActions<Content: View>(_ content: Content) -> some View {
        content
        .confirmationDialog("Permanently delete the selected files and folders?", isPresented: $confirmsDeletion, titleVisibility: .visible) {
            Button("Delete", role: .destructive) {
                let items = selected
                write {
                    try await Task.detached { try MyFilesStore().delete(items) }.value
                    selection.removeAll()
                }
            }
        }
        .sheet(item: $transfer, onDismiss: {
            if externalTransfer != nil { importing = true }
        }) { request in
            NavigationStack {
                MyFilesFolderPicker(parent: MyFilesStore.rootID, title: String(localized: "My Files"),
                                    folders: request.folders, source: parent, copy: request.copy,
                                    allowsExternal: request.selected.allSatisfy { !$0.isFolder }) { destination in
                    transfer = nil
                    if let destination { performTransfer(request.selected, to: destination, copy: request.copy) }
                    else { externalTransfer = request }
                }
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) { Button("Cancel") { transfer = nil } }
                }
            }
        }
        .sheet(item: $share) { MyFilesShareSheet(share: $0) { share = nil } }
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
        .fileImporter(isPresented: $importing, allowedContentTypes: externalTransfer == nil ? [.item] : [.folder],
                      allowsMultipleSelection: externalTransfer == nil, onCompletion: { result in
            if let request = externalTransfer {
                externalTransfer = nil
                do {
                    if let destination = try result.get().first { export(request, to: destination) }
                } catch { errorMessage = error.localizedDescription }
                return
            }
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
        }, onCancellation: { externalTransfer = nil })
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
    }

    @discardableResult
    private func refreshListing() async -> Bool {
        let parent = parent
        do {
            let items = try await Task.detached(priority: .utility) {
                let state = try MyFilesStore().snapshot()
                if parent != MyFilesStore.rootID { _ = try state.entry(parent) }
                return state.entries.values.filter { $0.parent == parent }
            }.value
            guard !Task.isCancelled else { return false }
            entries = items
            selection.formIntersection(visible.map(\.id))
            return true
        } catch {
            if !Task.isCancelled { errorMessage = error.localizedDescription }
            return false
        }
    }

    private func write(_ action: @escaping () async throws -> Void) {
        busy = true
        Task {
            defer { busy = false }
            do { try await action() } catch { errorMessage = error.localizedDescription }
            do {
                await refreshListing()
                try await MyFilesLocation.signal()
            } catch {
                if errorMessage == nil { errorMessage = error.localizedDescription }
            }
        }
    }

    private var canMerge: Bool {
        selected.count >= 2 && selected.allSatisfy {
            !$0.isFolder && ($0.name as NSString).pathExtension.lowercased() == "pdf"
        }
    }

    private func chooseDestination(copy: Bool) {
        do {
            let items = selected
            let folders = try MyFilesStore().snapshot().entries.values.filter { $0.isFolder && !selection.contains($0.id) }
            transfer = .init(copy: copy, selected: items, folders: folders)
        } catch { errorMessage = error.localizedDescription }
    }

    private func performTransfer(_ items: [MyFilesEntry], to destination: String, copy: Bool) {
        write {
            try await Task.detached { try MyFilesStore().transfer(items, to: destination, copy: copy) }.value
            selection.removeAll()
        }
    }

    private func export(_ request: Transfer, to destination: URL) {
        let items = request.selected
        let copy = request.copy
        let access = ReaderImportSource(destination)
        write {
            try await Task.detached {
                defer { withExtendedLifetime(access) {} }
                let staging = try MyFilesDiskOperations.scratch()
                defer { try? FileManager.default.removeItem(at: staging) }
                let store = try MyFilesStore()
                let files = try store.materialize(items, in: staging)
                try MyFilesDiskOperations.publish(files, to: access.url)
                if !copy { try store.delete(items) }
            }.value
            selection.removeAll()
        }
    }

    private func mergeSelected() {
        let items = selected
        let destination = parent
        write {
            try await Task.detached {
                let folder = try MyFilesDiskOperations.scratch()
                defer { try? FileManager.default.removeItem(at: folder) }
                let store = try MyFilesStore()
                let files = try store.materialize(items, in: folder)
                let merged = try MyFilesDiskOperations.merge(files, in: folder)
                _ = try store.put(parent: destination, name: merged.lastPathComponent, folder: false,
                                  contents: merged, keepBoth: true)
            }.value
            selection.removeAll()
        }
    }

    private func shareSelected() {
        let items = selected
        busy = true
        Task {
            defer { busy = false }
            do {
                share = try await Task.detached {
                    let folder = try MyFilesDiskOperations.scratch()
                    do {
                        return MyFilesShare(folder: folder, files: try MyFilesStore().materialize(items, in: folder))
                    } catch {
                        try? FileManager.default.removeItem(at: folder)
                        throw error
                    }
                }.value
            } catch { errorMessage = error.localizedDescription }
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

struct MyFilesBookLocation<Content: View>: View {
    let title: String
    let bookAction: LocalizedStringKey
    let directory: () throws -> URL
    @ViewBuilder let content: () -> Content
    @State private var selectedDirectory: URL?
    @State private var error: String?

    var body: some View {
        Group {
            if let selectedDirectory {
                MyFilesCloudFolder(directory: selectedDirectory, title: title)
            } else if let error {
                ContentUnavailableView {
                    Label("My Files", systemImage: "folder.badge.questionmark")
                } description: { Text(error) }
            } else {
                ProgressView()
            }
        }
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                NavigationLink(destination: content) {
                    Label(bookAction, systemImage: "books.vertical")
                }
                .accessibilityIdentifier("MyFilesBookActions")
            }
        }
        .task {
            do { selectedDirectory = try directory() }
            catch { self.error = error.localizedDescription }
        }
    }
}

private struct MyFilesCloudFolder: View {
    let access: ReaderImportSource?
    let title: String?
    @State private var entries: [MyFilesDiskEntry]?
    @State private var folder: URL?
    @State private var loadError: String?
    @State private var openError: String?
    @State private var preview: URL?
    @State private var selecting = false
    @State private var selection = Set<URL>()
    @State private var choosesDestination = false
    @State private var copy = false
    @State private var confirmsDeletion = false
    @State private var busy = false
    @State private var share: MyFilesShare?
    private var options = MyFilesBrowsingOptions()

    init(directory: URL? = nil, title: String? = nil, parentAccess: ReaderImportSource? = nil) {
        self.access = directory.map { ReaderImportSource($0, folderAccess: parentAccess) }
        self.title = title
    }

    private var visible: [MyFilesDiskEntry] {
        options.visible(entries ?? [], name: \.filename, folder: \.isFolder, modified: \.modified, size: \.size)
    }

    private var files: [MyFilesDiskEntry] { visible.filter { !$0.isFolder } }
    private var selected: [MyFilesDiskEntry] { files.filter { selection.contains($0.id) } }

    var body: some View {
        Group {
            if entries != nil {
                MyFilesBrowser(entries: visible, layout: options.layout, searching: !options.query.isEmpty) {
                    EmptyView()
                } item: { entry in
                    fileItem(entry)
                }
            } else if let loadError {
                ContentUnavailableView {
                    Label("My Files", systemImage: "folder.badge.questionmark")
                } description: { Text(loadError) } actions: {
                    Button("Try Again") { Task { await refresh() } }
                }
            } else {
                ProgressView()
            }
        }
        .searchable(text: options.$query, prompt: Text("Search Files"))
        .onChange(of: options.query) { selection.formIntersection(files.map(\.id)) }
        .navigationTitle(title ?? String(localized: "Synomancer In Cloud"))
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            MyFilesSelectionControls(count: selection.count, total: files.count, selecting: selecting, busy: busy) {
                selection = selection.count == files.count ? [] : Set(files.map(\.id))
            } toggle: {
                selecting.toggle()
                selection.removeAll()
            }
            if !selecting {
                ToolbarItem(placement: .primaryAction) { options.menu.disabled(busy) }
            }
        }
        .safeAreaInset(edge: .bottom) {
            if selecting {
                MyFilesBatchBar(count: selected.count, canMerge: selected.count >= 2 && selected.allSatisfy(\.isPDF),
                                busy: busy, transfer: { copy = $0; choosesDestination = true },
                                duplicate: { if let folder { copyTo(folder) } }, merge: mergeSelected,
                                delete: { confirmsDeletion = true }, share: shareSelected)
            }
        }
        .fileImporter(isPresented: $choosesDestination, allowedContentTypes: [.folder]) { result in
            do {
                let target = try result.get()
                if copy { copyTo(target) } else { moveOrTrash(to: ReaderImportSource(target)) }
            } catch { openError = error.localizedDescription }
        }
        .confirmationDialog("Move the selected files to Recently Deleted?", isPresented: $confirmsDeletion, titleVisibility: .visible) {
            Button("Delete", role: .destructive) { moveOrTrash(to: nil) }
        }
        .sheet(item: $share) { MyFilesShareSheet(share: $0) { share = nil } }
        .task { await refresh() }
        .refreshable { await refresh() }
        .quickLookPreview($preview)
        .alert("Synomancer In Cloud", isPresented: Binding(get: { openError != nil }, set: { if !$0 { openError = nil } })) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(openError ?? "")
        }
    }

    private func fileItem(_ entry: MyFilesDiskEntry) -> some View {
        let checked = selection.contains(entry.id)
        let label = MyFilesItemLabel(name: entry.filename, isFolder: entry.isFolder, modified: entry.modified,
                                     size: entry.size, layout: options.layout, checked: selecting && !entry.isFolder ? checked : nil,
                                     downloaded: entry.downloaded, thumbnail: .disk(entry, access: access))
        return Group {
            if entry.isFolder {
                NavigationLink {
                    MyFilesCloudFolder(directory: entry.id, title: entry.filename, parentAccess: access)
                } label: { label }
                .disabled(selecting)
            } else if selecting {
                Button {
                    if checked { selection.remove(entry.id) } else { selection.insert(entry.id) }
                } label: { label }
            } else {
                Button { open(entry.id) } label: { label }
                    .contextMenu {
                        Button("Quick Look", systemImage: "eye") { open(entry.id) }
                        Button("Select", systemImage: "checkmark.circle") {
                            selection = [entry.id]
                            selecting = true
                        }
                    }
            }
        }
        .buttonStyle(.plain)
        .disabled(busy)
    }

    private func refresh() async {
        let access = access
        let identifier = ReaderCloudController.containerIdentifier
        do {
            let (directory, items) = try await Task.detached(priority: .utility) {
                let manager = FileManager.default
                guard let folder = access?.url ?? manager.url(forUbiquityContainerIdentifier: identifier)?
                    .appending(path: "Documents", directoryHint: .isDirectory)
                    .appending(path: ReaderBookFolder.homeBooks, directoryHint: .isDirectory) else {
                    throw ReaderFailure.unavailableCloudAccount
                }
                defer { withExtendedLifetime(access) {} }
                return try MyFilesDiskOperations.coordinate(folder, writing: false) { folder -> (URL, [MyFilesDiskEntry]) in
                    let keys: Set<URLResourceKey> = [.isDirectoryKey, .isSymbolicLinkKey, .contentModificationDateKey,
                                                     .fileSizeKey, .ubiquitousItemDownloadingStatusKey]
                    let urls: [URL]
                    do {
                        urls = try manager.contentsOfDirectory(at: folder, includingPropertiesForKeys: Array(keys),
                                                               options: .skipsHiddenFiles)
                    } catch let error as CocoaError where access == nil && error.code == .fileReadNoSuchFile {
                        return (folder, [])
                    }
                    let items = try urls.compactMap { url -> MyFilesDiskEntry? in
                        let values = try url.resourceValues(forKeys: keys)
                        guard values.isSymbolicLink != true else { return nil }
                        let isFolder = values.isDirectory == true
                        let downloaded = values.ubiquitousItemDownloadingStatus != .notDownloaded
                        return .init(id: url, isFolder: isFolder,
                                     stamp: isFolder || !downloaded ? nil : try? ReaderLibrary.FileStamp(url),
                                     modified: values.contentModificationDate, size: isFolder ? nil : values.fileSize,
                                     downloaded: downloaded)
                    }
                    return (folder, items)
                }
            }.value
            folder = directory
            entries = items
            selection.formIntersection(items.map(\.id))
            loadError = nil
        } catch {
            entries = nil
            loadError = error.localizedDescription
        }
    }

    private func perform(_ action: @escaping () async throws -> Void) {
        busy = true
        Task {
            defer { busy = false }
            do {
                try await action()
                selection.removeAll()
            } catch { openError = error.localizedDescription }
            await refresh()
        }
    }

    private func copyTo(_ folder: URL) {
        let access = access
        let target = ReaderImportSource(folder, folderAccess: access)
        let items = selected.map(\.id)
        perform {
            try await Task.detached {
                defer { withExtendedLifetime(target) {} }
                let scratch = try MyFilesDiskOperations.scratch()
                defer { try? FileManager.default.removeItem(at: scratch) }
                let files = try MyFilesDiskOperations.materialize(items, in: scratch)
                try MyFilesDiskOperations.publish(files, to: target.url)
            }.value
        }
    }

    private func moveOrTrash(to destination: ReaderImportSource?) {
        let access = access
        let items = selected
        perform {
            defer { withExtendedLifetime(access) {} }
            try await ReaderLibrary.shared.moveOrTrashMyFiles(items, destination: destination)
        }
    }

    private func mergeSelected() {
        guard let folder else { return }
        let access = access
        let items = selected.map(\.id)
        perform {
            try await Task.detached {
                defer { withExtendedLifetime(access) {} }
                let scratch = try MyFilesDiskOperations.scratch()
                defer { try? FileManager.default.removeItem(at: scratch) }
                let files = try MyFilesDiskOperations.materialize(items, in: scratch)
                let merged = try MyFilesDiskOperations.merge(files, in: scratch)
                try MyFilesDiskOperations.publish([merged], to: folder)
            }.value
        }
    }

    private func shareSelected() {
        let access = access
        let items = selected.map(\.id)
        perform {
            share = try await Task.detached {
                defer { withExtendedLifetime(access) {} }
                let scratch = try MyFilesDiskOperations.scratch()
                do { return MyFilesShare(folder: scratch, files: try MyFilesDiskOperations.materialize(items, in: scratch)) }
                catch {
                    try? FileManager.default.removeItem(at: scratch)
                    throw error
                }
            }.value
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
