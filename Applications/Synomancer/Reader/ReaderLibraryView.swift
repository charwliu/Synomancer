import Observation
import SwiftUI

@MainActor
@Observable
final class ReaderLibraryPresentation {
    static let shared = ReaderLibraryPresentation()
    private(set) var requests: [URL] = []
    private(set) var generation = 0

    static func canImport(_ url: URL) -> Bool {
        url.isFileURL && ReaderFormat(rawValue: url.pathExtension.lowercased()) != nil
    }

    func enqueue(_ url: URL) -> Bool {
        guard Self.canImport(url) else { return false }
        requests.append(url)
        generation += 1
        return true
    }

    func takeRequests() -> [URL] {
        let result = requests
        requests.removeAll()
        return result
    }
}

struct ReaderLibraryView: View {
    var onOpenChat: (() -> Void)? = nil
    var onClose: (() -> Void)? = nil
    @State private var presentation = ReaderLibraryPresentation.shared
    @State private var cloud = ReaderCloudController.shared
    @State private var snapshot = ReaderLibrarySnapshot()
    @State private var snapshotRevision: UUID?
    @State private var snapshotRequest = UUID()
    @State private var readingTabs = ReaderTabs()
    @State private var controls = ReaderControls()
    @State private var positionWriter = ReaderReadingPositionWriter()
    @State private var revisionWrites = ReaderPDFRevisionWrites()
    @State private var filter: Shelf? = .all
    @State private var selectingBooks = false
    @State private var selectedBooks: Set<String> = []
    @State private var query = ""
    @AppStorage("readerLibraryGrid") private var thumbnails = true
    @AppStorage("readerLibrarySort") private var librarySort = Sort.recent
    @AppStorage("readerCollectionSort") private var collectionSort = Sort.manual
    @AppStorage("readerLibraryFormatFilter") private var formatFilter = ""
    @AppStorage("readerLibraryDownloadedFilter") private var downloadedOnly = false
    @State private var importing = false
    @State private var isImporting = false
    @State private var error: String?
    @State private var editingCollection = false
    @State private var collectionToRename: ReaderCollection?
    @State private var collectionName = ""
    @State private var editingDetails = false
    @State private var bookToEdit: String?
    @State private var bookTitle = ""
    @State private var bookAuthor = ""
    @State private var showingSync = false
    @State private var showingBackup = false

    private enum Shelf: Hashable {
        case all, reading, ebooks, pdf, wantToRead, finished, downloaded, deleted, collection(String)
    }

    private enum Sort: String, CaseIterable {
        case recent, added, title, author, manual

        var name: String {
            switch self {
            case .recent: String(localized: "Recently Read")
            case .added: String(localized: "Recently Added")
            case .title: String(localized: "Title")
            case .author: String(localized: "Author")
            case .manual: String(localized: "Manual")
            }
        }
    }

    private var sort: Sort {
        get { activeCollection == nil ? librarySort : collectionSort }
        nonmutating set {
            if activeCollection == nil { librarySort = newValue }
            else { collectionSort = newValue }
        }
    }

    private var selection: ReaderTabs.Selection {
        snapshotRevision == cloud.libraryRevision ? readingTabs.selection : .library
    }

    private var isImmersive: Bool { controls.hidden && selection != .library }

    var body: some View {
        VStack(spacing: 0) {
            if !isImmersive, snapshotRevision == cloud.libraryRevision, !readingTabs.books.isEmpty {
                ReaderTabBar(tabs: readingTabs, select: { readingTabs.select($0) }, close: { readingTabs.close($0) })
            }
            ZStack {
                if selection == .library { libraryPane }
                ForEach(readingTabs.books) { book in
                    let isActive = selection == .book(book.id)
                    NavigationStack { readingPane(book) }
                        #if os(macOS)
                        .toolbarVisibility(isImmersive ? .hidden : .automatic, for: .windowToolbar)
                        #else
                        .toolbarVisibility(isImmersive ? .hidden : .automatic, for: .navigationBar)
                        #endif
                        .environment(\.readerTabIsActive, isActive)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .opacity(isActive ? 1 : 0)
                        .allowsHitTesting(isActive)
                        .accessibilityHidden(!isActive)
                        .zIndex(isActive ? 1 : 0)
                }
            }
        }
        .environment(\.readerControls, controls)
        #if os(macOS)
        .onExitCommand { controls.show() }
        #else
        .statusBarHidden(isImmersive)
        .persistentSystemOverlays(isImmersive ? .hidden : .automatic)
        #endif
        .onChange(of: selection) { _, value in
            if value == .library { controls.show() }
        }
        .environment(\.readerPDFRevisionWrites, revisionWrites)
        .fileImporter(
            isPresented: $importing, allowedContentTypes: ReaderFormat.allCases.map(\.contentType),
            allowsMultipleSelection: true
        ) { result in
            switch result {
            case .success(let urls): importBooks(urls, openSingle: false)
            case .failure(let failure): error = failure.localizedDescription
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .readerLibraryChanged)) { _ in
            perform(sync: false) {}
        }
        .onChange(of: cloud.libraryRevision) {
            positionWriter.cancelPending()
            revisionWrites = ReaderPDFRevisionWrites()
            snapshot = ReaderLibrarySnapshot()
            selectingBooks = false
            selectedBooks.removeAll()
            filter = .all
            perform(sync: false) {}
        }
        .onChange(of: filter) { selectedBooks.removeAll() }
        .onChange(of: visibleBooks.map(\.id)) { _, visible in selectedBooks.formIntersection(visible) }
        .task { cloud.restore() }
        .sheet(isPresented: $showingBackup) { ReaderBackupView() }
        .task(id: presentation.generation) {
            do { try await loadSnapshot() }
            catch { self.error = error.localizedDescription }
            guard !Task.isCancelled else { return }
            let urls = presentation.takeRequests()
            if !urls.isEmpty { importBooks(urls, openSingle: true) }
        }
        .alert("Library", isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })) {
            Button("OK", role: .cancel) { error = nil }
        } message: {
            Text(error ?? "")
        }
        .alert(collectionToRename == nil ? "New Collection" : "Rename Collection", isPresented: $editingCollection) {
            TextField("Name", text: $collectionName)
            Button("Cancel", role: .cancel) {}
            Button("Save") {
                let name = collectionName.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !name.isEmpty else { return }
                perform {
                    if let item = collectionToRename {
                        try await ReaderLibrary.shared.renameCollection(item, name: name)
                    } else {
                        let item = try await ReaderLibrary.shared.addCollection(name: name)
                        filter = .collection(item.id)
                    }
                }
            }
        }
        .alert("Book Details", isPresented: $editingDetails) {
            TextField("Title", text: $bookTitle)
            TextField("Author", text: $bookAuthor)
            Button("Cancel", role: .cancel) {}
            Button("Save") {
                guard let bookToEdit else { return }
                let title = bookTitle.trimmingCharacters(in: .whitespacesAndNewlines)
                let author = bookAuthor.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !title.isEmpty else { return }
                perform { try await ReaderLibrary.shared.updateMetadata(bookToEdit, title: title, author: author) }
            }
        }
    }

    @ViewBuilder
    private func readingPane(_ book: ReaderTabs.Book) -> some View {
        #if os(macOS)
        if book.format == .pdf {
            ReaderPDFSplitView(tab: book, books: snapshot.books, positionWriter: positionWriter) { secondary in
                readingTabs.setComparison(secondary, in: book.id)
            }
        } else {
            ReaderBookView(bookID: book.id, positionWriter: positionWriter)
        }
        #else
        ReaderBookView(bookID: book.id, positionWriter: positionWriter)
        #endif
    }

    private var libraryPane: some View {
        NavigationSplitView {
            List(selection: $filter) {
                Section("Library") {
                    shelf("All Books", icon: "books.vertical", tag: .all)
                    shelf("Continue Reading", icon: "book", tag: .reading)
                    shelf("Ebooks", icon: "book.closed", tag: .ebooks)
                    shelf("PDFs", icon: "doc.richtext", tag: .pdf)
                    shelf("Want to Read", icon: "bookmark", tag: .wantToRead)
                    shelf("Finished", icon: "checkmark.circle", tag: .finished)
                    shelf("Downloaded", icon: "arrow.down.circle", tag: .downloaded)
                    shelf("Recently Deleted", icon: "trash", tag: .deleted)
                }
                Section("Collections") {
                    ForEach(collections) { collection in
                        Label(collection.name, systemImage: "folder")
                            .tag(Shelf.collection(collection.id))
                            .contextMenu {
                                Button("Rename") { editCollection(collection) }
                                Button("Delete Collection", role: .destructive) {
                                    perform {
                                        try await ReaderLibrary.shared.deleteCollection(collection.id)
                                        if filter == .collection(collection.id) { filter = .all }
                                    }
                                }
                            }
                    }
                    Button { editCollection(nil) } label: {
                        Label("New Collection", systemImage: "plus")
                    }
                    .buttonStyle(.plain)
                }
            }
            .navigationTitle("Library")
            .navigationSplitViewColumnWidth(min: 175, ideal: 220)
        } detail: {
            booksView
                .navigationTitle(shelfTitle)
                .searchable(text: $query, prompt: "Title or author")
                .toolbar { libraryToolbar }
        }
        .dropDestination(for: URL.self) { urls, _ in
            let files = urls.filter(\.isFileURL)
            guard !files.isEmpty else { return false }
            importBooks(files, openSingle: false)
            return true
        }
    }

    @ToolbarContentBuilder
    private var libraryToolbar: some ToolbarContent {
        #if os(iOS)
        if let onClose {
            ToolbarItem(placement: .cancellationAction) {
                Button("Done", systemImage: "xmark", action: onClose)
            }
        }
        #endif
        if let onOpenChat {
            ToolbarItem {
                Button("Chat", systemImage: "bubble.left.and.bubble.right", action: onOpenChat)
            }
        }
        ToolbarItemGroup {
            Button("iCloud Library", systemImage: cloud.isSyncing ? "arrow.trianglehead.clockwise.rotate.90.icloud" : "icloud") {
                showingSync.toggle()
            }
            .popover(isPresented: $showingSync) { syncPanel }
            Button("Library Backup", systemImage: "externaldrive") { showingBackup = true }
            if isImporting { ProgressView().controlSize(.small).accessibilityLabel("Importing books") }
            if selectingBooks { selectedBookActions }
            Button(selectingBooks ? "Done Selecting" : "Select Books",
                   systemImage: selectingBooks ? "checkmark" : "checkmark.circle") {
                selectingBooks.toggle()
                if !selectingBooks { selectedBooks.removeAll() }
            }.disabled(!selectingBooks && visibleBooks.isEmpty)
            Button("Import Books", systemImage: "plus") { importing = true }
                .keyboardShortcut("o", modifiers: .command)
            Button(thumbnails ? "List View" : "Grid View", systemImage: thumbnails ? "list.bullet" : "square.grid.2x2") {
                thumbnails.toggle()
            }
            Menu("Sort", systemImage: "arrow.up.arrow.down") {
                Picker("Sort", selection: Binding(get: { sort }, set: { sort = $0 })) {
                    ForEach(Sort.allCases.filter { $0 != .manual || activeCollection != nil }, id: \.self) {
                        Text($0.name).tag($0)
                    }
                }
            }
            Menu("Filter", systemImage: "line.3.horizontal.decrease.circle") {
                Picker("Format", selection: $formatFilter) {
                    Text("All Formats").tag("")
                    ForEach(ReaderFormat.allCases, id: \.rawValue) { format in
                        Text(format.rawValue.uppercased()).tag(format.rawValue)
                    }
                }
                Toggle("Downloaded Only", isOn: $downloadedOnly)
            }
        }
    }

    private var selectedBookActions: some View {
        Menu("Actions for \(selectedBooks.count) Selected Books", systemImage: "ellipsis.circle") {
            let ids = selectedBooks
            if filter == .deleted {
                Button("Restore", systemImage: "arrow.uturn.backward") {
                    perform { try await ReaderLibrary.shared.setRemoved(false, for: ids) }
                }
            } else {
                #if os(macOS)
                let pdfs = visibleBooks.filter { ids.contains($0.id) && $0.format == .pdf }
                if ids.count == 2, pdfs.count == 2 {
                    Button("Read Side by Side", systemImage: "rectangle.split.2x1") {
                        readingTabs.compare(pdfs[0], with: pdfs[1])
                    }
                }
                #endif
                if !collections.isEmpty {
                    Menu("Add to Collection") {
                        ForEach(collections) { collection in
                            Button(collection.name) {
                                let order = visibleBooks.map(\.id).filter(ids.contains)
                                perform { try await ReaderLibrary.shared.addBooks(order, to: collection.id) }
                            }
                        }
                    }
                }
                if let activeCollection {
                    Button("Remove from Collection") {
                        perform { try await ReaderLibrary.shared.removeBooks(ids, from: activeCollection) }
                    }
                }
                Button("Move to Recently Deleted", role: .destructive) {
                    perform { try await ReaderLibrary.shared.setRemoved(true, for: ids) }
                }
            }
        }.disabled(selectedBooks.isEmpty)
    }

    private var syncPanel: some View {
        VStack(alignment: .leading, spacing: 12) {
            Toggle("Sync Library with iCloud", isOn: Binding(get: { cloud.enabled }, set: { cloud.setEnabled($0) }))
            Text("Access this library on your Mac and iPad when both use the same Apple Account.")
                .font(.caption).foregroundStyle(.secondary)
            if let issue = cloud.status {
                Text(issue).font(.caption).foregroundStyle(.secondary)
            } else if let date = cloud.lastSuccess {
                Text("Synced \(date, format: .relative(presentation: .named))")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if cloud.enabled {
                Button("Sync Now") { cloud.syncNow() }.disabled(cloud.isSyncing)
            }
        }
        .padding()
        .frame(width: 300, alignment: .leading)
    }

    @ViewBuilder
    private var booksView: some View {
        if visibleBooks.isEmpty {
            ContentUnavailableView {
                Label(query.isEmpty && formatFilter.isEmpty && !downloadedOnly ? "No Books" : "No Matching Books",
                      systemImage: "books.vertical")
            } actions: {
                if !formatFilter.isEmpty || downloadedOnly {
                    Button("Clear Filters") { formatFilter = ""; downloadedOnly = false }
                } else if query.isEmpty && filter == .all {
                    Button("Import Books") { importing = true }
                }
            }
        } else if thumbnails {
            ScrollView {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 145, maximum: 210), spacing: 24)], spacing: 24) {
                    ForEach(visibleBooks) { book in
                        Button { choose(book) } label: {
                            VStack(alignment: .leading, spacing: 7) {
                                RoundedRectangle(cornerRadius: 8)
                                    .fill(book.format == .pdf ? Color.teal.opacity(0.14) : Color.indigo.opacity(0.13))
                                    .aspectRatio(0.73, contentMode: .fit)
                                    .overlay { cover(for: book) }
                                    .clipShape(.rect(cornerRadius: 8))
                                    .overlay(alignment: .bottomLeading) {
                                        Text(book.format.rawValue.uppercased())
                                            .font(.caption.monospaced().weight(.semibold))
                                            .padding(10)
                                            .foregroundStyle(.secondary)
                                    }
                                    .overlay(alignment: .topTrailing) {
                                        if selectingBooks { selectionIcon(book).padding(8) }
                                    }
                                Text(book.title).font(.headline).lineLimit(2)
                                if !book.author.isEmpty {
                                    Text(book.author).font(.subheadline).foregroundStyle(.secondary).lineLimit(1)
                                }
                                bookProgress(book)
                                downloadIndicator(book)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .buttonStyle(.plain)
                        .contextMenu { bookMenu(book) }
                        .accessibilityAddTraits(selectedBooks.contains(book.id) ? .isSelected : [])
                        .draggable(book.id)
                        .dropDestination(for: String.self) { ids, _ in
                            guard !selectingBooks, let collection = activeCollection, let id = ids.first else { return false }
                            sort = .manual
                            perform { try await ReaderLibrary.shared.moveBook(id, before: book.id, in: collection) }
                            return true
                        }
                    }
                }
                .padding(24)
            }
        } else {
            List(visibleBooks) { book in
                Button { choose(book) } label: {
                    HStack {
                        if selectingBooks { selectionIcon(book) }
                        Image(systemName: book.format == .pdf ? "doc.richtext" : "book.closed")
                        VStack(alignment: .leading) {
                            Text(book.title).font(.headline)
                            if !book.author.isEmpty { Text(book.author).foregroundStyle(.secondary) }
                        }
                        Spacer()
                        Text(book.format.rawValue.uppercased()).font(.caption.monospaced()).foregroundStyle(.secondary)
                        bookProgress(book)
                        downloadIndicator(book)
                    }
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(selectedBooks.contains(book.id) ? .isSelected : [])
                .contextMenu { bookMenu(book) }
            }
        }
    }

    @ViewBuilder
    private func cover(for book: ReaderBook) -> some View {
        if let data = book.coverPreview, let image = coverImage(data) {
            image.resizable().scaledToFit()
        } else {
            Image(systemName: book.format == .pdf ? "doc.richtext" : "book.closed")
                .font(.system(size: 39))
                .foregroundStyle(.secondary)
        }
    }

    private func coverImage(_ data: Data) -> Image? {
        #if os(macOS)
        NSImage(data: data).map(Image.init(nsImage:))
        #else
        UIImage(data: data).map(Image.init(uiImage:))
        #endif
    }

    @ViewBuilder
    private func bookProgress(_ book: ReaderBook) -> some View {
        if book.status == .reading, let progress = book.location?.progression, progress.isFinite {
            ProgressView(value: min(1, max(0, progress)))
                .frame(maxWidth: 120)
                .accessibilityLabel("Reading progress")
        }
    }

    @ViewBuilder
    private func downloadIndicator(_ book: ReaderBook) -> some View {
        if book.removedAt == nil {
            if isDownloading(book) {
                ProgressView().controlSize(.small).accessibilityLabel("Downloading")
            } else if cloud.enabled && snapshot.localBooks.contains(book.id) && !snapshot.cloudBooks.contains(book.id) {
                Image(systemName: "icloud.and.arrow.up")
                    .foregroundStyle(.secondary).accessibilityLabel("Waiting to Upload")
            } else if snapshot.localBooks.contains(book.id) {
                Image(systemName: "checkmark.circle")
                    .foregroundStyle(.secondary).accessibilityLabel("Available Offline")
            } else if snapshot.cloudBooks.contains(book.id) {
                Image(systemName: "icloud.and.arrow.down")
                    .foregroundStyle(.secondary).accessibilityLabel("Available in iCloud")
            }
        }
    }

    private func isDownloading(_ book: ReaderBook) -> Bool {
        cloud.downloading.contains(book.id) || (book.pdfRevisionID.map(cloud.downloadingRevisions.contains) ?? false)
    }

    @ViewBuilder
    private func bookMenu(_ book: ReaderBook) -> some View {
        if book.removedAt != nil {
            Button("Restore", systemImage: "arrow.uturn.backward") {
                perform { try await ReaderLibrary.shared.setRemoved(false, for: book.id) }
            }
        } else {
            Button("Open", systemImage: "book") { open(book) }
            if cloud.enabled {
                if !snapshot.localBooks.contains(book.id) {
                    Button("Download for Offline Reading", systemImage: "arrow.down.circle") {
                        perform(sync: false) { try await cloud.downloadForOfflineReading(book) }
                    }.disabled(isDownloading(book))
                }
                if snapshot.localOriginals.contains(book.id) && snapshot.cloudBooks.contains(book.id) {
                    Button("Remove Download", systemImage: "icloud.slash") {
                        perform(sync: false) {
                            try await ReaderLibrary.shared.removeDownloadedFile(book)
                        }
                    }.disabled(isDownloading(book))
                }
            }
            Button("Edit Book Details", systemImage: "pencil") {
                bookToEdit = book.id
                bookTitle = book.title
                bookAuthor = book.author
                editingDetails = true
            }
            Menu("Mark As") {
                ForEach(ReaderStatus.allCases) { status in
                    Button(status.name) { perform { try await ReaderLibrary.shared.setStatus(status, for: book.id) } }
                }
            }
            if !collections.isEmpty {
                Menu("Add to Collection") {
                    ForEach(collections) { item in
                        Button(item.name) { perform { try await ReaderLibrary.shared.addBooks([book.id], to: item.id) } }
                    }
                }
            }
            if let activeCollection {
                Button("Remove from Collection") {
                    perform { try await ReaderLibrary.shared.removeBook(book.id, from: activeCollection) }
                }
                Button("Move to End of Collection") {
                    sort = .manual
                    perform { try await ReaderLibrary.shared.moveBook(book.id, before: nil, in: activeCollection) }
                }
            }
            Button("Move to Recently Deleted", role: .destructive) {
                perform { try await ReaderLibrary.shared.setRemoved(true, for: book.id) }
            }
        }
    }

    private func shelf(_ title: LocalizedStringKey, icon: String, tag: Shelf) -> some View {
        Label(title, systemImage: icon).tag(tag)
    }

    private var activeCollection: String? {
        if case .collection(let id) = filter { return id }
        return nil
    }

    private var collections: [ReaderCollection] {
        snapshot.collections.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    private var shelfTitle: String {
        switch filter {
        case .all, nil: String(localized: "All Books")
        case .reading: String(localized: "Continue Reading")
        case .ebooks: String(localized: "Ebooks")
        case .pdf: String(localized: "PDFs")
        case .wantToRead: String(localized: "Want to Read")
        case .finished: String(localized: "Finished")
        case .downloaded: String(localized: "Downloaded")
        case .deleted: String(localized: "Recently Deleted")
        case .collection(let id):
            collections.first { $0.id == id }?.name ?? String(localized: "Collection")
        }
    }

    private var visibleBooks: [ReaderBook] {
        let members = Dictionary(uniqueKeysWithValues: snapshot.entries.filter { $0.collectionID == activeCollection }
            .map { ($0.bookID, $0.order) })
        return snapshot.books.filter { book in
            guard query.isEmpty || book.title.localizedStandardContains(query)
                    || book.author.localizedStandardContains(query) else { return false }
            guard formatFilter.isEmpty || book.format.rawValue == formatFilter else { return false }
            guard !downloadedOnly || snapshot.localBooks.contains(book.id) else { return false }
            if filter == .deleted { return book.removedAt != nil }
            guard book.removedAt == nil else { return false }
            switch filter {
            case .reading: return book.status == .reading
            case .ebooks: return book.format != .pdf
            case .pdf: return book.format == .pdf
            case .wantToRead: return book.status == .wantToRead
            case .finished: return book.status == .finished
            case .downloaded: return snapshot.localBooks.contains(book.id)
            case .collection: return members[book.id] != nil
            default: return true
            }
        }.sorted { lhs, rhs in
            switch sort {
            case .recent: (lhs.lastReadAt ?? lhs.addedAt, lhs.id) > (rhs.lastReadAt ?? rhs.addedAt, rhs.id)
            case .added: (lhs.addedAt, lhs.id) > (rhs.addedAt, rhs.id)
            case .title: lhs.title.localizedStandardCompare(rhs.title) == .orderedAscending
            case .author: lhs.author.localizedStandardCompare(rhs.author) == .orderedAscending
            case .manual: (members[lhs.id] ?? 0, lhs.id) < (members[rhs.id] ?? 0, rhs.id)
            }
        }
    }

    private func editCollection(_ collection: ReaderCollection?) {
        collectionToRename = collection
        collectionName = collection?.name ?? ""
        editingCollection = true
    }

    private func open(_ book: ReaderBook) {
        readingTabs.open(book)
    }

    private func choose(_ book: ReaderBook) {
        if selectingBooks {
            if selectedBooks.contains(book.id) { selectedBooks.remove(book.id) }
            else { selectedBooks.insert(book.id) }
        } else { open(book) }
    }

    private func selectionIcon(_ book: ReaderBook) -> some View {
        let selected = selectedBooks.contains(book.id)
        return Image(systemName: selected ? "checkmark.circle.fill" : "circle")
            .imageScale(.large)
            .foregroundStyle(selected ? Color.accentColor : Color.secondary)
            .accessibilityHidden(true)
    }

    private func perform(sync: Bool = true, _ action: @escaping @MainActor () async throws -> Void) {
        Task {
            do {
                try await action()
                try await loadSnapshot()
                if sync {
                    NotificationCenter.default.post(name: .readerLibraryChanged, object: nil)
                    cloud.requestSync()
                }
            } catch { self.error = error.localizedDescription }
        }
    }

    private func loadSnapshot() async throws {
        let revision = cloud.libraryRevision
        let request = UUID()
        snapshotRequest = request
        let latest = try await ReaderLibrary.shared.snapshot()
        guard snapshotRequest == request, revision == cloud.libraryRevision, !Task.isCancelled else { return }
        snapshot = latest
        readingTabs.reconcile(with: latest.books)
        snapshotRevision = revision
    }

    private func importBooks(_ urls: [URL], openSingle: Bool) {
        isImporting = true
        perform {
            defer { isImporting = false }
            var failures: [String] = []
            var importedBook: ReaderBook?
            for url in urls {
                do {
                    let book = try await ReaderLibrary.shared.importBook(from: url)
                    if openSingle && urls.count == 1 { importedBook = book }
                } catch {
                    failures.append("\(url.lastPathComponent) — \(error.localizedDescription)")
                }
            }
            if let importedBook {
                try await loadSnapshot()
                open(importedBook)
            }
            if !failures.isEmpty { error = failures.joined(separator: "\n") }
        }
    }
}

extension Notification.Name {
    static let readerLibraryChanged = Self("Synomancer.readerLibraryChanged")
}
