import Observation
import SwiftUI
import WebKit
#if os(macOS)
import CoreServices
#endif

struct ReaderWebBookView: View {
    let file: URL
    let book: ReaderBook
    let jump: ReaderBookmark?
    let onLocation: (ReaderLocation, Bool, Bool) -> Void
    let bookmarkPanel: ReaderBookmarkPanel?
    @State private var session: ReaderWebSession
    @ObservedObject private var speech = SpeechSynthesizer.shared
    @State private var sidebarSection: ReaderSidebarSection?
    @State private var query = ""
    @State private var appearance = ReaderWebAppearance()
    @State private var showingAppearance = false
    @State private var showingOriginalPages = false
    @State private var editingNote = false
    @State private var noteText = ""
    @State private var noteTarget: ReaderTextMark?
    @State private var editingExistingNote = false
    @State private var lookup: ReaderDictionaryTerm?
    @State private var exportingNotes = false
    @State private var notesExport: ReaderMarkdownNotes?
    @State private var exportError: String?
    @Environment(\.openURL) private var openURL
    @Environment(\.readerTabIsActive) private var isTabActive
    @Environment(\.readerControls) private var controls

    init(file: URL, book: ReaderBook, jump: ReaderBookmark?, library: ReaderLibrary,
         onLocation: @escaping (ReaderLocation, Bool, Bool) -> Void, bookmarkPanel: ReaderBookmarkPanel? = nil) {
        self.file = file
        self.book = book
        self.jump = jump
        self.onLocation = onLocation
        self.bookmarkPanel = bookmarkPanel
        _session = State(initialValue: ReaderWebSession(library: library))
    }

    private var readerAndSidebar: some View {
        ReaderSidebarLayout(section: $sidebarSection,
                            sections: bookmarkPanel == nil ? [.contents, .annotations, .search]
                                : [.contents, .bookmarks, .annotations, .search]) {
            readingContent
        } panel: { section, didNavigate in
            switch section {
            case .contents: contents(didNavigate: didNavigate)
            case .bookmarks: bookmarkPanel?.content(afterSelection: didNavigate)
            case .annotations: notes(didNavigate: didNavigate)
            case .search: searchPanel(didNavigate: didNavigate)
            case .pages: EmptyView()
            }
        }
        .accessibilityAction(named: Text("Show or Hide Reading Controls")) {
            if isTabActive { controls?.toggle() }
        }
        .toolbar { readerToolbar }
    }

    private var readingContent: some View {
        ZStack {
            if let webView = session.browser {
                ReaderWebPlatformView(view: webView)
            }
            if let error = session.error {
                ContentUnavailableView("Could Not Read Book", systemImage: "book.closed",
                                       description: Text(error))
                    .background(.background)
            } else if !session.ready {
                ProgressView("Opening Book")
            }
        }
    }

    @ToolbarContentBuilder
    private var readerToolbar: some ToolbarContent {
        if isTabActive && controls?.hidden != true {
            ToolbarItemGroup {
                ReaderSidebarToggle(section: $sidebarSection).disabled(!session.ready)
                Button("Search in Book", systemImage: "magnifyingglass") {
                    sidebarSection = sidebarSection == .search ? nil : .search
                }
                    .disabled(!session.ready)
                    .keyboardShortcut("f")
                Menu("Highlights and Notes", systemImage: "highlighter") {
                    Button("Copy Selection", systemImage: "document.on.document") { copySelection() }
                        .disabled(session.selectedLocation?.quote?.isEmpty != false)
                    Button("Look Up Selection", systemImage: "character.book.closed") {
                        if let lookupTerm { lookup = ReaderDictionaryTerm(text: lookupTerm) }
                    }.disabled(lookupTerm == nil)
                    Menu("Highlight Selection") {
                        ForEach(ReaderTextMark.Color.allCases) { color in
                            Button(color.name) { session.addTextMark(color: color) }
                        }
                    }
                    .disabled(session.selectedLocation == nil)
                    Button("Add Note") {
                        if let location = session.selectedLocation {
                            edit(ReaderTextMark(bookID: book.id, location: location, color: .yellow), existing: false)
                        }
                    }
                    .disabled(session.selectedLocation == nil)
                    Divider()
                    Button("Show Highlights and Notes") { sidebarSection = .annotations }
                    Button("Export Notes as Markdown") { exportNotes() }.disabled(session.marks.isEmpty)
                }
                .disabled(!session.ready)
                readingMenu
                Button("Appearance", systemImage: "textformat.size") { showingAppearance.toggle() }
                    .disabled(!session.ready)
                    .popover(isPresented: $showingAppearance) {
                        ReaderWebAppearanceView(appearance: $appearance, fixed: session.fixed)
                    }
                Menu("Jump History", systemImage: "arrow.turn.up.left") {
                    Button("Go Back", systemImage: "arrow.left") { session.navigate("back") }
                        .disabled(!session.canGoBack)
                    Button("Go Forward", systemImage: "arrow.right") { session.navigate("forward") }
                        .disabled(!session.canGoForward)
                }
                .disabled(!session.canGoBack && !session.canGoForward)
                Button("Previous Page", systemImage: "chevron.left") { session.navigate("previous") }
                    .disabled(!session.ready)
                Button("Next Page", systemImage: "chevron.right") { session.navigate("next") }
                    .disabled(!session.ready)
            }
        }
    }

    var body: some View {
        readerAndSidebar
        .task {
            appearance = await session.loadAppearance(for: book.id)
            guard !Task.isCancelled else { return }
            session.open(file: file, book: book, appearance: appearance, location: onLocation) { url in openURL(url) }
        }
        .onChange(of: appearance) { _, settings in
            if session.ready { session.applyAppearance(settings) }
        }
        .onChange(of: jump) { _, value in
            if let target = value?.location.selector { session.navigate("location", target) }
        }
        .onChange(of: isTabActive, initial: true) { _, active in
            if active, let controls {
                session.toggleReadingControls = { [weak controls] in controls?.toggle() }
            } else {
                session.toggleReadingControls = nil
            }
        }
        .onChange(of: isTabActive) { _, active in
            if !active {
                session.cancelSpeechPreparation()
                showingAppearance = false
                if let browser = session.browser {
                    #if os(macOS)
                    if let responder = browser.window?.firstResponder as? NSView, responder.isDescendant(of: browser) {
                        _ = browser.window?.makeFirstResponder(nil)
                    }
                    #else
                    session.cancelPageTurn()
                    browser.endEditing(true)
                    #endif
                }
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .readerLibraryChanged)) { _ in
            Task { await session.reloadMarks() }
        }
        .sheet(item: $lookup) { item in ReaderDictionaryView(term: item.text) }
        .fileExporter(isPresented: $exportingNotes, document: notesExport, contentType: ReaderMarkdownNotes.contentType,
                      defaultFilename: String(localized: "\(book.title) Notes.md")) { result in
            notesExport = nil
            if case .failure(let error) = result { exportError = error.localizedDescription }
        }
        .alert("Book Note", isPresented: $editingNote) {
            TextField("Note", text: $noteText)
            Button("Cancel", role: .cancel) {}
            Button("Save") {
                if var mark = noteTarget {
                    mark.note = String(noteText.prefix(4_000))
                    session.saveTextMark(mark, existing: editingExistingNote)
                }
            }
        }
        .alert("Notes", isPresented: Binding(get: { session.markError != nil },
                                             set: { if !$0 { session.clearMarkError() } })) {
            Button("OK", role: .cancel) { session.clearMarkError() }
        } message: {
            Text(session.markError ?? "")
        }
        .alert("Reading Preferences", isPresented: Binding(get: { session.appearanceError != nil },
            set: { if !$0 { session.clearAppearanceError() } })) {
            Button("OK", role: .cancel) { session.clearAppearanceError() }
        } message: { Text(session.appearanceError ?? "") }
        .alert("Search in Book", isPresented: Binding(get: { session.searchNavigationError != nil },
            set: { if !$0 { session.clearSearchNavigationError() } })) {
            Button("OK") { session.clearSearchNavigationError() }
        } message: { Text(session.searchNavigationError ?? "") }
        .alert("Read Aloud", isPresented: Binding(get: { session.speechError != nil },
                                                set: { if !$0 { session.clearSpeechError() } })) {
            Button("OK", role: .cancel) { session.clearSpeechError() }
        } message: { Text(session.speechError ?? "") }
        .alert("Could Not Export Notes", isPresented: Binding(get: { exportError != nil },
                                                              set: { if !$0 { exportError = nil } })) {
            Button("OK", role: .cancel) { exportError = nil }
        } message: { Text(exportError ?? "") }
        .onDisappear { session.stop() }
    }

    private var readingMenu: some View {
        let playing = speech.isReading(for: session.speechID)
        return Menu("Read Aloud", systemImage: playing ? "speaker.wave.2.fill" : "speaker.wave.2") {
            Button("Read from Here", systemImage: "play") { session.readAloud() }
            Button("Read Selection", systemImage: "text.cursor") {
                if let selector = session.selectedLocation?.selector { session.readAloud(selection: selector) }
            }
            .disabled(session.selectedLocation?.selector == nil)
            if playing {
                Divider()
                if speech.isReaderPaused {
                    Button("Resume", systemImage: "play") { speech.continueReading(for: session.speechID) }
                } else {
                    Button("Pause", systemImage: "pause") { speech.pauseReading(for: session.speechID) }
                }
                Button("Stop Reading", systemImage: "stop") { session.stopReading() }
            }
        }
        .disabled(!session.ready)
    }

    private var lookupTerm: String? {
        guard let text = session.selectedLocation?.quote?.trimmingCharacters(in: .whitespacesAndNewlines),
              !text.isEmpty, text.utf16.count <= 128, !text.contains(where: \.isNewline) else { return nil }
        return text
    }

    private func copySelection() {
        guard let selector = session.selectedLocation?.selector else { return }
        Task {
            guard let text = await session.selectionText(selector), !text.isEmpty else { return }
            #if os(macOS)
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(text, forType: .string)
            #else
            UIPasteboard.general.string = text
            #endif
        }
    }

    private func exportNotes() {
        let entries = session.marks.sorted { ($0.createdAt, $0.id) < ($1.createdAt, $1.id) }.map { mark in
            ReaderMarkdownNotes.Entry(reference: mark.createdAt.formatted(date: .abbreviated, time: .shortened),
                                      quote: mark.location.quote, note: mark.note)
        }
        notesExport = ReaderMarkdownNotes(title: book.title, entries: entries)
        exportingNotes = true
    }

    private func contents(didNavigate: @escaping () -> Void) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            if let progress = session.progress {
                VStack(alignment: .leading, spacing: 4) {
                    if let chapter = progress.chapter { Text(chapter).font(.headline) }
                    if let index = progress.sectionIndex, let count = progress.sectionCount, count > 0 {
                        Text("Section \(index + 1) of \(count)")
                    }
                    if let page = progress.page { Text("Print page \(page)") }
                    if let fraction = progress.fraction { ProgressView(value: min(1, max(0, fraction))) }
                }
                .font(.caption)
                .foregroundStyle(.secondary)
                .padding([.horizontal, .top], 10)
            }
            if !session.pages.isEmpty {
                Picker("Navigation", selection: $showingOriginalPages) {
                    Text("Contents").tag(false)
                    Text("Print Pages").tag(true)
                }
                .pickerStyle(.segmented)
                .padding(.horizontal, 10)
            }
            List(showingOriginalPages && !session.pages.isEmpty ? session.pages : session.outline) { entry in
                Button(entry.label) {
                    session.navigate("location", entry.href)
                    didNavigate()
                }
                .padding(.leading, CGFloat(entry.depth) * 12)
            }
        }
    }

    private func searchPanel(didNavigate: @escaping () -> Void) -> some View {
        VStack {
            HStack {
                TextField("Search in book", text: $query)
                    .onSubmit { session.search(query) }
                Button("Search") { session.search(query) }
                if session.searching || session.textIndex.isWorking {
                    Button("Cancel") { session.cancelSearch() }
                }
            }
            ReaderSearchStatus(session: session.textIndex)
            List {
                ForEach(session.textIndex.matches) { match in
                    Button {
                        session.openSearchHit(match)
                        didNavigate()
                    } label: { Text(match.excerpt).lineLimit(3) }
                }
                ForEach(session.matches) { match in
                    Button {
                        session.navigate("location", match.cfi)
                        didNavigate()
                    } label: { Text(match.text).lineLimit(3) }
                }
            }
        }
        .padding()
    }

    private func notes(didNavigate: @escaping () -> Void) -> some View {
        Group {
            if session.marks.isEmpty {
                ContentUnavailableView("No Highlights or Notes", systemImage: "highlighter")
            } else {
                List(session.marks.sorted { $0.createdAt > $1.createdAt }) { mark in
                    Button {
                        if let selector = mark.location.selector {
                            session.navigate("location", selector)
                            didNavigate()
                        }
                    } label: {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(mark.location.quote ?? String(localized: "Highlighted Text")).lineLimit(3)
                            if !mark.note.isEmpty {
                                Text(mark.note).font(.caption).foregroundStyle(.secondary).lineLimit(3)
                            }
                        }
                    }
                    .contextMenu {
                        Button("Edit Note") {
                            didNavigate()
                            edit(mark, existing: true)
                        }
                        Menu("Highlight Color") {
                            ForEach(ReaderTextMark.Color.allCases) { color in
                                Button(color.name) {
                                    var changed = mark
                                    changed.color = color
                                    session.saveTextMark(changed, existing: true)
                                }
                            }
                        }
                        Button("Remove Highlight", role: .destructive) { session.removeTextMark(mark) }
                    }
                }
            }
        }.frame(minWidth: 270, minHeight: 200)
    }

    private func edit(_ mark: ReaderTextMark, existing: Bool) {
        noteTarget = mark
        noteText = mark.note
        editingExistingNote = existing
        editingNote = true
    }

}

private struct ReaderDictionaryTerm: Identifiable {
    let text: String
    var id: String { text }
}

#if os(macOS)
private struct ReaderDictionaryView: View {
    let term: String
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        let definition = DCSCopyTextDefinition(nil, term as CFString, CFRange(location: 0, length: term.utf16.count))?
            .takeRetainedValue() as String?
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Text(term).font(.title2.bold()).textSelection(.enabled)
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.cancelAction)
            }
            ScrollView {
                Text(definition ?? String(localized: "No definition found in your dictionaries."))
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .textSelection(.enabled)
            }
        }.padding().frame(width: 440, height: 260)
    }
}
#else
private struct ReaderDictionaryView: UIViewControllerRepresentable {
    let term: String

    func makeUIViewController(context: Context) -> UIReferenceLibraryViewController {
        UIReferenceLibraryViewController(term: term)
    }

    func updateUIViewController(_ viewController: UIReferenceLibraryViewController, context: Context) {}
}
#endif

@MainActor
@Observable
private final class ReaderWebSession: NSObject, WKNavigationDelegate, WKScriptMessageHandler {
    let speechID = UUID()
    var toggleReadingControls: (() -> Void)?

    struct OutlineItem: Identifiable {
        let id: Int
        let label: String
        let href: String
        let depth: Int
    }

    struct SearchItem: Identifiable {
        var id: String { cfi }
        let cfi: String
        let text: String
    }

    struct Progress: Decodable {
        let chapter: String?
        let page: String?
        let sectionIndex: Int?
        let sectionCount: Int?
        let fraction: Double?
    }

    private struct Entry: Decodable {
        let label: String
        let href: String
        let subitems: [Entry]?
    }

    private struct Match: Decodable {
        struct Excerpt: Decodable {
            let pre: String?
            let match: String?
            let post: String?
        }

        let cfi: String
        let excerpt: Excerpt
    }

    private struct SearchResult: Decodable {
        let subitems: [Match]?
        let cfi: String?
        let excerpt: Match.Excerpt?
    }

    private struct Message: Decodable {
        let event: String
        let toc: [Entry]?
        let pages: [Entry]?
        let location: ReaderLocation?
        let progress: Progress?
        let reading: Bool?
        let canGoBack: Bool?
        let canGoForward: Bool?
        let fixed: Bool?
        let message: String?
        let url: URL?
        let title: String?
        let author: String?
        let cover: String?
        let direction: String?
        let sweep: String?
        let searchUnits: Int?
    }

    private(set) var browser: WKWebView?
    private(set) var outline: [OutlineItem] = []
    private(set) var pages: [OutlineItem] = []
    private(set) var progress: Progress?
    private(set) var canGoBack = false
    private(set) var canGoForward = false
    private(set) var matches: [SearchItem] = []
    private(set) var searching = false
    let textIndex = ReaderSearchSession()
    private(set) var searchNavigationError: String?
    private(set) var ready = false
    private(set) var fixed = false
    private(set) var error: String?
    private(set) var markError: String?
    private(set) var appearanceError: String?
    private(set) var speechError: String?
    private(set) var selectedLocation: ReaderLocation?
    private(set) var marks: [ReaderTextMark] = []
    private var book: ReaderBook?
    private var appearance = ReaderWebAppearance()
    private var savingAppearance: Task<Void, Never>?
    private var preparingSpeech: Task<Void, Never>?
    #if os(iOS)
    private var pageTurnTask: Task<Void, Never>?
    private var pageTurnGeneration = UUID()
    private weak var pageCurl: ReaderWebPageCurl?
    #endif
    private var updateLocation: ((ReaderLocation, Bool, Bool) -> Void)?
    private var openExternal: ((URL) -> Void)?
    private let library: ReaderLibrary

    init(library: ReaderLibrary = .shared) {
        self.library = library
    }

    func open(file: URL, book: ReaderBook, appearance: ReaderWebAppearance = .init(),
              location: @escaping (ReaderLocation, Bool, Bool) -> Void,
              external: @escaping (URL) -> Void) {
        guard browser == nil else { return }
        guard let runtime = Bundle.main.url(forResource: "ReaderRuntime", withExtension: "bundle") else {
            error = String(localized: "The bundled book renderer is unavailable.")
            return
        }
        self.book = book
        self.appearance = appearance
        error = nil
        updateLocation = location
        openExternal = external
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        configuration.setURLSchemeHandler(
            ReaderWebResources(file: file, size: book.bytes, runtime: runtime), forURLScheme: "synoreader")
        configuration.userContentController.add(self, name: "reader")
        let view = WKWebView(frame: .zero, configuration: configuration)
        view.navigationDelegate = self
        browser = view
        view.load(URLRequest(url: URL(string: "synoreader://reader/index.html")!))
    }

    func stop() {
        stopReading()
        textIndex.stop()
        #if os(iOS)
        cancelPageTurn()
        #endif
        toggleReadingControls = nil
        browser?.configuration.userContentController.removeScriptMessageHandler(forName: "reader")
        browser?.stopLoading()
        browser = nil
        ready = false
        outline = []
        pages = []
        progress = nil
        canGoBack = false
        canGoForward = false
        marks = []
        selectedLocation = nil
        updateLocation = nil
        openExternal = nil
    }

    func navigate(_ direction: String, _ value: String = "") {
        #if os(iOS)
        if direction != "previous" && direction != "next" { cancelPageTurn() }
        #endif
        invoke("await window.reader.navigate(direction, value)", ["direction": direction, "value": value])
    }

    #if os(iOS)
    func cancelPageTurn() {
        pageTurnGeneration = UUID()
        pageTurnTask?.cancel()
        pageTurnTask = nil
        pageCurl?.finish()
    }

    private func queuePageTurn(direction: String, sweep: ReaderWebPageCurl.Sweep) {
        guard let browser, ready, direction == "next" || direction == "previous" else { return }
        let previous = pageTurnTask
        let generation = pageTurnGeneration
        pageCurl?.finish()
        pageTurnTask = Task { [weak self, weak browser] in
            await previous?.value
            guard let self, let browser, self.browser === browser,
                  generation == pageTurnGeneration, !Task.isCancelled else { return }
            await turnPage(browser, direction: direction, sweep: sweep, generation: generation)
        }
    }

    private func turnPage(_ browser: WKWebView, direction: String, sweep: ReaderWebPageCurl.Sweep, generation: UUID) async {
        pageCurl?.finish()
        let size = browser.bounds.size
        let reducedMotion = UIAccessibility.isReduceMotionEnabled
        let old = reducedMotion ? nil : await ReaderWebPageCurl.snapshot(of: browser, afterUpdate: false)
        guard generation == pageTurnGeneration, !Task.isCancelled else { return }
        let cover = size == browser.bounds.size ? old.flatMap { ReaderWebPageCurl(image: $0, covering: browser) } : nil
        pageCurl = cover
        var animating = false
        defer { if !animating { cover?.finish() } }
        do {
            let result = try await browser.callAsyncJavaScript(
                "return await window.reader.commitPageTurn(direction, animated)",
                arguments: ["direction": direction, "animated": cover != nil], in: nil, contentWorld: .page)
            guard result as? Bool == true, let cover, generation == pageTurnGeneration,
                  let target = await ReaderWebPageCurl.snapshot(of: browser, afterUpdate: true),
                  generation == pageTurnGeneration else { return }
            let paper: UIColor = switch appearance.theme {
            case .light: .white
            case .paper: UIColor(red: 0.97, green: 0.95, blue: 0.92, alpha: 1)
            case .dark: UIColor(red: 0.10, green: 0.10, blue: 0.12, alpha: 1)
            }
            cover.reveal(target, sweep: sweep, paper: paper)
            animating = true
        } catch {
            if generation == pageTurnGeneration { self.error = error.localizedDescription }
        }
    }
    #endif

    func loadAppearance(for bookID: String) async -> ReaderWebAppearance {
        do {
            return try await library.webAppearance(for: bookID)
        } catch {
            if !Task.isCancelled { appearanceError = error.localizedDescription }
            return .init()
        }
    }

    func applyAppearance(_ settings: ReaderWebAppearance) {
        guard let bookID = book?.id, appearance != settings else { return }
        #if os(iOS)
        cancelPageTurn()
        #endif
        do {
            let options = try JSONSerialization.jsonObject(with: JSONEncoder().encode(settings))
            appearance = settings
            invoke("await window.reader.style(options)", ["options": options])
        } catch {
            appearanceError = error.localizedDescription
            return
        }
        savingAppearance?.cancel()
        savingAppearance = Task { [weak self, library] in
            do {
                try await library.saveWebAppearance(settings, for: bookID)
            } catch {
                if !Task.isCancelled { self?.appearanceError = error.localizedDescription }
            }
        }
    }

    func clearAppearanceError() { appearanceError = nil }

    func readAloud(selection: String? = nil) {
        guard ready, let browser else { return }
        cancelSpeechPreparation()
        speechError = nil
        preparingSpeech = Task { [weak self] in
            do {
                let value = try await browser.callAsyncJavaScript("return window.reader.speechSegments(selection)",
                    arguments: ["selection": selection as Any? ?? NSNull()], in: nil, contentWorld: .page)
                try Task.checkCancellation()
                guard let self, self.browser === browser else { return }
                guard let value, JSONSerialization.isValidJSONObject(value) else {
                    throw ReaderFailure.storage(String(localized: "The book text could not be read aloud."))
                }
                let data = try JSONSerialization.data(withJSONObject: value)
                let segments = try JSONDecoder().decode([SpeechSynthesizer.ReadingSegment].self, from: data)
                guard !segments.isEmpty else {
                    self.speechError = String(localized: "There is no readable text at this position.")
                    return
                }
                try SpeechSynthesizer.shared.read(segments, for: self.speechID)
            } catch {
                if !Task.isCancelled { self?.speechError = error.localizedDescription }
            }
        }
    }

    func cancelSpeechPreparation() {
        preparingSpeech?.cancel()
        preparingSpeech = nil
    }

    func stopReading() {
        cancelSpeechPreparation()
        SpeechSynthesizer.shared.stopReading(for: speechID)
    }

    func clearSpeechError() { speechError = nil }

    func search(_ query: String) {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        matches.removeAll()
        invoke("window.reader.clearIndexedSearch()", [:])
        if textIndex.unitCount > 0 && textIndex.error == nil {
            searching = false
            invoke("void window.reader.search('')", [:])
            textIndex.search(trimmed)
        } else {
            textIndex.clearMatches()
            searching = !trimmed.isEmpty
            invoke("void window.reader.search(query)", ["query": trimmed])
        }
    }

    func cancelSearch() {
        textIndex.cancel()
        if searching {
            searching = false
            invoke("void window.reader.search('')", [:])
        }
    }

    func openSearchHit(_ hit: ReaderSearchHit) {
        guard let browser else { return }
        #if os(iOS)
        cancelPageTurn()
        #endif
        Task { [weak self, weak browser] in
            guard let self, let browser, self.browser === browser else { return }
            let result = try? await browser.callAsyncJavaScript(
                "return await window.reader.goToIndexedSearchHit(unit, passage, offset, length, match)",
                arguments: ["unit": hit.unit, "passage": hit.passage, "offset": hit.range.location,
                            "length": hit.range.length, "match": hit.match], in: nil, contentWorld: .page)
            if self.browser === browser, result as? Bool != true {
                self.searchNavigationError = String(localized: "Could not locate the search result. Rebuild the search index and try again.")
            }
        }
    }

    func clearSearchNavigationError() { searchNavigationError = nil }

    private func indexSearchText(in book: ReaderBook, units: Int) {
        guard units > 0, let browser else { return }
        let corpus = ReaderSearchDocument(bookID: book.id, fingerprint: book.id, format: book.format,
                                          generation: book.generation.number)
        textIndex.open(.init(document: corpus, unitCount: units, library: library) { [weak browser] unit in
            guard let browser else { throw CancellationError() }
            var chapter: [String] = []
            var done = false
            while !done {
                try Task.checkCancellation()
                let value = try await browser.callAsyncJavaScript(
                    "return await window.reader.searchChapterBatch(unit, start)",
                    arguments: ["unit": unit, "start": chapter.count], in: nil, contentWorld: .page)
                guard let payload = value as? [String: Any], let passages = payload["passages"] as? [String],
                      let complete = payload["done"] as? Bool, complete || !passages.isEmpty else {
                    throw ReaderFailure.invalidFormat
                }
                chapter.append(contentsOf: passages)
                done = complete
            }
            return chapter
        })
    }

    func clearMarkError() { markError = nil }

    func addTextMark(color: ReaderTextMark.Color) {
        guard let book, let selectedLocation else { return }
        saveTextMark(ReaderTextMark(bookID: book.id, location: selectedLocation, color: color), existing: false)
    }

    func saveTextMark(_ mark: ReaderTextMark, existing: Bool) {
        guard let book, book.id == mark.bookID else { return }
        var scoped = mark
        scoped.libraryGeneration = book.libraryGeneration
        updateTextMarks {
            if existing {
                try await self.library.updateTextMark(mark.id, note: mark.note, color: mark.color)
            } else {
                try await self.library.saveTextMark(scoped)
            }
        }
    }

    func removeTextMark(_ mark: ReaderTextMark) {
        updateTextMarks { try await self.library.deleteTextMark(mark.id) }
    }

    func reloadMarks() async {
        guard ready, let book else { return }
        do {
            let updated = try await library.textMarks(for: book.id).sorted { $0.id < $1.id }
            guard ready, updated != marks else { return }
            marks = updated
            let data = try JSONEncoder().encode(updated)
            let json = try JSONSerialization.jsonObject(with: data)
            invoke("await window.reader.setMarks(marks)", ["marks": json])
        } catch { markError = error.localizedDescription }
    }

    private func updateTextMarks(_ action: @escaping @MainActor () async throws -> Void) {
        Task {
            do {
                try await action()
                await reloadMarks()
                ReaderCloudController.shared.requestSync()
            } catch { markError = error.localizedDescription }
        }
    }

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        guard message.frameInfo.isMainFrame,
              message.frameInfo.request.url?.scheme == "synoreader",
              message.frameInfo.request.url?.host == "reader",
              let body = message.body as? String, body.utf8.count < 2 * 1024 * 1024,
              let data = body.data(using: .utf8)
        else { return }
        if let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           json["event"] as? String == "search" {
            receiveSearch(json["result"])
            return
        }
        guard let event = try? JSONDecoder().decode(Message.self, from: data) else { return }
        switch event.event {
        case "ready":
            if let book {
                var position: [String: Any] = [:]
                if let location = book.location, let data = try? JSONEncoder().encode(location),
                   let encoded = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                    position = encoded
                }
                var parameters: [String: Any] = ["format": book.format.rawValue, "size": book.bytes, "position": position]
                #if os(iOS)
                parameters["pageCurl"] = UIDevice.current.userInterfaceIdiom == .pad
                #endif
                if let data = try? JSONEncoder().encode(appearance),
                   let options = try? JSONSerialization.jsonObject(with: data) {
                    parameters["appearance"] = options
                }
                invoke("await window.reader.openBook(parameters)", ["parameters": parameters])
            }
        case "opened":
            outline = flatten(event.toc ?? [])
            pages = flatten(event.pages ?? [])
            progress = event.progress
            fixed = event.fixed ?? false
            ready = true
            if let book, let units = event.searchUnits { indexSearchText(in: book, units: units) }
            if let location = event.location { updateLocation?(location, false, false) }
            Task { await reloadMarks() }
        case "selection":
            selectedLocation = event.location
        case "location":
            progress = event.progress
            if let location = event.location {
                let reading = event.reading ?? true
                let finished = reading && (location.progression ?? 0) >= 0.999
                updateLocation?(location, finished, reading)
            }
        case "history":
            canGoBack = event.canGoBack ?? false
            canGoForward = event.canGoForward ?? false
        case "reading-tap":
            toggleReadingControls?()
        #if os(iOS)
        case "page-turn":
            if let direction = event.direction, let sweep = event.sweep.flatMap(ReaderWebPageCurl.Sweep.init(rawValue:)) {
                queuePageTurn(direction: direction, sweep: sweep)
            }
        #endif
        case "external":
            if let url = event.url, ["https", "http"].contains(url.scheme?.lowercased() ?? "") {
                openExternal?(url)
            }
        case "preview":
            if let book {
                let encoded = event.cover
                let cover = encoded.flatMap { $0.utf8.count <= 65_536 ? Data(base64Encoded: $0) : nil }
                Task {
                    do {
                        try await library.updatePublicationPreview(
                            book.id, title: event.title, author: event.author, cover: cover,
                            expectedGeneration: book.generation.number)
                        NotificationCenter.default.post(name: .readerLibraryChanged, object: nil)
                        ReaderCloudController.shared.requestSync()
                    } catch { self.error = error.localizedDescription }
                }
            }
        case "error":
            error = event.message ?? String(localized: "The book could not be displayed.")
        default: break
        }
    }

    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
        guard let url = action.request.url else { return .cancel }
        if action.targetFrame?.isMainFrame == true {
            return url.scheme == "synoreader" && url.host == "reader" && url.path == "/index.html" ? .allow : .cancel
        }
        return url.scheme == "blob" || url.absoluteString == "about:blank" ? .allow : .cancel
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: any Error) {
        self.error = error.localizedDescription
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        textIndex.cancel()
        error = String(localized: "The book renderer closed unexpectedly. Reopen the book to continue.")
    }

    func selectionText(_ selector: String) async -> String? {
        guard let browser else { return nil }
        let value = try? await browser.callAsyncJavaScript("return await window.reader.selectionText(selector)",
            arguments: ["selector": selector], in: nil, contentWorld: .page)
        guard self.browser === browser else { return nil }
        return value as? String
    }

    private func invoke(_ script: String, _ arguments: [String: Any]) {
        guard let browser else { return }
        Task { [weak self] in
            do {
                _ = try await browser.callAsyncJavaScript(script, arguments: arguments, in: nil, contentWorld: .page)
            } catch {
                if self?.browser === browser { self?.error = error.localizedDescription }
            }
        }
    }

    private func flatten(_ entries: [Entry]) -> [OutlineItem] {
        var result: [OutlineItem] = []
        func append(_ entries: [Entry], depth: Int) {
            guard depth < 40 else { return }
            for entry in entries {
                result.append(OutlineItem(id: result.count, label: entry.label, href: entry.href, depth: depth))
                append(entry.subitems ?? [], depth: depth + 1)
            }
        }
        append(entries, depth: 0)
        return result
    }

    private func receiveSearch(_ value: Any?) {
        if value as? String == "done" {
            searching = false
            return
        }
        guard searching, let value, JSONSerialization.isValidJSONObject(value),
              let data = try? JSONSerialization.data(withJSONObject: value),
              let result = try? JSONDecoder().decode(SearchResult.self, from: data)
        else { return }
        let items: [Match]
        if let nested = result.subitems {
            items = nested
        } else if let cfi = result.cfi, let excerpt = result.excerpt {
            items = [Match(cfi: cfi, excerpt: excerpt)]
        } else {
            return
        }
        var existing = Set(matches.map(\.id))
        for item in items where matches.count < 500 && existing.insert(item.cfi).inserted {
            matches.append(SearchItem(
                cfi: item.cfi, text: [item.excerpt.pre, item.excerpt.match, item.excerpt.post].compactMap { $0 }.joined()))
        }
    }
}

@MainActor
private final class ReaderWebResources: NSObject, WKURLSchemeHandler {
    private let file: URL
    private let size: Int64
    private let runtime: URL
    private var tasks: [ObjectIdentifier: Task<Void, Never>] = [:]

    init(file: URL, size: Int64, runtime: URL) {
        self.file = file
        self.size = size
        self.runtime = runtime
    }

    func webView(_ webView: WKWebView, start urlSchemeTask: any WKURLSchemeTask) {
        let id = ObjectIdentifier(urlSchemeTask)
        guard let url = urlSchemeTask.request.url, url.scheme == "synoreader", url.host == "reader",
              urlSchemeTask.request.httpMethod == "GET" else {
            urlSchemeTask.didFailWithError(URLError(.unsupportedURL))
            return
        }
        let path = url.path
        let range = urlSchemeTask.request.value(forHTTPHeaderField: "Range")
        let file = self.file
        let runtime = self.runtime
        let size = self.size
        tasks[id] = Task {
            do {
                let value = try await Task.detached(priority: .userInitiated) {
                    try Self.resource(path: path, range: range, file: file, size: size, runtime: runtime)
                }.value
                guard !Task.isCancelled, tasks[id] != nil else { return }
                guard let response = HTTPURLResponse(
                    url: url, statusCode: value.status, httpVersion: "HTTP/1.1", headerFields: value.headers
                ) else { throw URLError(.badServerResponse) }
                urlSchemeTask.didReceive(response)
                guard tasks[id] != nil else { return }
                urlSchemeTask.didReceive(value.data)
                guard tasks.removeValue(forKey: id) != nil else { return }
                urlSchemeTask.didFinish()
            } catch {
                guard !Task.isCancelled else { return }
                tasks[id] = nil
                urlSchemeTask.didFailWithError(error)
            }
        }
    }

    func webView(_ webView: WKWebView, stop urlSchemeTask: any WKURLSchemeTask) {
        tasks.removeValue(forKey: ObjectIdentifier(urlSchemeTask))?.cancel()
    }

    private struct Resource: Sendable {
        let data: Data
        let status: Int
        let headers: [String: String]
    }

    private nonisolated static func resource(path: String, range: String?, file: URL, size: Int64, runtime: URL)
        throws -> Resource {
        var headers = ["Access-Control-Allow-Origin": "*", "Cache-Control": "no-store",
                       "X-Content-Type-Options": "nosniff"]
        if path == "/book" {
            let components = range?.dropFirst(6).split(separator: "-", omittingEmptySubsequences: false)
            guard range?.hasPrefix("bytes=") == true, let components, components.count == 2,
                  let start = Int64(components[0]), let end = Int64(components[1]),
                  start >= 0, start <= end, end < size, end - start < 48 * 1024 * 1024
            else { throw URLError(.badServerResponse) }
            let length = Int(end - start + 1)
            let handle = try FileHandle(forReadingFrom: file)
            defer { try? handle.close() }
            try handle.seek(toOffset: UInt64(start))
            let data = try handle.read(upToCount: length) ?? Data()
            guard data.count == length else { throw URLError(.cannotDecodeRawData) }
            headers["Content-Type"] = "application/octet-stream"
            headers["Content-Range"] = "bytes \(start)-\(end)/\(size)"
            headers["Accept-Ranges"] = "bytes"
            headers["Content-Length"] = String(length)
            return Resource(data: data, status: 206, headers: headers)
        }
        let files = [
            "/index.html", "/synomancer-reader.js", "/epub.js", "/epubcfi.js", "/fixed-layout.js", "/mobi.js",
            "/overlayer.js", "/paginator.js", "/progress.js", "/reader-search-text.js", "/search.js",
            "/text-walker.js", "/view.js",
            "/vendor/fflate.js", "/vendor/zip.js",
        ]
        guard files.contains(path) else { throw URLError(.fileDoesNotExist) }
        let data = try Data(contentsOf: runtime.appending(path: String(path.dropFirst())))
        headers["Content-Type"] = path == "/index.html" ? "text/html; charset=utf-8" : "text/javascript; charset=utf-8"
        headers["Content-Length"] = String(data.count)
        return Resource(data: data, status: 200, headers: headers)
    }
}

#if os(macOS)
private struct ReaderWebPlatformView: NSViewRepresentable {
    let view: WKWebView

    func makeNSView(context: Context) -> WKWebView { view }
    func updateNSView(_ view: WKWebView, context: Context) {}
}
#else
private struct ReaderWebPlatformView: UIViewRepresentable {
    let view: WKWebView

    func makeUIView(context: Context) -> WKWebView { view }
    func updateUIView(_ view: WKWebView, context: Context) {}
}
#endif
