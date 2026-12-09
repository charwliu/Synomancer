import SwiftUI
#if os(macOS)
import AppKit
#endif

struct ReaderCommandActions: Equatable, Sendable {
    typealias Action = @MainActor () -> Void

    let owner: UUID
    var find: Action?
    var back: Action?
    var forward: Action?
    var goToPage: Action?
    var highlight: Action?
    var saveForm: Action?
    var supportsPDFHistory = false
    var undoPDFEdit: Action?
    var redoPDFEdit: Action?
    var exportTitle: LocalizedStringResource
    var export: Action?

    private var availability: [Bool] {
        [find != nil, back != nil, forward != nil, goToPage != nil, highlight != nil, saveForm != nil, export != nil,
         supportsPDFHistory, undoPDFEdit != nil, redoPDFEdit != nil]
    }

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.owner == rhs.owner && lhs.exportTitle.key == rhs.exportTitle.key && lhs.availability == rhs.availability
    }
}

struct ReaderBookCommandsPreference: PreferenceKey {
    static let defaultValue: ReaderCommandActions? = nil

    static func reduce(value: inout ReaderCommandActions?, nextValue: () -> ReaderCommandActions?) {
        if let current = nextValue() { value = current }
    }
}

extension FocusedValues {
    @Entry var readerImportBooks: ReaderCommandActions.Action? = nil
    @Entry var readerBookCommands: ReaderCommandActions? = nil
}

#if os(iOS)
struct ReaderOpenBooksActions {
    let choose: ReaderCommandActions.Action
    let reopen: @MainActor (ReaderRecentBooks.Entry) -> Void
}

private struct ReaderOpenBooksKey: FocusedValueKey {
    typealias Value = ReaderOpenBooksActions
}

extension FocusedValues {
    var readerOpenBooks: ReaderOpenBooksActions? {
        get { self[ReaderOpenBooksKey.self] }
        set { self[ReaderOpenBooksKey.self] = newValue }
    }
}
#endif

@MainActor @Observable
final class ReaderRecentBooks {
    static let shared = ReaderRecentBooks()
    private static let defaultsKey = "readerRecentDirectFiles"

    struct Entry: Codable, Identifiable {
        let id: String
        let name: String
        let folder: String
        let bookmark: Data
        let scoped: Bool

        func resolve() throws -> URL {
            #if os(macOS)
            let options: URL.BookmarkResolutionOptions = scoped ? [.withSecurityScope, .withoutUI] : [.withoutUI]
            #else
            let options: URL.BookmarkResolutionOptions = [.withoutUI]
            #endif
            var stale = false
            return try URL(resolvingBookmarkData: bookmark, options: options, relativeTo: nil, bookmarkDataIsStale: &stale)
        }
    }

    private(set) var entries: [Entry] = {
        guard let data = UserDefaults.standard.data(forKey: ReaderRecentBooks.defaultsKey) else { return [] }
        return (try? JSONDecoder().decode([Entry].self, from: data)) ?? []
    }()

    func record(_ direct: ReaderDirectBook) {
        let url = direct.source.url
        let scoped: Data?
        #if os(macOS)
        scoped = try? url.bookmarkData(options: [.withSecurityScope, .securityScopeAllowOnlyReadAccess],
                                       includingResourceValuesForKeys: nil, relativeTo: nil)
        #else
        scoped = nil
        #endif
        guard let bookmark = scoped ?? (try? url.bookmarkData(options: .minimalBookmark, includingResourceValuesForKeys: nil,
                                                              relativeTo: nil)) else { return }
        let entry = Entry(id: direct.id, name: url.lastPathComponent, folder: url.deletingLastPathComponent().path,
                          bookmark: bookmark, scoped: scoped != nil)
        entries.removeAll { $0.id == entry.id }
        entries.insert(entry, at: 0)
        if entries.count > 12 { entries.removeLast(entries.count - 12) }
        UserDefaults.standard.set(try? JSONEncoder().encode(entries), forKey: Self.defaultsKey)
    }

    func clear() {
        entries.removeAll()
        UserDefaults.standard.removeObject(forKey: Self.defaultsKey)
    }

    func title(for entry: Entry) -> String {
        entries.contains { $0.id != entry.id && $0.name == entry.name } ? "\(entry.name) — \(entry.folder)" : entry.name
    }
}

struct ReaderCommands: Commands {
    @FocusedValue(\.readerImportBooks) private var importBooks
    @FocusedValue(\.readerBookCommands) private var book
    @State private var recent = ReaderRecentBooks.shared
    #if os(macOS)
    @Environment(\.openWindow) private var openWindow
    #else
    @FocusedValue(\.readerOpenBooks) private var openBooks
    #endif

    var body: some Commands {
        CommandGroup(after: .newItem) {
            #if os(macOS)
            command("Open…", chooseBooks, key: "o")
            #else
            command("Open…", openBooks?.choose, key: "o")
            #endif
            Menu("Open Recent") {
                ForEach(recent.entries) { entry in
                    Button(recent.title(for: entry)) { openRecent(entry) }
                }
                if !recent.entries.isEmpty { Divider() }
                Button("Clear Menu") { recent.clear() }.disabled(recent.entries.isEmpty)
            }
            Divider()
            command("Import Books", importBooks, key: "o", modifiers: [.command, .shift])
        }
        CommandGroup(after: .undoRedo) {
            if let book, book.supportsPDFHistory {
                Button("Undo PDF Edit") { book.undoPDFEdit?() }.disabled(book.undoPDFEdit == nil)
                Button("Redo PDF Edit") { book.redoPDFEdit?() }.disabled(book.redoPDFEdit == nil)
            }
        }
        CommandMenu("Reader") {
            command("Search in Book", book?.find, key: "f")
            command("Go to Page", book?.goToPage, key: "g", modifiers: [.command, .option])
            command("Go Back", book?.back, key: "[")
            command("Go Forward", book?.forward, key: "]")
            Divider()
            command("Highlight Selection", book?.highlight, key: "h", modifiers: [.command, .shift])
            command("Save Form Changes", book?.saveForm, key: "s")
            command(book?.exportTitle ?? "Export", book?.export, key: "e", modifiers: [.command, .shift])
        }
    }

    #if os(macOS)
    private func chooseBooks() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = ReaderFormat.allCases.map(\.contentType)
        panel.allowsMultipleSelection = true
        panel.prompt = String(localized: "Open")
        guard panel.runModal() == .OK else { return }
        for url in panel.urls { _ = ReaderLibraryPresentation.shared.enqueue(url) }
        openWindow(id: "reader-library")
    }

    #endif

    private func openRecent(_ entry: ReaderRecentBooks.Entry) {
        #if os(macOS)
        do {
            let url = try entry.resolve()
            guard ReaderLibraryPresentation.shared.enqueue(url) else { throw ReaderFailure.invalidFormat }
            openWindow(id: "reader-library")
        } catch {
            let alert = NSAlert()
            alert.messageText = String(localized: "Could Not Open Book")
            alert.informativeText = "\(entry.name)\n\(error.localizedDescription)"
            alert.runModal()
        }
        #else
        openBooks?.reopen(entry)
        #endif
    }

    private func command(_ name: LocalizedStringResource, _ action: ReaderCommandActions.Action?, key: KeyEquivalent,
                         modifiers: EventModifiers = .command) -> some View {
        Button {
            action?()
        } label: {
            Text(name)
        }
        .keyboardShortcut(key, modifiers: modifiers)
        .disabled(action == nil)
    }
}
