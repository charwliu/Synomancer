import Foundation
#if os(macOS)
import CryptoKit
#endif

enum ReaderWindow {
    static let libraryID = "reader-library"
    // Preserve the UUID scene value type used by earlier iPad releases.
    static let libraryWorkspaceID = UUID(uuidString: "2A5E0D46-0A46-4E3D-8A2D-B0648EAE0BF7")!

    struct LibrarySessions {
        private(set) var owner: String?

        // A suspended session still owns the library until iPadOS discards it.
        mutating func claim(_ session: String, open: Set<String>) -> String {
            if let owner, open.contains(owner) { return owner }
            owner = session
            return session
        }
    }

    // Keep the existing SwiftUI scene identifier for all standalone readers.
    static let readingGroupID = "reader-ebooks"

    #if os(macOS)
    static func frameKey(for id: String) -> String {
        // The leading catalog revision is a new UUID on each launch. Keep the
        // generation, or the complete file identifier for an external book.
        let parts = id.split(separator: ":", maxSplits: 1)
        let stableID = parts.count == 2 && UUID(uuidString: String(parts[0])) != nil ? String(parts[1]) : id
        let digest = SHA256.hash(data: Data(stableID.utf8)).map { String(format: "%02x", $0) }.joined()
        return "Reader.windowFrame." + digest
    }
    #endif

    static func canOpen(_ url: URL) -> Bool {
        url.isFileURL && ReaderFormat(rawValue: url.pathExtension.lowercased()) != nil
    }

    static func fileID(_ url: URL) -> String {
        "file:" + url.standardizedFileURL.resolvingSymlinksInPath().path
    }

    static func bookID(_ generation: ReaderBookGeneration, account: UUID) -> String {
        account.uuidString + ":" + generation.key
    }
}

struct ReaderTabs {
    enum Selection: Hashable {
        case library
        case book(String)
        case newTab(UUID)
        case note(UUID)

        var showsWorkspace: Bool {
            if case .book = self { return false }
            return true
        }
    }

    struct Book: Identifiable {
        enum Comparison: Equatable {
            case none
            case choosing
            case book(String)
        }

        let id: String
        // The tab survives Save As even though the document identity changes.
        var viewID = UUID()
        var title: String
        let format: ReaderFormat
        var comparison: Comparison = .none
        var replacementPDFID: String?
        var direct: ReaderDirectBook?
        var comparisonFile: ReaderDirectBook?
        var primaryPDFID: String { replacementPDFID ?? id }

        var comparisonID: String? {
            if case .book(let id) = comparison { return id }
            return nil
        }
    }

    private(set) var books: [Book] = []
    private(set) var order: [Selection] = []
    private(set) var noteTitles: [UUID: String] = [:]
    private(set) var selection = Selection.library
    private var lastSelectedBookID: String?

    var bookToResume: Book? {
        books.first { $0.id == lastSelectedBookID } ?? books.last
    }

    mutating func openNewTab() {
        let tab = Selection.newTab(UUID())
        order.append(tab)
        select(tab)
    }

    mutating func open(_ book: ReaderBook) {
        guard book.removedAt == nil else { return }
        open(Book(id: book.id, title: book.title, format: book.format))
    }

    mutating func open(_ direct: ReaderDirectBook) {
        let tab = Book(id: direct.id, title: direct.book.title, format: direct.book.format, direct: direct)
        if let index = books.firstIndex(where: { $0.id == direct.id }), books[index].direct?.book.id != direct.book.id {
            books[index] = tab
        }
        open(tab)
    }

    mutating func switchSavedPDF(in tabID: String, comparison: Bool, to file: ReaderDirectBook) -> Bool {
        guard file.book.format == .pdf, selection == .book(tabID),
              let index = books.firstIndex(where: { $0.id == tabID && $0.format == .pdf }),
              let slot = order.firstIndex(of: .book(tabID)),
              !books.contains(where: { $0.id == file.id || $0.comparisonFile?.id == file.id }) else { return false }
        let current = books[index]
        if comparison {
            guard current.comparisonID != nil else { return false }
            books[index].comparisonFile = file
            books[index].comparison = .book(file.id)
        } else {
            books[index] = Book(id: file.id, viewID: current.viewID, title: file.book.title, format: .pdf,
                                comparison: current.comparison, direct: file, comparisonFile: current.comparisonFile)
            order[slot] = .book(file.id)
            select(.book(file.id))
        }
        return true
    }

    private mutating func open(_ book: Book) {
        if !books.contains(where: { $0.id == book.id }) {
            books.append(book)
            if case .newTab = selection, let index = order.firstIndex(of: selection) {
                order[index] = .book(book.id)
            } else {
                order.append(.book(book.id))
            }
        }
        select(.book(book.id))
    }

    mutating func openNote(_ id: UUID, title: String) {
        switch selection {
        case .newTab, .note: break
        case .library, .book: return
        }
        let tab = Selection.note(id)
        if noteTitles[id] == nil {
            guard let index = order.firstIndex(of: selection) else { return }
            if case .note(let previous) = selection { noteTitles.removeValue(forKey: previous) }
            order[index] = tab
        }
        noteTitles[id] = title
        select(tab)
    }

    mutating func reconcileNotes(with titles: [UUID: String]) {
        for tab in order {
            guard case .note(let id) = tab else { continue }
            if let title = titles[id] { noteTitles[id] = title }
            else { close(tab) }
        }
    }

    mutating func select(_ tab: Selection) {
        guard tab == .library || order.contains(tab) else { return }
        if case .book(let id) = tab { lastSelectedBookID = id }
        selection = tab
    }

    mutating func close(_ id: String) {
        close(.book(id))
    }

    mutating func close(_ tab: Selection) {
        guard let index = order.firstIndex(of: tab) else { return }
        order.remove(at: index)
        if case .book(let id) = tab { books.removeAll { $0.id == id } }
        if case .note(let id) = tab { noteTitles.removeValue(forKey: id) }
        if selection == tab {
            select(order.isEmpty ? .library : order[min(index, order.count - 1)])
        }
    }

    mutating func compare(_ primary: ReaderBook, with secondary: ReaderBook) {
        guard primary.removedAt == nil, secondary.removedAt == nil,
              primary.format == .pdf, secondary.format == .pdf else { return }
        open(primary)
        setComparison(secondary, in: primary.id)
    }

    mutating func setComparison(_ secondary: ReaderBook?, in primaryID: String) {
        if let secondary, secondary.format != .pdf || secondary.removedAt != nil { return }
        updateComparison(secondary.map { .book($0.id) } ?? .none, in: primaryID)
    }

    mutating func chooseComparison(in primaryID: String) {
        updateComparison(.choosing, in: primaryID)
    }

    mutating func replacePrimaryPDF(in tabID: String, with book: ReaderBook) {
        guard book.format == .pdf, book.removedAt == nil,
              let index = books.firstIndex(where: { $0.id == tabID && $0.format == .pdf }) else { return }
        books[index].replacementPDFID = book.id == tabID ? nil : book.id
        books[index].title = book.title
    }

    private mutating func updateComparison(_ comparison: Book.Comparison, in primaryID: String) {
        guard let index = books.firstIndex(where: { $0.id == primaryID && $0.format == .pdf }) else { return }
        books[index].comparisonFile = nil
        books[index].comparison = comparison
    }

    mutating func reconcile(with available: [ReaderBook]) {
        let availableByID = Dictionary(available.lazy.filter { $0.removedAt == nil }.map { ($0.id, $0) },
                                       uniquingKeysWith: { first, _ in first })
        books = books.compactMap { tab in
            guard let book = tab.direct?.book ?? availableByID[tab.id] else { return nil }
            var comparison = tab.comparison
            if book.format != .pdf || (tab.comparisonFile == nil && tab.comparisonID.map { availableByID[$0]?.format != .pdf } ?? false) {
                comparison = .none
            }
            let replacement = tab.replacementPDFID.flatMap { availableByID[$0] }.flatMap { $0.format == .pdf ? $0 : nil }
            return Book(id: tab.id, viewID: tab.viewID, title: replacement?.title ?? book.title, format: book.format,
                        comparison: comparison, replacementPDFID: replacement?.id, direct: tab.direct,
                        comparisonFile: comparison == .none ? nil : tab.comparisonFile)
        }
        let openIDs = Set(books.map(\.id))
        order.removeAll { tab in
            if case .book(let id) = tab { return !openIDs.contains(id) }
            return false
        }
        if case .book(let id) = selection, !openIDs.contains(id) { selection = .library }
    }
}
