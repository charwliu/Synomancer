import SwiftUI
#if os(macOS)
import AppKit
#endif

struct ReaderCommandActions: Equatable, Sendable {
    typealias Action = @MainActor () -> Void

    #if os(macOS)
    var desktop = ReaderMenuActions()
    #endif
    let owner: UUID
    var find: Action?
    var back: Action?
    var forward: Action?
    var goToPage: Action?
    var highlight: Action?
    var saveForm: Action?
    var savePDF: Action?
    var savePDFAs: Action?
    var modifiedPDF = false
    var supportsPDFHistory = false
    var undoPDFEdit: Action?
    var redoPDFEdit: Action?
    var exportTitle: LocalizedStringResource
    var export: Action?
    var reading: ReaderSpeechActions?

    private var availability: [Bool] {
        [find != nil, back != nil, forward != nil, goToPage != nil, highlight != nil, saveForm != nil, export != nil,
         savePDF != nil, savePDFAs != nil, supportsPDFHistory, undoPDFEdit != nil, redoPDFEdit != nil]
    }

    static func == (lhs: Self, rhs: Self) -> Bool {
        #if os(macOS)
        guard lhs.desktop == rhs.desktop else { return false }
        #endif
        return lhs.owner == rhs.owner && lhs.modifiedPDF == rhs.modifiedPDF && lhs.exportTitle.key == rhs.exportTitle.key
            && lhs.availability == rhs.availability && lhs.reading == rhs.reading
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
        record(direct.source.url, id: direct.id)
    }

    func record(_ url: URL, id: String) {
        let scoped: Data?
        #if os(macOS)
        scoped = try? url.bookmarkData(options: [.withSecurityScope, .securityScopeAllowOnlyReadAccess],
                                       includingResourceValuesForKeys: nil, relativeTo: nil)
        #else
        scoped = nil
        #endif
        guard let bookmark = scoped ?? (try? url.bookmarkData(options: .minimalBookmark, includingResourceValuesForKeys: nil,
                                                              relativeTo: nil)) else { return }
        let folder = url.deletingLastPathComponent()
        let entry = Entry(id: id, name: url.lastPathComponent, folder: folder.path,
                          bookmark: bookmark, scoped: scoped != nil)
        let resolvedFolder = folder.resolvingSymlinksInPath().path
        entries.removeAll { previous in
            previous.id == entry.id || (previous.name == entry.name &&
                URL(fileURLWithPath: previous.folder, isDirectory: true).resolvingSymlinksInPath().path == resolvedFolder)
        }
        entries.insert(entry, at: 0)
        if entries.count > 12 { entries.removeLast(entries.count - 12) }
        UserDefaults.standard.set(try? JSONEncoder().encode(entries), forKey: Self.defaultsKey)
    }

    func clear() {
        entries.removeAll()
        UserDefaults.standard.removeObject(forKey: Self.defaultsKey)
    }

    func title(for entry: Entry) -> String {
        guard entries.contains(where: { $0.id != entry.id && $0.name == entry.name }) else { return entry.name }
        let folder = URL(fileURLWithPath: entry.folder, isDirectory: false).userVisiblePath
        return "\(entry.name) — \(folder)"
    }
}

#if os(macOS)
struct ReaderMenuActions: Equatable, Sendable {
    enum Item {
        case single, spread, cover, grid, noSplit, vertical, horizontal
        case bookmarks, outline, summary, thumbnails, hidePanel, pinToolbar
        case annotate, edit, scan, fill, export, hideTools, zoomIn, zoomOut, actual, fitPage, fitWidth, panZoom
        case system, light, dark, paper, appearance, previous, next, first, last, bookmark
        case highlight, underline, strike, pen, eraser, note, textBox, callout, shape, stamp, signature
        case text, image, link, redact, split, insert, append, rotateLeft, rotateRight, addOutline
        case ellipse, line, arrow, doubleArrow, rotateStampLeft, rotateStampRight, rotateStampHalf, clearAnnotations
        case nextChapter, previousChapter, chapterEnd, chapterStart
        case up, down, selectAll, contentSelection, yellow, red, orange, green, purple
        case copy, paste, extract, delete, resize, pageSize
        case recognizeCurrent, recognizeSelected, recognizeRegion, recognizeAll, cancelRecognition
        case recognizedText, review, searchable
        case original, flattened, translate, ai
    }

    private var actions: [Item: ReaderCommandActions.Action] = [:]
    private(set) var checked: Set<Item> = []
    var share: (@MainActor () -> AnyView)?
    var summaryExport: (@MainActor () -> AnyView)?
    var languages: (@MainActor () -> AnyView)?

    subscript(_ item: Item) -> ReaderCommandActions.Action? {
        get { actions[item] }
        set { actions[item] = newValue }
    }

    mutating func toggle(_ item: Item, _ active: Bool, _ action: @escaping ReaderCommandActions.Action) {
        if active { checked.insert(item) }
        actions[item] = action
    }

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.actions.keys == rhs.actions.keys && lhs.checked == rhs.checked
            && (lhs.share == nil) == (rhs.share == nil) && (lhs.summaryExport == nil) == (rhs.summaryExport == nil)
            && (lhs.languages == nil) == (rhs.languages == nil)
    }
}

#endif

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
            Menu(String(appLocalized: "Open Recent")) {
                ForEach(recent.entries) { entry in
                    Button(recent.title(for: entry)) { openRecent(entry) }
                }
                if !recent.entries.isEmpty { Divider() }
                Button(String(appLocalized: "Clear Menu")) { recent.clear() }.disabled(recent.entries.isEmpty)
            }
            Divider()
            command("Import Books", importBooks, key: "o", modifiers: [.command, .shift])
            #if os(macOS)
            // Our Window/WindowGroup scenes do not create a DocumentGroup
            // save section. Append to the existing File > Open group.
            Divider()
            command("Save", book?.savePDF, key: "s")
            command("Save As…", book?.savePDFAs, key: "s", modifiers: [.command, .shift])
            Divider()
            command(book?.exportTitle ?? "Export", book?.export, key: "e", modifiers: [.command, .shift])
            if menu[.original] != nil { item("Export Original PDF", .original) }
            item("Export Flattened Copy", .flattened)
            if let summaryExport = menu.summaryExport { summaryExport() }
            if let share = menu.share { share() }
            #endif
        }
        CommandGroup(after: .undoRedo) {
            if let book, book.supportsPDFHistory {
                Button(String(appLocalized: "Undo PDF Edit")) { book.undoPDFEdit?() }.disabled(book.undoPDFEdit == nil)
                    #if os(iOS)
                    .keyboardShortcut("z", modifiers: .command)
                    #endif
                Button(String(appLocalized: "Redo PDF Edit")) { book.redoPDFEdit?() }.disabled(book.redoPDFEdit == nil)
                    #if os(iOS)
                    .keyboardShortcut("z", modifiers: [.command, .shift])
                    #endif
            }
        }
        #if os(macOS)
        CommandGroup(after: .pasteboard) {
            Divider()
            pageItems
            Divider()
            item("Rotate Annotation 90° Left", .rotateStampLeft, key: "l", modifiers: [.shift, .command])
            item("Rotate Annotation 90° Right", .rotateStampRight, key: "r", modifiers: [.shift, .command])
            item("Rotate Annotation 180°", .rotateStampHalf)
            Divider()
            item("Add Bookmark", .bookmark, key: "d")
            item("Add Outline Item", .addOutline, key: "d", modifiers: [.command, .shift])
            Divider()
            item("Remove All Annotations", .clearAnnotations)
            Divider()
            Menu(String(appLocalized: "Find")) { command("Search in Book", book?.find, key: "f") }
            item("Translate Selection", .translate)
            Menu(String(appLocalized: "Read Aloud")) {
                ReaderSpeechMenuItems(actions: book?.reading)
            }
            .disabled(book?.reading == nil)
        }
        CommandGroup(before: .toolbar) { viewItems }
        CommandMenu(String(appLocalized: "Annotate")) { annotationItems }
        CommandMenu(String(appLocalized: "Edit PDF")) { editingItems }
        CommandMenu(String(appLocalized: "Scan & OCR")) { recognitionItems }
        CommandMenu(String(appLocalized: "Go")) {
            item("Previous Page", .previous, key: menu[.chapterStart] == nil ? .upArrow : nil, modifiers: .option)
            item("Next Page", .next, key: menu[.chapterStart] == nil ? .downArrow : nil, modifiers: .option)
            item("First Page", .first, key: .home, modifiers: [])
            item("Last Page", .last, key: .end, modifiers: [])
            item("Up", .up, key: .upArrow, modifiers: [])
            item("Down", .down, key: .downArrow, modifiers: [])
            Divider()
            command("Go to Page…", book?.goToPage, key: "g", modifiers: [.command, .option])
            if menu[.chapterStart] != nil {
                Divider()
                item("Next Chapter", .nextChapter, key: .rightArrow, modifiers: .option)
                item("Previous Chapter", .previousChapter, key: .leftArrow, modifiers: .option)
                item("End of Chapter", .chapterEnd, key: .downArrow, modifiers: .option)
                item("Beginning of Chapter", .chapterStart, key: .upArrow, modifiers: .option)
            }
            Divider()
            command("Back to Page…", book?.back, key: "[")
            command("Forward to Page…", book?.forward, key: "]")
        }
        CommandGroup(after: .windowSize) { item("AI", .ai) }
        CommandGroup(after: .help) {
            Button(String(appLocalized: "Keyboard Shortcuts")) { openWindow(id: "keyboard-shortcuts") }
        }
        #else
        CommandMenu(String(appLocalized: "Go")) {
            command("Search in Book", book?.find, key: "f")
            command("Go to Page", book?.goToPage, key: "g", modifiers: [.command, .option])
            command("Go Back", book?.back, key: "[")
            command("Go Forward", book?.forward, key: "]")
            Divider()
            command("Highlight Selection", book?.highlight, key: "h", modifiers: [.command, .shift])
            command("Save Form Changes", book?.saveForm, key: "s")
            command(book?.exportTitle ?? "Export", book?.export, key: "e", modifiers: [.command, .shift])
        }
        #endif
    }

    #if os(macOS)
    private var menu: ReaderMenuActions { book?.desktop ?? ReaderMenuActions() }

    // Only the static, non-interpolated reader menu labels belong in this cache.
    // Action closures and check marks always come from the current focused book.
    @MainActor private static var labels: [String: String] = [:]

    @MainActor private func menuLabel(_ title: LocalizedStringResource) -> String {
        let language = AppInterfaceLanguageSettings.shared.language
        let key = language.rawValue + ":" + title.key
        if let cached = Self.labels[key] { return cached }
        var localized = title
        localized.locale = language.locale
        let label = String(localized: localized)
        Self.labels[key] = label
        return label
    }

    @ViewBuilder
    private func item(_ title: LocalizedStringResource, _ id: ReaderMenuActions.Item,
                      check: Bool = false, key: KeyEquivalent? = nil, modifiers: EventModifiers = .command) -> some View {
        let source = menu
        let action = source[id]
        Group {
            if check {
                Toggle(menuLabel(title), isOn: Binding(get: { source.checked.contains(id) }, set: { _ in action?() }))
            } else {
                Button(menuLabel(title)) { action?() }
            }
        }
        .disabled(action == nil)
        .keyboardShortcut(key.map { SwiftUI.KeyboardShortcut($0, modifiers: modifiers) })
    }

    @ViewBuilder
    private var viewItems: some View {
        item("Single Page", .single, check: true, key: "1")
        item("Two Pages", .spread, check: true, key: "2")
        item("Two Pages but First Single", .cover, check: true, key: "3")
        item("Page Thumbnails", .grid, check: true, key: "4")
        Divider()
        Menu(String(appLocalized: "Split View")) {
            item("No Split", .noSplit, check: true)
            item("Vertical", .vertical, check: true)
            item("Horizontal", .horizontal, check: true)
        }.disabled(menu[.noSplit] == nil)
        Divider()
        item("Bookmarks", .bookmarks, check: true, key: "1", modifiers: [.option, .command])
        item("Outline", .outline, check: true, key: "2", modifiers: [.option, .command])
        item("Annotation Summary", .summary, check: true, key: "3", modifiers: [.option, .command])
        item("Thumbnails Panel", .thumbnails, check: true, key: "4", modifiers: [.option, .command])
        item("Hide Left Panel", .hidePanel, key: "0", modifiers: [.option, .command])
        Divider()
        item("Always Show Toolbar", .pinToolbar, check: true)
        Divider()
        item("Annotate", .annotate, check: true)
        item("Edit", .edit, check: true)
        item("Scan & OCR", .scan, check: true)
        item("Fill & Sign", .fill, check: true)
        item("Export", .export, check: true)
        item("Hide Tools", .hideTools)
        Divider()
        Menu(String(appLocalized: "Zoom")) {
            item("Zoom In", .zoomIn, key: "+")
            item("Zoom Out", .zoomOut, key: "-")
            item("Actual Size", .actual, key: "0")
            Divider()
            item("Fit Page", .fitPage)
            item("Fit Width", .fitWidth)
            item("Pan & Zoom", .panZoom)
        }.disabled(menu[.actual] == nil)
        Menu(String(appLocalized: "Theme")) {
            if menu[.system] != nil { item("System", .system, check: true) }
            item("Light", .light, check: true)
            if menu[.paper] != nil { item("Paper", .paper, check: true) }
            item("Dark", .dark, check: true)
            if menu[.appearance] != nil {
                Divider()
                item("Appearance", .appearance)
            }
        }.disabled(menu[.light] == nil)
        Divider()
    }

    @ViewBuilder
    private var annotationItems: some View {
        let keys: EventModifiers = [.control, .command]
        item("Highlight", .highlight, key: "h", modifiers: keys)
        item("Underline", .underline, key: "u", modifiers: keys)
        item("Strikeout", .strike, key: "s", modifiers: keys)
        Divider()
        item("Text", .textBox, key: "t", modifiers: keys)
        item("Pen", .pen, key: "p", modifiers: keys)
        item("Eraser", .eraser, key: "e", modifiers: keys)
        Divider()
        item("Note", .note, key: "n", modifiers: keys)
        item("Stamp", .stamp)
        item("Signature", .signature)
        Divider()
        item("Rectangle", .shape, key: "r", modifiers: keys)
        item("Oval", .ellipse, key: "o", modifiers: keys)
        item("Line", .line, key: "l", modifiers: keys)
        item("Arrow", .arrow, key: "a", modifiers: keys)
        item("Double Arrow", .doubleArrow, key: "d", modifiers: keys)
        item("Callout", .callout)
        Divider()
        Menu(String(appLocalized: "Color")) {
            item("Yellow", .yellow, check: true)
            item("Red", .red, check: true)
            item("Orange", .orange, check: true)
            item("Green", .green, check: true)
            item("Purple", .purple, check: true)
        }.disabled(menu[.yellow] == nil)
        Divider()
        item("Content Selection", .contentSelection)
        command("Highlight Selection", book?.highlight, key: "h", modifiers: [.command, .shift])
    }

    @ViewBuilder
    private var pageItems: some View {
        let inGrid = menu.checked.contains(.grid) || menu[.pageSize] != nil
        item("Page Resize", .resize)
        item("Insert Blank Page", .insert)
        item("Append File", .append)
        if inGrid {
            item(menu.checked.contains(.pageSize) ? "Hide Page Size" : "Show Page Size", .pageSize)
            Divider()
            item("Select All Pages", .selectAll)
            item("Copy Pages", .copy)
            item("Paste Pages", .paste)
            item("Extract", .extract)
            item("Delete Pages", .delete)
        }
        Divider()
        item(inGrid ? "Rotate Left" : "Rotate Current Page Left", .rotateLeft, key: "l")
        item(inGrid ? "Rotate Right" : "Rotate Current Page Right", .rotateRight, key: "r")
    }

    @ViewBuilder
    private var editingItems: some View {
        item("Text", .text)
        item("Image", .image)
        item("Link", .link)
        item("Redact", .redact)
        Divider()
        item("Fill & Sign", .fill)
        item("Split Before Current Page", .split)
    }

    @ViewBuilder
    private var recognitionItems: some View {
        item("Content Selection", .contentSelection)
        Divider()
        if let languages = menu.languages { languages() }
        item("Recognize Current Page", .recognizeCurrent)
        item("Recognize Selected Pages", .recognizeSelected)
        item("Recognize Page Region", .recognizeRegion)
        item("Recognize Entire PDF", .recognizeAll)
        if menu[.cancelRecognition] != nil { item("Cancel Recognition", .cancelRecognition) }
        Divider()
        item("View Recognized Text", .recognizedText)
        item("Review Last Recognition", .review)
        item("Export Last Recognition as Searchable PDF", .searchable)
    }

    private func chooseBooks() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = ReaderFormat.allCases.map(\.contentType)
        panel.allowsMultipleSelection = true
        panel.prompt = String(appLocalized: "Open")
        guard panel.runModal() == .OK else { return }
        for url in panel.urls { ReaderLibraryPresentation.open(url, using: openWindow) }
    }

    #endif

    private func openRecent(_ entry: ReaderRecentBooks.Entry) {
        #if os(macOS)
        do {
            let url = try entry.resolve()
            guard ReaderLibraryPresentation.open(url, using: openWindow) else { throw ReaderFailure.invalidFormat }
        } catch {
            let alert = NSAlert()
            alert.messageText = String(appLocalized: "Could Not Open Book")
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
            Text(verbatim: String(appLocalized: name))
        }
        .keyboardShortcut(key, modifiers: modifiers)
        .disabled(action == nil)
    }
}
