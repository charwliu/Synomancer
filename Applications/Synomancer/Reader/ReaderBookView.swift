import SwiftUI

struct ReaderBookView: View {
    let bookID: String
    let positionWriter: ReaderReadingPositionWriter
    var initialLocation: ReaderLocation? = nil
    var canWritePosition: (() -> Bool)? = nil
    var onViewportLocation: ((ReaderLocation) -> Void)? = nil
    @Environment(\.readerTabIsActive) private var isActive
    @Environment(\.readerControls) private var controls
    @State private var book: ReaderBook?
    @State private var file: URL?
    @State private var bookmarks: [ReaderBookmark] = []
    @State private var lastPosition: ReaderLocation?
    @State private var error: String?
    @State private var jump: ReaderBookmark?
    @State private var library = ReaderLibrary.shared
    @State private var cloud = ReaderCloudController.shared
    @State private var loadedRevision: UUID?

    var body: some View {
        Group {
            if let book, let file {
                if book.format == .pdf {
                    ReaderPDFView(
                        file: file, book: book, jump: jump, library: library,
                        onLocation: updateLocation, initialLocation: initialLocation, bookmarkPanel: bookmarkPanel)
                    .id(book.generation)
                } else {
                    ReaderWebBookView(
                        file: file, book: book, jump: jump, library: library, onLocation: updateLocation,
                        bookmarkPanel: bookmarkPanel)
                    .id(book.generation)
                }
            } else if let error {
                ContentUnavailableView {
                    Label("Could Not Open Book", systemImage: "book.closed")
                } description: {
                    Text(error)
                } actions: {
                    Button("Try Again") { Task { await load() } }
                }
            } else {
                ProgressView("Opening Book")
            }
        }
        .toolbar {
            if isActive && controls?.hidden != true {
                ToolbarItemGroup {
                    if let book, let alternate = book.alternateLocation {
                        Button("Continue from Other Device", systemImage: "rectangle.on.rectangle") {
                            jump = ReaderBookmark(bookID: book.id, location: alternate, title: "")
                        }
                    }
                    Button("Add Bookmark", systemImage: "bookmark.badge.plus", action: addBookmark)
                        .disabled(lastPosition == nil)

                }
            }
        }
        .task(id: cloud.libraryRevision) { await load() }
        .onReceive(NotificationCenter.default.publisher(for: .readerLibraryChanged)) { _ in
            guard loadedRevision == cloud.libraryRevision else { return }
            let expected = cloud.libraryRevision
            Task {
                do {
                    let snapshot = try await library.snapshot()
                    guard expected == cloud.libraryRevision else { return }
                    if let updated = snapshot.books.first(where: { $0.id == bookID && $0.removedAt == nil }) {
                        if book?.generation != updated.generation {
                            await load()
                            return
                        }
                        book = updated
                        bookmarks = snapshot.bookmarks.filter { $0.bookID == bookID }
                    } else {
                        book = nil
                        file = nil
                        loadedRevision = nil
                        error = ReaderFailure.missingBook.localizedDescription
                    }
                } catch {
                    if expected == cloud.libraryRevision { self.error = error.localizedDescription }
                }
            }
        }
    }

    private var bookmarkPanel: ReaderBookmarkPanel {
        ReaderBookmarkPanel(bookmarks: bookmarks, select: { bookmark in
            jump = ReaderBookmark(bookID: bookmark.bookID, location: bookmark.location, title: bookmark.title)
        }, remove: { bookmark in
            Task {
                do {
                    try await library.deleteBookmark(bookmark.id)
                    bookmarks.removeAll { $0.id == bookmark.id }
                    notify()
                } catch { self.error = error.localizedDescription }
            }
        })
    }

    private func load() async {
        let expected = cloud.libraryRevision
        book = nil
        file = nil
        error = nil
        lastPosition = nil
        jump = nil
        bookmarks = []
        loadedRevision = nil
        do {
            let resolvedLibrary = try await ReaderLibrary.shared.currentLibrary()
            let snapshot = try await resolvedLibrary.snapshot()
            guard let book = snapshot.books.first(where: { $0.id == bookID && $0.removedAt == nil }) else {
                throw ReaderFailure.missingBook
            }
            let url = try await cloud.file(for: book)
            guard expected == cloud.libraryRevision, !Task.isCancelled else { return }
            library = resolvedLibrary
            loadedRevision = expected
            self.file = url
            self.book = book
            bookmarks = snapshot.bookmarks.filter { $0.bookID == bookID }
        } catch {
            if expected == cloud.libraryRevision && !Task.isCancelled {
                self.error = error.localizedDescription
            }
        }
    }

    private func updateLocation(_ location: ReaderLocation, _ end: Bool, _ userNavigation: Bool) {
        lastPosition = location
        onViewportLocation?(location)
        guard userNavigation, canWritePosition?() ?? isActive, let expected = loadedRevision, let book,
              expected == cloud.libraryRevision else { return }
        let library = library
        positionWriter.schedule(bookID: bookID, location: location) {
            guard expected == cloud.libraryRevision else { return }
            do {
                try await library.savePosition(location, for: bookID, reachedEnd: end,
                                               expectedGeneration: book.generation.number)
                if expected == cloud.libraryRevision { notify() }
            } catch is CancellationError {
            } catch {
                if expected == cloud.libraryRevision { self.error = error.localizedDescription }
            }
        }
    }

    private func addBookmark() {
        guard let location = lastPosition, let book else { return }
        let title: String
        if let index = location.pageIndex {
            title = String(localized: "Page \(index + 1)")
        } else if let quote = location.quote, !quote.isEmpty {
            title = String(quote.prefix(70))
        } else {
            title = String(localized: "Reading Position")
        }
        let bookmark = ReaderBookmark(bookID: bookID, location: location, title: title,
                                      libraryGeneration: book.libraryGeneration)
        Task {
            do {
                try await library.addBookmark(bookmark)
                bookmarks.append(bookmark)
                notify()
            } catch { self.error = error.localizedDescription }
        }
    }

    private func notify() {
        NotificationCenter.default.post(name: .readerLibraryChanged, object: nil)
        cloud.requestSync()
    }
}
