import Foundation

struct ReaderTabs {
    enum Selection: Hashable {
        case library
        case book(String)
    }

    struct Book: Identifiable {
        let id: String
        let title: String
        let format: ReaderFormat
        var comparisonID: String?
    }

    private(set) var books: [Book] = []
    private(set) var selection = Selection.library

    mutating func open(_ book: ReaderBook) {
        guard book.removedAt == nil else { return }
        if !books.contains(where: { $0.id == book.id }) {
            books.append(Book(id: book.id, title: book.title, format: book.format))
        }
        selection = .book(book.id)
    }

    mutating func select(_ tab: Selection) {
        if case .book(let id) = tab, !books.contains(where: { $0.id == id }) { return }
        selection = tab
    }

    mutating func close(_ id: String) {
        guard let index = books.firstIndex(where: { $0.id == id }) else { return }
        books.remove(at: index)
        if selection == .book(id) {
            selection = books.isEmpty ? .library : .book(books[min(index, books.count - 1)].id)
        }
    }

    mutating func compare(_ primary: ReaderBook, with secondary: ReaderBook) {
        guard primary.removedAt == nil, secondary.removedAt == nil,
              primary.format == .pdf, secondary.format == .pdf else { return }
        open(primary)
        setComparison(secondary, in: primary.id)
    }

    mutating func setComparison(_ secondary: ReaderBook?, in primaryID: String) {
        guard let index = books.firstIndex(where: { $0.id == primaryID && $0.format == .pdf }) else { return }
        if let secondary, secondary.format != .pdf || secondary.removedAt != nil { return }
        books[index].comparisonID = secondary?.id
    }

    mutating func reconcile(with available: [ReaderBook]) {
        let availableByID = Dictionary(available.lazy.filter { $0.removedAt == nil }.map { ($0.id, $0) },
                                       uniquingKeysWith: { first, _ in first })
        books = books.compactMap { tab in
            guard let book = availableByID[tab.id] else { return nil }
            let comparison = tab.comparisonID.flatMap { availableByID[$0] }.flatMap { $0.format == .pdf ? $0.id : nil }
            return Book(id: book.id, title: book.title, format: book.format,
                        comparisonID: book.format == .pdf ? comparison : nil)
        }
        if case .book(let id) = selection, availableByID[id] == nil { selection = .library }
    }
}
