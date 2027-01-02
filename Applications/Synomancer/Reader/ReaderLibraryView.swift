import EBookSystemRenderer
import EBookLayout
import OSLog
import CoreTransferable
import Observation
import SwiftUI
import UniformTypeIdentifiers
#if os(iOS)
import UIKit
#elseif os(macOS)
import AppKit
#endif

extension EnvironmentValues {
    @Entry var readerPDFTabID: String? = nil
    @Entry var readerSavedPDF: @MainActor (ReaderDirectBook, UUID) -> Bool = { _, _ in false }
}

struct ReaderPDFEditorHandle: Equatable, Sendable {
    let file: URL
    let tab: String
    let comparison: Bool
    let revision: UUID
    let modified: Bool
    let busy: Bool
    let canSave: Bool
    let canClose: @MainActor (Bool) -> Bool
    let save: @MainActor () async -> Bool
    let saveBeforeQuit: @MainActor () async -> Bool
    let canQuitWithoutSaving: @MainActor () -> Bool

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.file == rhs.file && lhs.tab == rhs.tab && lhs.comparison == rhs.comparison && lhs.revision == rhs.revision
            && lhs.modified == rhs.modified && lhs.busy == rhs.busy && lhs.canSave == rhs.canSave
    }
}

struct ReaderPDFEditorsPreference: PreferenceKey {
    static let defaultValue = [ReaderPDFEditorHandle]()
    static func reduce(value: inout [ReaderPDFEditorHandle], nextValue: () -> [ReaderPDFEditorHandle]) {
        value.append(contentsOf: nextValue())
    }
}

#if os(macOS)
/// Keep the windows mounted while the original-file writers validate their
/// baselines. Never authorize termination from a stale pre-save snapshot.
@MainActor
enum ReaderPDFQuit {
    static var windows: [UUID: [ReaderPDFEditorHandle]] = [:]
    static let positionWriters = NSHashTable<ReaderReadingPositionWriter>.weakObjects()
    private static var pending = false
    private static var outstanding: [ReaderPDFEditorHandle] {
        windows.values.flatMap { $0 }.filter { !$0.canClose(false) }
    }

    private static func pendingPositions() -> [ReaderReadingPositionWriter] {
        let writers = positionWriters.allObjects
        for writer in writers { writer.captureVisibleReadingPositions() }
        return writers.filter { $0.hasPendingWrites }
    }

    private static func finishQuit(_ app: NSApplication, discarding: [ReaderPDFEditorHandle] = [])
        -> NSApplication.TerminateReply {
        let writers = pendingPositions()
        guard !writers.isEmpty else { return .terminateNow }
        pending = true
        Task { @MainActor in
            for writer in writers { await writer.flush() }
            pending = false
            // A new edit while draining positions was not covered by the prompt.
            app.reply(toApplicationShouldTerminate: outstanding.allSatisfy {
                discarding.contains($0) && $0.canQuitWithoutSaving()
            })
        }
        return .terminateLater
    }

    static func request(_ app: NSApplication) -> NSApplication.TerminateReply {
        guard !pending else { return .terminateCancel }
        let editors = outstanding
        guard !editors.isEmpty else { return finishQuit(app) }
        pending = true
        let alert = NSAlert()
        guard editors.allSatisfy({ $0.canQuitWithoutSaving() }) else {
            alert.messageText = String(appLocalized: "Finish the current PDF operation or save a copy before quitting.")
            alert.runModal()
            pending = false
            return .terminateCancel
        }
        alert.messageText = String(appLocalized: "Save PDF changes before quitting?")
        let canSave = editors.allSatisfy { $0.modified && $0.canSave }
        alert.informativeText = canSave
            ? String(appLocalized: "Saving writes changes to the original PDFs. Quitting without saving discards unsaved changes in all PDF windows.")
            : String(appLocalized: "Some PDFs cannot be saved in place. Cancel to save a copy, or quit and lose all unsaved PDF changes.")
        alert.addButton(withTitle: String(appLocalized: "Save and Quit")).isEnabled = canSave
        let cancel = alert.addButton(withTitle: String(appLocalized: "Cancel"))
        cancel.keyEquivalent = "\u{1b}"
        alert.addButton(withTitle: String(appLocalized: "Quit Without Saving")).hasDestructiveAction = true
        if !canSave { alert.window.defaultButtonCell = cancel.cell as? NSButtonCell }
        switch alert.runModal() {
        case .alertThirdButtonReturn:
            pending = false
            // The modal loop can run autosave and change the active revision.
            // Never discard an editor that was not covered by this prompt.
            let remaining = outstanding
            guard remaining.allSatisfy({ editors.contains($0) && $0.canQuitWithoutSaving() }) else {
                return .terminateCancel
            }
            return finishQuit(app, discarding: remaining)
        case .alertFirstButtonReturn where canSave:
            break
        default:
            pending = false
            return .terminateCancel
        }
        Task { @MainActor in
            var success = true
            for editor in editors {
                guard outstanding.contains(editor), await editor.saveBeforeQuit() else {
                    success = false
                    break
                }
            }
            // A draft commit changes the revision and updates SwiftUI's
            // editor preferences on the next render pass.
            for _ in 0..<20 {
                guard success, !outstanding.isEmpty else { break }
                try? await Task.sleep(for: .milliseconds(25))
            }
            if success && outstanding.isEmpty {
                for writer in pendingPositions() { await writer.flush() }
            }
            pending = false
            app.reply(toApplicationShouldTerminate: success && outstanding.isEmpty)
        }
        return .terminateLater
    }
}
#endif

private struct ReaderPDFExit {
    let tab: String?
    let comparison: Bool?
    let account: UUID
    let editors: [ReaderPDFEditorHandle]
    let finish: @MainActor () -> Void

    var singleWriter: ReaderPDFEditorHandle? {
        let changed = editors.filter(\.modified)
        guard changed.count == 1, changed[0].canSave else { return nil }
        return changed[0]
    }
}

private struct ReaderPDFMergeRequest: Identifiable {
    let id = UUID()
    let books: [ReaderBook]
}

private struct ReaderPDFMergeOrder: View {
    @State var books: [ReaderBook]
    let merge: ([ReaderBook]) -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Merge PDFs").font(.headline)
            List {
                ForEach(Array(books.enumerated()), id: \.element.id) { index, book in
                    HStack {
                        Text(book.title).lineLimit(2)
                        Spacer()
                        Button("Move Earlier", systemImage: "chevron.up") { move(book.id, by: -1) }
                            .disabled(index == books.startIndex)
                            .help("Move Earlier")
                        Button("Move Later", systemImage: "chevron.down") { move(book.id, by: 1) }
                            .disabled(index + 1 == books.endIndex)
                            .help("Move Later")
                    }
                    .buttonStyle(.borderless)
                    .labelStyle(.iconOnly)
                }
            }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Merge PDFs") { merge(books) }.keyboardShortcut(.defaultAction)
            }
        }
        .padding(18)
        #if os(macOS)
        .frame(width: 460, height: 330)
        #else
        .frame(maxWidth: 460, idealHeight: 330)
        #endif
    }

    private func move(_ id: String, by offset: Int) {
        guard let index = books.firstIndex(where: { $0.id == id }), books.indices.contains(index + offset) else { return }
        books.swapAt(index, index + offset)
    }
}

private struct ReaderCollectionDrag: Codable, Transferable {
    let collectionID: String
    let bookID: String

    static var transferRepresentation: some TransferRepresentation {
        CodableRepresentation(contentType: .json)
    }
}

private enum ReaderLibraryDrop: Transferable {
    case member(ReaderCollectionDrag)
    case file(URL)

    static var transferRepresentation: some TransferRepresentation {
        ProxyRepresentation(importing: { (member: ReaderCollectionDrag) in Self.member(member) })
        ProxyRepresentation(importing: { (url: URL) in Self.file(url) })
    }
}

#if os(macOS)
private struct ReaderCollectionDropFrames: PreferenceKey {
    static var defaultValue: [String: Anchor<CGRect>] { [:] }
    static func reduce(value: inout [String: Anchor<CGRect>], nextValue: () -> [String: Anchor<CGRect>]) {
        value.merge(nextValue(), uniquingKeysWith: { _, next in next })
    }
}

#endif

private struct ReaderLibraryDrops: ViewModifier {
    let handle: ([ReaderLibraryDrop], String?) -> Bool
    let importFiles: ([URL]) -> Bool

    func body(content: Content) -> some View {
        #if os(macOS)
        // Resolve both book-row and card anchors in the drop receiver's coordinates.
        content.backgroundPreferenceValue(ReaderCollectionDropFrames.self) { frames in
            GeometryReader { geometry in
                Color.clear.contentShape(.rect)
                    .dropDestination(for: ReaderLibraryDrop.self) { items, point in
                        let target = frames.first { geometry[$0.value].contains(point) }?.key
                        return handle(items, target)
                    }
            }
        }
        #else
        content.dropDestination(for: URL.self) { urls, _ in importFiles(urls) }
        #endif
    }
}

#if os(iOS)
// Give SwiftUI a separate body evaluation for heavy subtrees. AnyView alone
// still builds its argument on the parent's limited main-thread stack.
private struct ReaderDeferredContent<Content: View>: View {
    let content: () -> Content

    var body: some View { content() }
}
#endif

private extension View {
    func readerPresentationBoundary() -> some View {
        #if os(iOS)
        // Avoid deeply nested SwiftUI metadata when composing the reader's conditional views.
        AnyView(self)
        #else
        self
        #endif
    }

    func collectionDropTarget(for bookID: String, drop: @escaping ([ReaderLibraryDrop]) -> Bool) -> some View {
        #if os(macOS)
        anchorPreference(key: ReaderCollectionDropFrames.self, value: .bounds) { [bookID: $0] }
        #else
        dropDestination(for: ReaderLibraryDrop.self) { items, _ in
            _ = drop(items)
        }
        #endif
    }
}

@MainActor
@Observable
final class ReaderLibraryPresentation {
    static let shared = ReaderLibraryPresentation()
    private var readers: [String: ReaderLibraryPresentation] = [:]
    var requestsImportPicker = false

    #if os(iOS)
    // Only the active library scene may dismiss a standalone reader. Opening
    // a window is asynchronous, especially when iPadOS must restore the shelf.
    private(set) var returningReaders = Set<String>()

    func returnToLibrary(from id: String, using openWindow: OpenWindowAction) {
        returningReaders.insert(id)
        openWindow(id: ReaderWindow.libraryID, value: ReaderWindow.libraryWorkspaceID)
    }

    func finishReturns(using dismissWindow: DismissWindowAction) {
        let pending = returningReaders
        returningReaders.removeAll()
        for id in pending {
            dismissWindow(id: ReaderWindow.readingGroupID, value: id)
        }
    }
    #endif

    static func reader(_ id: String) -> ReaderLibraryPresentation {
        #if os(iOS)
        // Reopening the same book supersedes an outstanding close request.
        shared.returningReaders.remove(id)
        #endif
        if let window = shared.readers[id] { return window }
        let window = ReaderLibraryPresentation()
        shared.readers[id] = window
        return window
    }

    @discardableResult
    static func open(_ url: URL, using openWindow: OpenWindowAction) -> Bool {
        guard canOpen(url) else { return false }
        let source = ReaderImportSource(url)
        let id = ReaderWindow.fileID(url)
        let destination = reader(id)
        destination.enqueue(source)
        #if os(macOS)
        // SwiftUI orders the receiving library scene front when onOpenURL returns.
        // Retain the scoped source immediately, then reveal the reader afterwards.
        DispatchQueue.main.async {
            guard existingReader(id) === destination else { return }
            reveal(id, using: openWindow, openingFile: true)
        }
        #else
        reveal(id, using: openWindow)
        #endif
        return true
    }

    static func route(_ request: ReadingRequest, for book: ReaderBook, account: UUID,
                      using openWindow: OpenWindowAction) {
        // An original can be read alongside its catalog revision. Comparisons
        // and citations belong to the window of their primary catalog book.
        let id: String
        if case .original(let original, _) = request {
            id = ReaderWindow.fileID(original.source.url)
        } else {
            id = ReaderWindow.bookID(book.generation, account: account)
        }
        deliver(request, to: id, using: openWindow)
    }

    func routeHandoff(_ payload: ReaderHandoff, account: UUID, using openWindow: OpenWindowAction?) {
        ReaderHandoff.log.notice("Routing to reading window")
        let request = ReadingRequest.handoff(.init(payload: payload, account: account))
        if let openWindow {
            Self.deliver(request, to: ReaderWindow.bookID(payload.generation, account: account), using: openWindow)
        } else {
            enqueue(request)
        }
    }

    private static func deliver(_ request: ReadingRequest, to id: String, using openWindow: OpenWindowAction) {
        let destination = reader(id)
        destination.enqueue(request)
        reveal(id, using: openWindow)
    }

    private static func reveal(_ window: String, using openWindow: OpenWindowAction, openingFile: Bool = false) {
        #if os(macOS)
        reader(window).windowSlot.reveal(key: ReaderWindow.frameKey(for: window), openingFile: openingFile) {
            openWindow(id: ReaderWindow.readingGroupID, value: window)
        }
        #else
        openWindow(id: ReaderWindow.readingGroupID, value: window)
        #endif
    }

    static func closeReader(_ id: String, presentation: ReaderLibraryPresentation) {
        guard shared.readers[id] === presentation else { return }
        shared.readers[id] = nil
    }

    #if os(macOS)
    func unregisterWindow() {
        Self.shared.readers = Self.shared.readers.filter { $0.value !== self }
    }

    func retarget(from old: String, to new: String) -> Bool {
        guard Self.shared.readers[old] === self, Self.shared.readers[new] == nil,
              !hasPendingRequests else { return false }
        Self.shared.readers[old] = nil
        Self.shared.readers[new] = self
        windowSlot.retargetFrame(to: ReaderWindow.frameKey(for: new))
        return true
    }

    let windowSlot = ReaderMacWindowSlot()
    var hasPendingRequests: Bool { !requests.isEmpty || !readingRequests.isEmpty }
    #endif

    static func existingReader(_ id: String) -> ReaderLibraryPresentation? {
        shared.readers[id]
    }

    private var requests: [ReaderImportSource] = []
    private var readingRequests: [ReadingRequest] = []
    private(set) var generation = 0

    enum ReadingRequest {
        case book(ReaderBook)
        case handoff(ReaderHandoffRequest)
        case original(ReaderDirectBook, account: UUID)
        case comparison(ReaderBook, ReaderBook)
        case citation(ReaderCitedEditionPresentation, ReaderSourceCitation)
        case note(UUID, account: UUID)
        case para(ReaderPARA.Member?, account: UUID)
    }

    static func canOpen(_ url: URL) -> Bool {
        ReaderWindow.canOpen(url)
    }

    func enqueue(_ url: URL) -> Bool {
        guard Self.canOpen(url) else { return false }
        enqueue(ReaderImportSource(url))
        return true
    }

    func enqueue(_ source: ReaderImportSource) {
        guard !requests.contains(where: { $0.url == source.url }) else { return }
        requests.append(source)
        generation += 1
    }

    func takeRequests() -> [ReaderImportSource] {
        let result = requests
        requests.removeAll()
        return result
    }

    func enqueue(_ request: ReadingRequest) {
        readingRequests.append(request)
        generation += 1
    }

    func takeReadingRequests() -> [ReadingRequest] {
        let result = readingRequests
        readingRequests.removeAll()
        return result
    }
}

// Sidebar navigation removes the detail view. Keep unsaved forms in this
// window only, with independent drafts for each browser category or membership assignment.
@MainActor
final class ReaderShelfDrafts {
    typealias KnowledgeDraft = (base: ReaderKnowledgeBase?, name: String, members: Set<ReaderKnowledgeBase.Member>)
    var knowledge = [KnowledgeDraft]()
    var groups: [ReaderPARAView.Request.DraftKey: ReaderPARA.EditSession] = [:]
}

struct ReaderLibraryView: View {
    private struct ImportFailure {
        var messages: [String]
        var retry: [ReaderImportSource]
        var opening = false
        var requiresLocation = false
    }

    @Environment(\.scenePhase) private var scenePhase
    var onClose: (() -> Void)? = nil
    var presentation = ReaderLibraryPresentation.shared
    var readingWindowID: String? = nil
    #if os(macOS)
    var sceneID: Binding<String?>? = nil
    #endif
    @Environment(\.openWindow) private var openWindow
    @Environment(\.supportsMultipleWindows) private var supportsMultipleWindows
    @State private var cloud = ReaderCloudController.shared
    @State private var incomingReading: ReaderHandoffRequest?
    @State private var handoffInbox = ReaderHandoffInbox()
    @State private var noteDrafts = ReaderNoteDrafts()
    @State private var noteActionOwner = UUID()
#if os(macOS) || os(iOS)
    @State private var translatingBook: ReaderBook?
#endif
    @State private var recordTab = ReaderBookRecordTab.journal
    @State private var openingLinked: Task<Void, Never>?
    @State private var checkingFiles: ReaderBook?
    @State private var monitorSession = UUID()
    @State private var fileStates: [ReaderBookGeneration: ReaderBookFolder.Availability.State] = [:]
    @State private var pdfReplacement: ReaderLibrary.PDFOriginalReplacement?
    @State private var editionSwitch: (bookID: String, request: UUID)?
    @State private var snapshot = ReaderLibrarySnapshot()
    @State private var bookList = ReaderBookList()
    @State private var snapshotLibrary: ReaderLibrary?
    @State private var snapshotRevision: UUID?
    @State private var snapshotRequest = UUID()
    @State private var shelfRefresh = ReaderShelfRefreshQueue()
    @State private var tabState = ReaderTabs()
    @State private var controls = ReaderControls()
    #if os(macOS)
    @State private var windowWidth: CGFloat = 0
    #endif
    @State private var pdfMergeRequest: ReaderPDFMergeRequest?
    @State private var orderedPDFsToMerge: [ReaderBook] = []
    @State private var pdfMergeTask: Task<Void, Never>?
    @State private var mergedPDF: ReaderPDFExport?
    @State private var exportingMergedPDF = false
    @State private var bookCommands: ReaderCommandActions?
    @State private var pdfEditors = [ReaderPDFEditorHandle]()
    @State private var pendingPDFExit: ReaderPDFExit?
    @State private var positionWriter = ReaderReadingPositionWriter()
    @State private var revisionWrites = ReaderPDFRevisionWrites()
    @State private var showsLibraryInspector = false
    @State private var previousShelf: Shelf = .all
    @State private var inspectedBookID: String?
    @State private var inspectedFolderEntry: ReaderBookFolderInspection?
    @State private var folderInspectionRequest: ReaderBookFolderInspection.Request?
    @State private var revealAfterTrash: String?
    @State private var inspectorSection: ReaderInspectorSection = .details
    @State private var workspaceWidth: CGFloat = 0
    @State private var showsReadingNavigation = false
    @State private var bookAI = ReaderBookAIWorkspace()
    @State private var requestedNote: UUID?
    @State private var noteCitationRequest: ReaderAINoteCitationRequest?
    @State private var citedEdition: ReaderCitedEditionPresentation?
    @State private var citedNote: ReaderCitedNote?
    @State private var excerptToSave: ReaderExcerptSaveRequest?
    @State private var libraryShelf: Shelf? = .all
    @State private var bookFolderLocations = [ReaderBookFolder.Location]()
    @State private var primaryBookFolder = (configured: false, synced: false)
    @State private var bookFoldersExpanded = true
    @State private var newTabShelves: [UUID: Shelf] = [:]
    @State private var libraryCompactColumn: NavigationSplitViewColumn = .detail
    @SceneStorage("reader.library.sidebar.expanded") private var libraryExpanded = true
    @SceneStorage("reader.knowledge.sidebar.expanded") private var knowledgeExpanded = true
    @SceneStorage("reader.para.sidebar.expanded") private var paraExpanded = true
    @SceneStorage("reader.para.projects.expanded") private var projectsExpanded = false
    @SceneStorage("reader.para.areas.expanded") private var areasExpanded = false
    @SceneStorage("reader.para.resources.expanded") private var resourcesExpanded = false
    @SceneStorage("reader.para.archives.expanded") private var archivesExpanded = false
    @State private var organization = ReaderOrganizationSidebar()
    @State private var organizationRefresh = UUID()
    @State private var knowledgeRouteID = UUID()
    #if os(macOS)
    @Environment(\.openSettings) private var openSettings
    #else
    @State private var showingSettings = false
    #endif
    @State private var selectingBooks = false
    @State private var selectedBooks: Set<String> = []
    @State private var selectionRange: ReaderSelectionRange?
    @State private var newBatchGroup: ReaderPARA.Category?
    @State private var batchGroupName = ""
    @State private var pdfScriptRequest: ReaderPDFScriptRequest?
    @State private var query = ""
    @AppStorage("readerLibraryGrid") private var thumbnails = true
    @AppStorage("readerLibrarySort") private var librarySort = Sort.recent
    @AppStorage("readerCollectionSort") private var collectionSort = Sort.manual
    @AppStorage("readerLibraryFormatFilter") private var formatFilter = ""
    @AppStorage("readerLibraryDownloadedFilter") private var downloadedOnly = false
    @State private var importing = false
    #if os(iOS)
    @State private var openingFiles = false
    #endif
    private struct ImportBatch: Identifiable {
        let id = UUID()
        let sources: [ReaderImportSource]
        let opening: Bool
        let requiresLocation: Bool
    }

    @State private var pendingImports = [ImportBatch]()
    @State private var importPreview: ReaderBookFolder.Plan?
    @State private var previewOpening = false
    @State private var approvedImports: (ReaderBookFolder.Plan, [UUID: String], Set<UUID>)?
    @State private var fileCleanupIssue: String?
    @State private var setupBatch: ImportBatch?
    @State private var importsAwaitingWorkDirectory = [ImportBatch]()
    @State private var openingWorkDirectorySettings = false
    @State private var importTask: Task<Void, Never>?
    @State private var directOpenTask: Task<Void, Never>?
    @State private var importFailure: ImportFailure?
    @State private var error: String?
    @State private var editingCollection = false
    @State private var creatingCollection = false
    @State private var collectionsExpanded = false
    @State private var collectionToRename: ReaderCollection?
    @State private var collectionName = ""
    private enum MetadataField { case title, author }
    @FocusState private var metadataFocus: MetadataField?
    @State private var initialMetadataFocus: MetadataField = .title
    @State private var metadataFrame = CGRect.zero
    @State private var editingDetails: ReaderBookGeneration?
    @State private var bookTitle = ""
    @State private var bookAuthor = ""
    @State private var showingBackup = false
    @State private var shelfDrafts = ReaderShelfDrafts()
    @State private var knowledgeID: UUID?
    @State private var creatingKnowledge = false
    @State private var paraRequest = ReaderPARAView.Request(member: nil)
    @State private var paraOrigin: Shelf?
    @State private var showingRecoveredNotes = false
    @State private var pendingTrash: BookDeletionRequest?
    @State private var pendingDeletion: BookDeletionRequest?

    private struct BookDeletionRequest {
        var emptyTrash = false
        let books: [ReaderBook]
        let libraryRevision: UUID
        let library: ReaderLibrary
    }

    private typealias Shelf = ReaderBookList.Shelf


    private var filter: Shelf? {
        get {
            switch selection {
            case .newTab(let id): newTabShelves[id] ?? .all
            case .note: .notes
            case .library, .book: libraryShelf
            }
        }
        nonmutating set {
            if case .newTab(let id) = selection {
                newTabShelves[id] = newValue
            } else {
                libraryShelf = newValue
            }
        }
    }

    private typealias Sort = ReaderBookList.Sort

    private var sort: Sort {
        get { activeCollection == nil ? librarySort : collectionSort }
        nonmutating set {
            if activeCollection == nil { librarySort = newValue }
            else { collectionSort = newValue }
        }
    }

    private var readingTabs: ReaderTabs {
        get { tabState }
        nonmutating set {
            let previous = selection
            if previous != newValue.selection, filter == .notes, snapshotRevision == cloud.libraryRevision {
                if previous == .library { noteDrafts.captureOpenNote() }
                else if case .note(let id) = previous { noteDrafts.rememberOpenNote(id) }
            }
            if previous != newValue.selection, let scope = noteCitationRequest?.reference.source.bookScope,
               previous == .book(scope.bookID) {
                noteCitationRequest = nil
            }
            if case .newTab(let id) = previous, !newValue.order.contains(previous) {
                newTabShelves.removeValue(forKey: id)
            }
            guard !previous.showsWorkspace, previous != newValue.selection else {
                tabState = newValue
                return
            }
            let writer = positionWriter
            let revision = cloud.libraryRevision
            // Capture while the outgoing tab still owns its viewport and can write its position.
            writer.captureVisibleReadingPositions()
            tabState = newValue
            guard writer.hasPendingWrites else { return }
            Task {
                guard revision == cloud.libraryRevision else { return }
                await writer.flush()
            }
        }
    }

    private var selection: ReaderTabs.Selection {
        snapshotRevision == cloud.libraryRevision ? tabState.selection : .library
    }

    private var isReadingWindow: Bool { readingWindowID != nil }

    #if os(macOS)
    @State private var failedSnapshotRevision: UUID?
    @State private var pdfWindowID = UUID()

    private var shouldCloseEmptyReader: Bool {
        guard isReadingWindow else { return false }
        let failed = snapshotRevision != cloud.libraryRevision && failedSnapshotRevision == cloud.libraryRevision
        return ReaderMacWindowSlot.shouldCloseEmpty(
            snapshotReady: snapshotRevision == cloud.libraryRevision || failed, hasBooks: !readingTabs.books.isEmpty,
            pending: !failed && presentation.hasPendingRequests, openingFile: directOpenTask != nil,
            handoff: incomingReading != nil, showingError: error != nil)
    }

    private var pdfWindowProtection: ReaderPDFWindowProtection {
        ReaderPDFWindowProtection(intercept: pdfEditors.contains { !$0.canClose(false) }) { close in
            guard pendingPDFExit == nil else { return }
            let current = pdfEditors
            guard let editor = current.first(where: { !$0.canClose(false) }) else { close(); return }
            readingTabs.select(.book(editor.tab))
            guard current.allSatisfy({ $0.canClose(true) }) else {
                error = String(appLocalized: "Finish the current PDF operation before closing.")
                return
            }
            pendingPDFExit = .init(tab: nil, comparison: nil, account: cloud.libraryRevision,
                                   editors: current, finish: close)
        }
    }

    private func closeEmptyReaderIfNeeded() {
        guard shouldCloseEmptyReader, let readingWindowID,
              ReaderLibraryPresentation.existingReader(readingWindowID) === presentation,
              let window = presentation.windowSlot.owner, window.attachedSheet == nil else { return }
        window.performClose(nil)
    }
    #endif

    private var usesReadingWindows: Bool {
        #if os(iOS)
        UIDevice.current.userInterfaceIdiom == .pad && supportsMultipleWindows
        #else
        true
        #endif
    }

    private func revealLibrary() {
        #if os(iOS)
        saveReadingPositionsBeforeSuspension()
        openWindow(id: ReaderWindow.libraryID, value: ReaderWindow.libraryWorkspaceID)
        #else
        openWindow(id: ReaderWindow.libraryID)
        #endif
    }

    private var readingWindowTitle: String? {
        guard readingWindowID != nil, case .book(let id) = selection else { return nil }
        guard let title = readingTabs.books.first(where: { $0.id == id })?.title else { return nil }
        return bookCommands?.modifiedPDF == true ? "*" + title : title
    }

    private var isImmersive: Bool {
        controls.hidden && !selection.showsWorkspace
    }

    private var usesSeparateReadingPage: Bool { ReaderPresentation.usesFullReader }

    private func closeReaderTab(_ tab: ReaderTabs.Selection) {
        guard case .book(let id) = tab else { readingTabs.close(tab); return }
        leavingPDF(id) { readingTabs.close(tab) }
    }

    private func editors(in id: String, comparison: Bool?) -> [ReaderPDFEditorHandle] {
        pdfEditors.filter { $0.tab == id && (comparison == nil || $0.comparison == comparison) }
    }

    private func leavingPDF(_ id: String, comparison: Bool? = nil, finish: @escaping @MainActor () -> Void) {
        let current = editors(in: id, comparison: comparison)
        if current.allSatisfy({ $0.canClose(false) }) { finish(); return }
        guard pendingPDFExit == nil else { return }
        readingTabs.select(.book(id))
        guard current.allSatisfy({ $0.canClose(true) }), current.contains(where: \.modified) else {
            error = String(appLocalized: "Finish the current PDF operation before closing.")
            return
        }
        pendingPDFExit = .init(tab: id, comparison: comparison, account: cloud.libraryRevision,
                               editors: current, finish: finish)
    }

    private func finishPDFExit(_ request: ReaderPDFExit, saving: Bool) async {
        func valid(_ discard: Bool) -> Bool {
            let current = request.tab.map { editors(in: $0, comparison: request.comparison) } ?? pdfEditors
            return cloud.libraryRevision == request.account && current.count == request.editors.count
                && Set(current.map(\.revision)) == Set(request.editors.map(\.revision))
                && current.allSatisfy { $0.canClose(discard) }
        }
        guard valid(true) else { return }
        if saving {
            guard let writer = request.singleWriter, await writer.save(), valid(false) else { return }
        }
        request.finish()
    }

    private var tabBar: ReaderTabBar? {
        #if os(iOS)
        if isReadingWindow {
            return ReaderTabBar(tabs: readingTabs, select: { selection in
                if selection == .library { revealLibrary() }
            }, close: closeReaderTab, showsLibraryTab: false, standalone: true,
               closePublication: closePadPublication)
        }
        #endif
        guard !isReadingWindow, usesSeparateReadingPage || !isImmersive, snapshotRevision == cloud.libraryRevision,
              !readingTabs.books.isEmpty else { return nil }
        return ReaderTabBar(tabs: readingTabs, select: { readingTabs.select($0) }, close: closeReaderTab,
                            showsLibraryTab: !usesSeparateReadingPage, closePublication: closePadPublication)
    }

    #if os(iOS)
    private func returnToLibrary(from id: String) {
        guard ReaderLibraryPresentation.existingReader(id) === presentation else { return }
        saveReadingPositionsBeforeSuspension()
        ReaderLibraryPresentation.shared.returnToLibrary(from: id, using: openWindow)
    }
    #endif

    private var closePadPublication: (() -> Void)? {
        #if os(iOS)
        guard UIDevice.current.userInterfaceIdiom == .pad,
              case .book(let id) = selection,
              let book = readingTabs.books.first(where: { $0.id == id }),
              book.format == .pdf || book.format == .epub else { return nil }
        return {
            leavingPDF(id) {
                if let readingWindowID {
                    returnToLibrary(from: readingWindowID)
                } else {
                    readingTabs.close(id)
                    readingTabs.select(.library)
                }
            }
        }
        #else
        return nil
        #endif
    }

    private var protectedLibrary: some View {
        libraryContent
            #if os(macOS)
            .modifier(EBookMediaWindow())
            .background(pdfWindowProtection.frame(width: 0, height: 0))
            .onAppear { ReaderPDFQuit.positionWriters.add(positionWriter) }
            .onChange(of: pdfEditors, initial: true) { _, editors in
                ReaderPDFQuit.windows[pdfWindowID] = editors.isEmpty ? nil : editors
            }
            .onDisappear { ReaderPDFQuit.windows[pdfWindowID] = nil }
            #endif
    }

    private var pdfActions: some View {
        protectedLibrary
            .sheet(item: $pdfMergeRequest, onDismiss: beginPDFMerge) { request in
                ReaderPDFMergeOrder(books: request.books) { ordered in
                    orderedPDFsToMerge = ordered
                    pdfMergeRequest = nil
                }
            }
            .fileExporter(isPresented: $exportingMergedPDF, document: mergedPDF, contentTypes: [.pdf],
                          defaultFilename: String(appLocalized: "Merged PDF")) { result in
                mergedPDF = nil
                if case .failure(let failure) = result { error = failure.localizedDescription }
            } onCancellation: {
                mergedPDF = nil
            }
            .onDisappear { pdfMergeTask?.cancel() }
            .sheet(item: $pdfScriptRequest) { ReaderPDFScriptView(request: $0) }
            .onPreferenceChange(ReaderPDFEditorsPreference.self) { pdfEditors = $0 }
            .confirmationDialog("Save changes before closing the PDF?",
                                isPresented: Binding(get: { pendingPDFExit != nil }, set: { if !$0 { pendingPDFExit = nil } }),
                                titleVisibility: .visible, presenting: pendingPDFExit) { request in
                if request.singleWriter != nil {
                    Button("Save and Close") { Task { await finishPDFExit(request, saving: true) } }
                }
                Button("Discard Changes", role: .destructive) { Task { await finishPDFExit(request, saving: false) } }
                Button("Cancel", role: .cancel) {}
            } message: { request in
                if request.singleWriter != nil {
                    Text("Saving replaces the original PDF with the edited pages and displayed annotations. Earlier content may remain recoverable.")
                } else {
                    Text("Cancel to save each edited PDF or export a copy. Discarding closes the affected panes without saving.")
                }
            }
    }

    var body: some View {
        pdfActions
            .onPreferenceChange(ReaderBookCommandsPreference.self) { bookCommands = $0 }
            .focusedSceneValue(\.readerBookCommands, bookCommands)
            .focusedSceneValue(\.readerImportBooks, importBooksCommand)
            #if os(iOS)
            .focusedSceneValue(\.readerOpenBooks, ReaderOpenBooksActions(choose: openBooksCommand, reopen: openRecentBook))
            #endif
            .fileImporter(isPresented: $importing, allowedContentTypes: ReaderFormat.allCases.map(\.contentType),
                          allowsMultipleSelection: true) { result in
                switch result {
                case .success(let urls):
                    #if os(iOS)
                    if openingFiles {
                        for url in urls { presentation.enqueue(ReaderImportSource(url)) }
                        return
                    }
                    #endif
                    enqueueImports(urls.map(ReaderImportSource.init))
                case .failure(let failure):
                    error = failure.localizedDescription
                }
            }
            .task(id: cloud.libraryRevision) {
                guard snapshotRevision != cloud.libraryRevision else { return }
                #if os(macOS)
                let revision = cloud.libraryRevision
                failedSnapshotRevision = nil
                #endif
                do { try await loadSnapshot() }
                catch is CancellationError { return }
                catch {
                    #if os(macOS)
                    guard !Task.isCancelled, revision == cloud.libraryRevision else { return }
                    failedSnapshotRevision = revision
                    #endif
                    self.error = error.localizedDescription
                }
            }
            .onContinueUserActivity(ReaderHandoff.activityType, perform: continueReading)
            .task(id: incomingReading?.id) {
                if let incomingReading { await openHandoff(incomingReading) }
            }
            .onChange(of: presentation.generation, initial: true) { openPendingBooks() }
            .onChange(of: snapshotRevision) { openPendingBooks() }
            .onDisappear { directOpenTask?.cancel() }
            .sheet(item: $setupBatch, onDismiss: {
                if openingWorkDirectorySettings {
                    openingWorkDirectorySettings = false
                    openAppSettings()
                } else {
                    resumeImports()
                }
            }) { batch in
                VStack(alignment: .leading, spacing: 14) {
                    Text("设置工作目录").font(.headline)
                    Text("请在「设置 → 书库」选择工作目录。设置完成后将继续导入。")
                    Button("打开设置…") {
                        importsAwaitingWorkDirectory.append(batch)
                        openingWorkDirectorySettings = true
                        setupBatch = nil
                    }
                    Button("取消", role: .cancel) { setupBatch = nil }
                }
                .padding()
            }
            .onReceive(NotificationCenter.default.publisher(for: .readerWorkDirectoryChanged)) { _ in
                ReaderLANController.shared.scheduleScan()
                pendingImports.insert(contentsOf: importsAwaitingWorkDirectory, at: 0)
                importsAwaitingWorkDirectory.removeAll()
                resumeImports()
            }
            .sheet(item: $importPreview, onDismiss: resumeImports) { plan in
                ReaderImportPreview(plan: plan, opening: previewOpening) { choices, moving in
                    approvedImports = (plan, choices, moving)
                    importPreview = nil
                }
            }
            .onChange(of: importFailure == nil) { if importFailure == nil { resumeImports() } }
            .alert("Could Not Import Books", isPresented: Binding(
                get: { importFailure != nil }, set: { if !$0 { importFailure = nil } }
            ), presenting: importFailure) { failure in
                if !failure.retry.isEmpty {
                    Button("Retry") {
                        enqueueImports(failure.retry, opening: failure.opening, requiresLocation: failure.requiresLocation)
                    }
                }
                Button("OK", role: .cancel) {}
            } message: { failure in
                Text(failure.messages.joined(separator: "\n"))
            }
    }

    private var importBooksCommand: ReaderCommandActions.Action {
        {
            #if os(macOS)
            if isReadingWindow {
                ReaderLibraryPresentation.shared.requestsImportPicker = true
                openWindow(id: ReaderWindow.libraryID)
                return
            }
            #endif
            #if os(iOS)
            openingFiles = false
            #endif
            importing = true
        }
    }

    #if os(iOS)
    private var openBooksCommand: ReaderCommandActions.Action {
        {
            openingFiles = true
            importing = true
        }
    }

    private func openRecentBook(_ entry: ReaderRecentBooks.Entry) {
        do {
            guard presentation.enqueue(try entry.resolve()) else { throw ReaderFailure.invalidFormat }
        } catch {
            self.error = "\(entry.name) — \(error.localizedDescription)"
        }
    }
    #endif

    private var usesWideReadingLayout: Bool { !usesSeparateReadingPage && workspaceWidth >= 860 }
    private var readingNavigationVisible: Bool {
        !selection.showsWorkspace && usesWideReadingLayout && showsReadingNavigation && !isImmersive
    }

    private var openBooksSidebar: ReaderOpenBooksSidebar {
        ReaderOpenBooksSidebar(tabs: readingTabs, select: { readingTabs.select($0) }, close: { closeReaderTab(.book($0)) })
    }

    #if os(macOS)
    private func switchSavedPDF(_ file: ReaderDirectBook, tab: String, owner: UUID) -> Bool {
        guard let editor = editors(in: tab, comparison: nil).first(where: { $0.revision == owner }) else { return false }
        let target = ReaderWindow.fileID(file.source.url)
        guard ReaderLibraryPresentation.existingReader(target) == nil else { return false }
        var updated = readingTabs
        guard updated.switchSavedPDF(in: tab, comparison: editor.comparison, to: file) else { return false }
        if !editor.comparison, let readingWindowID {
            guard let sceneID, sceneID.wrappedValue == readingWindowID,
                  presentation.retarget(from: readingWindowID, to: target) else { return false }
            sceneID.wrappedValue = target
        }
        readingTabs = updated
        ReaderRecentBooks.shared.record(file)
        return true
    }
    #endif

    private var workspace: some View {
        VStack(spacing: 0) {
            if selection.showsWorkspace, !usesSeparateReadingPage, let tabBar { tabBar }
            HStack(spacing: 0) {
                #if os(iOS)
                if readingNavigationVisible {
                    openBooksSidebar.frame(width: 190)
                    Divider()
                }
                #endif
                ZStack {
                    if selection.showsWorkspace {
                        if isReadingWindow {
                            Color.clear
                        } else if usesSeparateReadingPage || filter == .notes {
                            notesWorkspace.readerPresentationBoundary()
                        } else {
                            libraryPane.readerPresentationBoundary()
                        }
                    }
                    ForEach(readingTabs.books, id: \.viewID) { book in
                        let isActive = selection == .book(book.id)
                        readingPane(book)
                            .environment(\.readerPDFTabID, book.id)
                            #if os(macOS)
                            .environment(\.readerSavedPDF, { file, owner in
                                switchSavedPDF(file, tab: book.id, owner: owner)
                            })
                            #endif
                            .readerPresentationBoundary()
                            .environment(\.readerTabIsActive, isActive)
                            .environment(\.readerHandoffInbox, isActive ? handoffInbox : nil)
                            .environment(\.readerTabBar, isActive ? tabBar : nil)
                            .environment(\.readerNavigationToggle, usesWideReadingLayout ? ReaderNavigationToggle(
                                isVisible: showsReadingNavigation, toggle: { showsReadingNavigation.toggle() }) : nil)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                            .opacity(isActive ? 1 : 0)
                            .allowsHitTesting(isActive)
                            .accessibilityHidden(!isActive)
                            .zIndex(isActive ? 1 : 0)
                    }
                }
            }
        }
    }

    private var libraryContent: some View {
        libraryAlerts
        .onChange(of: filter) { previous, current in
            inspectedFolderEntry = nil
            folderInspectionRequest = nil
            selectionRange = nil
            selectedBooks.removeAll()
            revealAfterTrash = nil
            if current != .para {
                paraRequest = .init(member: nil)
                paraOrigin = nil
            }
            if current != .knowledge {
                knowledgeID = nil
                creatingKnowledge = false
            }
            if current == .notes, let previous, previous != .notes { previousShelf = previous }
        }
        .onChange(of: collections.map(\.id)) { _, ids in
            if let activeCollection, !ids.contains(activeCollection) { filter = .all }
        }
        .onChange(of: visibleList.ids) { _, visible in
            selectionRange = nil
            selectedBooks.formIntersection(visible)
            if filter != .notes, let inspectedBookID, !visible.contains(inspectedBookID) {
                self.inspectedBookID = nil
            }
        }
        .task { cloud.restore() }
        .onReceive(NotificationCenter.default.publisher(for: .readerOrganizationChanged).receive(on: RunLoop.main)) { _ in
            if !isReadingWindow { organizationRefresh = UUID() }
        }
        .task(id: !isReadingWindow && snapshotRevision == cloud.libraryRevision ? organizationRefresh : nil) {
            guard !isReadingWindow, snapshotRevision == cloud.libraryRevision else { return }
            let account = cloud.libraryRevision
            do {
                let names = try await ReaderLibrary.shared.organizationSidebar()
                guard !Task.isCancelled, account == cloud.libraryRevision else { return }
                if organization != names { organization = names }
            } catch is CancellationError {
                return
            } catch {
                if !Task.isCancelled, account == cloud.libraryRevision { self.error = error.localizedDescription }
            }
        }
    }

    private var readerContent: some View {
        readerSurface
        .environment(\.readerPDFRevisionWrites, revisionWrites)
        .task(id: scenePhase == .active ? monitorSession : nil) {
            if scenePhase == .active { await monitorLinkedBooks() }
        }
        #if os(macOS)
        .onReceive(NotificationCenter.default.publisher(for: ReaderPositionUpdate.notification)) { event in
            guard let update = event.object as? ReaderPositionUpdate,
                  update.account == snapshotRevision, update.account == cloud.libraryRevision,
                  let index = snapshot.books.firstIndex(where: { $0.id == update.book.id }),
                  let next = update.applying(to: snapshot.books[index]) else { return }
            snapshot.books[index] = next
        }
        #endif
        .onReceive(NotificationCenter.default.publisher(for: .readerLibraryChanged)) { event in
            if let sender = event.object as? ReaderShelfRefreshQueue, sender === shelfRefresh { return }
            scheduleShelfRefresh(event.object as? ReaderShelfChange)
        }
        .onReceive(NotificationCenter.default.publisher(for: ReaderHomeIndex.changed).receive(on: RunLoop.main)) { _ in
            scheduleShelfRefresh()
        }
        .onChange(of: cloud.libraryRevision) {
            resetLibraryAccount()
            ReaderLANController.shared.scheduleScan()
        }
    }

    private var readerSurface: some View {
        titledWorkspace
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { workspaceWidth = $0 }
        .environment(\.readerWorkspaceWidth, workspaceWidth)
        .environment(\.openReaderPARA, ReaderAction(owner: noteActionOwner) { member in
            showPARA(member)
        })
        .environment(\.readerBookAI, bookAI)
        .environment(\.readerAIAnswerNoteWriter, ReaderAIAnswerNoteWriter(account: cloud.libraryRevision, drafts: noteDrafts,
                                                                           open: openSavedNote))
        .environment(\.readerAINoteCitationRequest, noteCitationRequest)
        .environment(\.openReaderSourceCitation, ReaderAsyncAction(owner: noteActionOwner, perform: openSourceCitation))
        .environment(\.saveReaderNoteExcerpt, ReaderAction(owner: noteActionOwner) { excerpt in
            excerptToSave = ReaderExcerptSaveRequest(draft: excerpt.draft, account: cloud.libraryRevision, theme: excerpt.theme, inbox: excerpt.inbox)
        })
        .environment(\.readerControls, controls)
        .environment(\.readerReadingPositionWriter, positionWriter)
        #if os(macOS)
        .task(id: snapshotRevision) {
            guard !isReadingWindow, let account = snapshotRevision, account == cloud.libraryRevision,
                  let library = snapshotLibrary else { return }
            let drafts = noteDrafts
            do {
                try await drafts.restoreStickyWindows(in: library, account: account) { id, trash in
                    guard account == cloud.libraryRevision else { return }
                    perform {
                        try await drafts.finishSticky(id, in: library, trash: trash)
                        if !trash, account == cloud.libraryRevision { openSavedNote(id) }
                    }
                }
            } catch {
                if !Task.isCancelled, account == cloud.libraryRevision { self.error = error.localizedDescription }
            }
        }
        .environment(\.readerUsesNativeEbookTitlebar, isReadingWindow && !isPDFReader)
        .modifier(ReaderPDFWindowAppearance(active: isPDFReader))
        .modifier(ReaderWindowReadingChrome(windowWidth: $windowWidth, immersive: isImmersive,
                                            isEPUB: isEPUBReader,
                                            showsWorkspaceTitle: isPDFReader || (!isReadingWindow && showsWorkspaceTitle),
                                            showsTabs: readingWindowID == nil && !readingTabs.order.isEmpty
                                                && snapshotRevision == cloud.libraryRevision,
                                            revealControls: readingWindowID == nil && !isPDFReader ? nil : { controls.show() }) {
            windowTabs
        })
        .onExitCommand {
            if let event = NSApp.currentEvent, event.type == .keyDown, event.isARepeat { return }
            if isPDFReader && controls.hidden { controls.show(); return }
            if canExitReaderFullScreen,
               let window = NSApp.keyWindow, window.styleMask.contains(.fullScreen),
               window.attachedSheet == nil {
                window.toggleFullScreen(nil)
            }
            controls.show()
        }
        .onChange(of: isPDFReader, initial: true) { _, readingPDF in
            if readingPDF { controls.show() }
        }
        .onChange(of: presentation.requestsImportPicker, initial: true) {
            if !isReadingWindow, presentation.requestsImportPicker {
                presentation.requestsImportPicker = false
                importing = true
            }
        }
        #elseif os(iOS)
        .toolbarVisibility(isImmersive || (!selection.showsWorkspace && controls.activeEPUBCurl != nil)
                           ? .hidden : .automatic, for: .statusBar)
        .persistentSystemOverlays(isImmersive ? .hidden : .automatic)
        #endif
        #if os(macOS)
        .task(id: shouldCloseEmptyReader) {
            guard shouldCloseEmptyReader else { return }
            // Let the current SwiftUI update finish applying queued requests.
            await Task.yield()
            if !Task.isCancelled { closeEmptyReaderIfNeeded() }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didEndSheetNotification)) { event in
            guard isReadingWindow, let window = event.object as? NSWindow,
                  window === presentation.windowSlot.owner else { return }
            Task { @MainActor in closeEmptyReaderIfNeeded() }
        }
        #else
        .onChange(of: readingTabs.books.count, initial: true) { previous, current in
            guard let readingWindowID else { return }
            if previous > 0, current == 0, directOpenTask == nil {
                returnToLibrary(from: readingWindowID)
            }
        }
        .onDisappear {
            if let readingWindowID { ReaderLibraryPresentation.closeReader(readingWindowID, presentation: presentation) }
        }
        .onChange(of: error) { previous, current in
            if let readingWindowID, previous != nil, current == nil, readingTabs.books.isEmpty, directOpenTask == nil {
                returnToLibrary(from: readingWindowID)
            }
        }
        #endif
        .onChange(of: selection) { _, value in
            if value.showsWorkspace { controls.show() }
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active, !isReadingWindow { scheduleShelfRefresh() }
            if phase != .active { saveReadingPositionsBeforeSuspension() }
        }
        #if os(macOS)
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.willResignActiveNotification)) { _ in
            saveReadingPositionsBeforeSuspension()
        }
        #endif
        .onDisappear {
            noteDrafts.stopReading()
            #if os(macOS)
            noteDrafts.closeStickyWindows()
            #endif
            Task { await positionWriter.flush() }
        }
    }

    @ViewBuilder
    private var titledWorkspace: some View {
        if readingWindowID != nil {
            workspace.navigationTitle(readingWindowTitle ?? String(appLocalized: "Ebook"))
        } else {
            workspace
        }
    }

    private func resetLibraryAccount() {
        fileCleanupIssue = nil
        shelfRefresh.cancel()
        importTask?.cancel()
        directOpenTask?.cancel()
        pendingImports.removeAll()
        setupBatch = nil
        importsAwaitingWorkDirectory.removeAll()
        openingWorkDirectorySettings = false
        approvedImports = nil
        importPreview = nil
        shelfDrafts = ReaderShelfDrafts()
        organization = .init()
        organizationRefresh = UUID()
        knowledgeID = nil
        creatingKnowledge = false
        paraRequest = .init(member: nil)
        paraOrigin = nil
        openingLinked?.cancel()
        checkingFiles = nil
        monitorSession = UUID()
        fileStates.removeAll()
        importFailure = nil
        pdfMergeTask?.cancel()
        pdfMergeRequest = nil
        orderedPDFsToMerge.removeAll()
        exportingMergedPDF = false
        mergedPDF = nil
        positionWriter.cancelPending()
        revisionWrites = ReaderPDFRevisionWrites()
        noteDrafts.stopReading()
        #if os(macOS)
        noteDrafts.closeStickyWindows()
        #endif
        noteDrafts = ReaderNoteDrafts()
        bookAI.stop()
        bookAI = ReaderBookAIWorkspace()
        requestedNote = nil
        noteCitationRequest = nil
        citedEdition = nil
        citedNote = nil
        excerptToSave = nil
        previousShelf = .all
        newTabShelves.removeAll()
        var tabs = tabState
        tabs.reconcileNotes(with: [:])
        tabState = tabs
        inspectedBookID = nil
        inspectedFolderEntry = nil
        folderInspectionRequest = nil
        revealAfterTrash = nil
        editingDetails = nil
        inspectorSection = .details
        showsLibraryInspector = false
        snapshot = ReaderLibrarySnapshot()
        bookList = ReaderBookList()
        snapshotLibrary = nil
        selectingBooks = false
        selectionRange = nil
        selectedBooks.removeAll()
        libraryShelf = .all
        bookFolderLocations.removeAll()
        primaryBookFolder = (false, false)
        pendingTrash = nil
        pendingDeletion = nil
        creatingCollection = false
        pdfReplacement = nil
        editionSwitch = nil
        showingRecoveredNotes = false
        perform(sync: false) {}
    }

    private var librarySheetContent: some View {
        #if os(iOS)
        ReaderDeferredContent { readerContent }
        #else
        readerContent
        #endif
    }

    private var librarySheets: some View {
        librarySheetContent
#if os(iOS)
        .sheet(item: $translatingBook) { PadTranslationView(book: $0) }
#endif
        .sheet(item: $checkingFiles) { book in
            fileAvailability(book, inline: false)
        }
        .alert("已替换原件", isPresented: Binding(
            get: { pdfReplacement != nil }, set: { if !$0 { pdfReplacement = nil } }
        ), presenting: pdfReplacement) { _ in
            Button("完成", role: .cancel) {}
        } message: { result in
            Text("有 \(result.archivedMarks) 条批注和 \(result.archivedBookmarks) 个书签找不到对应页面，已保留在归档中。")
        }
        .sheet(isPresented: $showingBackup) { ReaderBackupView() }
        #if !os(macOS)
        .sheet(isPresented: $showingSettings) { Settings() }
        #endif
        .sheet(item: $citedEdition) { presentation in
            ReaderCitedEditionView(presentation: presentation)
        }
        .sheet(item: $citedNote) { passage in
            ReaderCitedNoteView(passage: passage)
        }
        .sheet(item: $excerptToSave) { request in
            let excerpt = ReaderExcerptSaveView(request: request, drafts: noteDrafts, openNote: openSavedNote)
            if let theme = request.theme {
                excerpt
                    .presentationSizing(.fitted)
                    .presentationBackground(Color(cgColor: EBookTypography.background(theme).systemColor))
                    .preferredColorScheme(theme == .dark ? .dark : .light)
            } else {
                excerpt
            }
        }
        .sheet(isPresented: $showingRecoveredNotes) { ReaderRecoveredNotesView() }
    }

    private var libraryAlerts: some View {
        librarySheets
        .alert("Library", isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })) {
            Button("OK", role: .cancel) { error = nil }
        } message: {
            Text(error ?? "")
        }
        .alert("Move to Trash?", isPresented: Binding(
            get: { pendingTrash != nil }, set: { if !$0 { pendingTrash = nil } }
        ), presenting: pendingTrash) { request in
            Button("Cancel", role: .cancel) { pendingTrash = nil }
            Button("Move to Trash", role: .destructive) { confirmTrash(request) }
        } message: { request in
            if request.books.count == 1, let book = request.books.first {
                Text("“\(book.title)” will move to Trash. You can restore it later.")
            } else {
                Text("\(request.books.count) books will move to Trash. You can restore them later.")
            }
        }
        .alert(pendingDeletion?.emptyTrash == true ? "清空废纸篓？" : "Permanently Delete Books?", isPresented: Binding(
            get: { pendingDeletion != nil }, set: { if !$0 { pendingDeletion = nil } }
        ), presenting: pendingDeletion) { request in
            Button("Cancel", role: .cancel) { pendingDeletion = nil }
            Button(request.emptyTrash ? "清空废纸篓" : "Delete Permanently", role: .destructive) { permanentlyDelete(request) }
        } message: { request in
            Text(permanentDeletionMessage(request))
        }
        .alert("Rename Collection", isPresented: $editingCollection) {
            TextField("Name", text: $collectionName)
            Button("Cancel", role: .cancel) {}
            Button("Save") {
                let name = collectionName.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !name.isEmpty, let item = collectionToRename else { return }
                perform {
                    try await ReaderLibrary.shared.renameCollection(item, name: name)
                }
            }
        }
    }

    #if os(macOS)
    private var showsWorkspaceTitle: Bool {
        switch selection {
        case .library, .newTab: true
        case .book, .note: false
        }
    }

    private var isPDFReader: Bool {
        guard case .book(let id) = selection else { return false }
        return readingTabs.books.contains { $0.id == id && $0.format == .pdf }
    }

    private var canExitReaderFullScreen: Bool { isPDFReader || isEPUBReader }

    private var isEPUBReader: Bool {
        guard readingWindowID != nil, case .book(let id) = selection else { return false }
        return readingTabs.books.contains { $0.id == id && $0.format == .epub }
    }

    private var windowTabs: some View {
        let available = showsWorkspaceTitle ? windowWidth * 0.4 : 900
        let width = max(108, min(available, windowWidth - 208))
        let usesCompactTabs = windowWidth < 760 && !readingTabs.order.isEmpty
        return ReaderTabBar(tabs: readingTabs, select: { readingTabs.select($0) }, close: { tab in
            closeReaderTab(tab)
            if case .newTab(let id) = tab { newTabShelves.removeValue(forKey: id) }
        }, showsLibraryTab: false, usesWindowTitlebar: true, usesCompactWindowTitlebar: usesCompactTabs,
           comparisonTitle: { id in snapshot.books.first { $0.id == id }?.title },
           closeComparison: { id in
               leavingPDF(id, comparison: true) {
                   positionWriter.captureVisibleReadingPositions()
                   readingTabs.setComparison(nil, in: id)
               }
           },
           openNewTab: { readingTabs.openNewTab() })
        .frame(width: usesCompactTabs ? nil : width)
    }
    #endif

    @ViewBuilder
    private func readingPane(_ book: ReaderTabs.Book) -> some View {
        if book.format == .pdf, supportsPDFComparison {
            ReaderPDFSplitView(tab: book, books: snapshot.books, positionWriter: positionWriter, setComparison: { secondary in
                leavingPDF(book.id, comparison: true) { readingTabs.setComparison(secondary, in: book.id) }
            }, setPrimary: { replacement in
                leavingPDF(book.id, comparison: false) { readingTabs.replacePrimaryPDF(in: book.id, with: replacement) }
            }, chooseComparison: {
                leavingPDF(book.id, comparison: true) { readingTabs.chooseComparison(in: book.id) }
            }, importComparison: importComparison)
        } else if let direct = book.direct {
            ReaderBookView(bookID: direct.book.id, positionWriter: positionWriter, openingTab: book, direct: direct)
                .id(direct.book.id)
                .readerDocumentScope(direct: direct)
        } else {
            ReaderBookView(bookID: book.id, positionWriter: positionWriter, openingTab: book,
                           editionSwitch: editionSwitch?.bookID == book.id ? editionSwitch?.request : nil)
        }
    }

    private var supportsPDFComparison: Bool {
        #if os(iOS)
        UIDevice.current.userInterfaceIdiom == .pad
        #elseif os(macOS)
        true
        #else
        false
        #endif
    }

    private func importComparison(_ source: ReaderImportSource) async throws -> ReaderBook {
        let revision = cloud.libraryRevision
        if let directory = try ReaderLibrary.fixedIPadWorkDirectory() {
            try await ReaderLibrary.shared.prepareWorkDirectory(at: directory)
        }
        guard let plan = try await ReaderLibrary.shared.previewImports([source]), let item = plan.items.first else {
            if ReaderLibrary.usesFixedIPadWorkDirectory { throw ReaderBookFolder.Failure.unavailable }
            openAppSettings()
            throw ReaderFailure.storage("请在「设置 → 书库」选择工作目录，再导入对照书籍。")
        }
        let book = try await ReaderLibrary.shared.confirmImport(plan, item: item, category: item.defaultCategory)
        guard revision == cloud.libraryRevision else { throw ReaderFailure.cloudAccountChanged }
        var refreshed = false
        defer {
            NotificationCenter.default.post(name: .readerLibraryChanged, object: refreshed ? shelfRefresh : nil)
            cloud.requestSync()
        }
        try Task.checkCancellation()
        try await loadSnapshot()
        refreshed = true
        guard revision == cloud.libraryRevision else { throw ReaderFailure.cloudAccountChanged }
        return book
    }

    private var libraryPane: some View {
        NavigationSplitView(preferredCompactColumn: $libraryCompactColumn) {
            List(selection: Binding(get: { filter }, set: { filter = $0 })) {
                Section("Library") { libraryRows }
                organizationNavigation
                Section("Collections") {
                    collectionRows
                    Button("New Collection", systemImage: "plus", action: beginCollectionCreation)
                        .buttonStyle(.plain)
                }
            }
            .safeAreaInset(edge: .bottom, spacing: 0) {
                ReaderSidebarFooter(isTrashSelected: filter == .deleted, openTrash: { showShelf(.deleted) })
            }
            .navigationTitle("Library")
            .navigationSplitViewColumnWidth(min: 175, ideal: 220)
        } detail: {
            libraryDetail
        }
        .modifier(ReaderLibraryDrops(handle: handleLibraryDrop, importFiles: importDroppedFiles))
    }

    private var notesWorkspace: some View {
        ReaderPersonalNotesView(drafts: noteDrafts, requestedNote: $requestedNote,
                                workspace: usesSeparateReadingPage ? unifiedWorkspace : nil,
                                openSettings: openAppSettings) {
            showShelf(previousShelf)
        }
        .id(cloud.libraryRevision)
        .modifier(ReaderLibraryDrops(handle: handleLibraryDrop, importFiles: importDroppedFiles))
    }

    private func openAppSettings() {
        #if os(macOS)
        openSettings()
        #else
        showingSettings = true
        #endif
    }

    private var unifiedWorkspace: ReaderUnifiedNotesWorkspace {
        ReaderUnifiedNotesWorkspace(
            showsNotes: filter == .notes, column: $libraryCompactColumn,
            libraryNavigation: AnyView(unifiedLibraryNavigation), organizationNavigation: AnyView(organizationNavigation),
            libraryDetail: AnyView(libraryDetail),
            showNotes: { showShelf(.notes) }, newCollection: beginCollectionCreation,
            libraryCreationItems: AnyView(libraryCreationItems),
            creatingCollection: creatingCollection,
            isLibraryTrashSelected: filter == .deleted,
            openLibraryTrash: { showShelf(.deleted) },
            tab: selection, didOpenNote: { note in readingTabs.openNote(note.id, title: note.displayTitle) },
            didRefreshNotes: { notes in
                guard !readingTabs.noteTitles.isEmpty else { return }
                readingTabs.reconcileNotes(with: Dictionary(uniqueKeysWithValues: notes.map { ($0.id, $0.displayTitle) }))
            })
    }

    @ViewBuilder
    private var unifiedLibraryNavigation: some View {
        Section(isExpanded: $libraryExpanded) {
            libraryRows
            DisclosureGroup(isExpanded: $collectionsExpanded) { collectionRows } label: {
                ReaderSidebarDisclosureLabel(title: "Collections", isExpanded: $collectionsExpanded)
            }
        } header: {
            ReaderSidebarDisclosureLabel(title: "Library", isExpanded: $libraryExpanded, isSectionHeader: true)
        }
    }

    @ViewBuilder
    private var organizationNavigation: some View {
        if ReaderKnowledgeView.supported {
            Section(isExpanded: $knowledgeExpanded) {
                ReaderWorkspaceSidebarRow(selected: filter == .knowledge && knowledgeID == nil,
                                          action: { openKnowledge(nil) }) {
                    Label("All Knowledge Bases", systemImage: "books.vertical")
                }
                ForEach(organization.bases) { base in
                    ReaderWorkspaceSidebarRow(selected: filter == .knowledge && knowledgeID == base.id,
                                              action: { openKnowledge(base.id) }) {
                        Label { Text(verbatim: base.name).lineLimit(1) } icon: { Image(systemName: "book.closed") }
                    }
                }
            } header: {
                ReaderSidebarDisclosureLabel(title: "知识库", isExpanded: $knowledgeExpanded, isSectionHeader: true)
            }
        }
        Section(isExpanded: $paraExpanded) {
            paraShelf(.project, expanded: $projectsExpanded)
            paraShelf(.area, expanded: $areasExpanded)
            paraShelf(.resource, expanded: $resourcesExpanded)
            paraShelf(nil, expanded: $archivesExpanded)
        } header: {
            ReaderSidebarDisclosureLabel(title: "PARA", isExpanded: $paraExpanded, isSectionHeader: true)
        }
    }

    private var iCloudDriveBooks: ReaderBookFolder.Location? {
        bookFolderLocations.first(where: \.isICloudDriveBooks)
    }

    @ViewBuilder
    private var libraryRows: some View {
#if os(iOS)
        if ReaderLibrary.usesFixedIPadWorkDirectory {
            shelf("My Files", icon: "folder", tag: .myFiles)
            .accessibilityIdentifier("ReaderMyFiles")
        }
#endif
        shelf("All Books", icon: "books.vertical", tag: .all)
        DisclosureGroup(isExpanded: $bookFoldersExpanded) {
            shelf("主目录", icon: "folder", tag: .bookFolder(nil))
            if primaryBookFolder.configured && !primaryBookFolder.synced {
                shelf("本机书库", icon: "books.vertical", tag: .bookFolder(""))
                #if os(iOS)
                if !ReaderLibrary.usesFixedIPadWorkDirectory {
                    shelf("收件箱", icon: "tray", tag: .syncFolder(.inbox))
                }
                #endif
            }
            ForEach(bookFolderLocations.filter { !$0.id.isEmpty && !$0.isICloudDriveBooks }) { location in
                shelf(.bookFolder(location.id)) {
                    Label { Text(verbatim: location.displayName) } icon: { Image(systemName: "folder") }
                }
            }
            if primaryBookFolder.synced {
                shelf("Synomancer In Cloud", icon: "icloud", tag: .syncFolder(.books))
                #if os(iOS)
                if !ReaderLibrary.usesFixedIPadWorkDirectory {
                    shelf("收件箱", icon: "tray", tag: .syncFolder(.inbox))
                }
                #endif
            }
            if let iCloudDriveBooks {
                shelf("Books in iCloud", icon: "books.vertical", tag: .bookFolder(iCloudDriveBooks.id))
            }
        } label: {
            ReaderSidebarDisclosureLabel(title: "书籍目录", icon: "folder", isExpanded: $bookFoldersExpanded)
        }
        shelf("Continue Reading", icon: "book", tag: .reading)
        shelf("Ebooks", icon: "book.closed", tag: .ebooks)
        shelf("PDFs", icon: "doc.richtext", tag: .pdf)
        shelf("Want to Read", icon: "bookmark", tag: .wantToRead)
        shelf("Finished", icon: "checkmark.circle", tag: .finished)
        shelf("Downloaded", icon: "arrow.down.circle", tag: .downloaded)
        if !usesSeparateReadingPage { shelf("Notes", icon: "note.text", tag: .notes) }
        if snapshot.hasRecoveredNotes {
            Button("Recovered Notes", systemImage: "note.text") { showingRecoveredNotes = true }
                .buttonStyle(.plain)
        }
    }

    @ViewBuilder
    private var collectionRows: some View {
        if creatingCollection {
            ReaderSidebarCreationField(prompt: "收藏夹名称", identifier: "CreateCollectionInline",
                                       save: createCollection, cancel: { creatingCollection = false })
                .id(ReaderSidebarCreation.collection)
        }
        ForEach(collections) { collection in
            shelf(.collection(collection.id)) { Label(collection.name, systemImage: "folder") }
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
    }

    private var organizing: Bool { filter == .knowledge || filter == .para }

    @ViewBuilder
    private var libraryDetail: some View {
        #if os(macOS)
        if filter == .knowledge {
            catalogShelf.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                .navigationTitle(shelfTitle)
        } else {
            catalogShelf
                .readerWorkspaceInspector(isPresented: $showsLibraryInspector) { shelfInspector }
                .navigationTitle(shelfTitle)
                .toolbar { libraryToolbar }
        }
        #else
        if filter == .myFiles {
            NavigationStack {
                MyFilesView(iCloudDriveBooksID: iCloudDriveBooks?.id)
                    .navigationDestination(for: MyFilesDestination.self) { destination in
                        switch destination {
                        case .bookInbox:
                            let localInbox = primaryBookFolder.configured && !primaryBookFolder.synced ? "" : ReaderBookFolder.localInbox
                            MyFilesBookLocation(title: "Inbox", bookAction: "Receive Books", directory: {
                                guard let root = try ReaderLibrary.fixedIPadWorkDirectory() else {
                                    throw ReaderBookFolder.Failure.unavailable
                                }
                                return try ReaderLibrary.prepareSiblingInbox(in: root)
                            }) {
                                folderShelf(location: localInbox, scope: .inbox,
                                            opensIndependently: false, showsInspector: false)
                                    .navigationTitle(Text(verbatim: "Inbox"))
                                    .navigationBarTitleDisplayMode(.inline)
                                    .toolbar {
                                        ToolbarItem(placement: .primaryAction) {
                                            Button("Import Books", systemImage: "square.and.arrow.down", action: importBooksCommand)
                                        }
                                    }
                            }
                        case .iCloudDriveBooks(let id):
                            if let iCloudDriveBooks, iCloudDriveBooks.id == id, let directory = iCloudDriveBooks.url {
                                MyFilesBookLocation(title: iCloudDriveBooks.displayName, bookAction: "Open Book Shelf", directory: { directory }) {
                                    folderShelf(location: id, scope: .all, opensIndependently: true, showsInspector: false)
                                        .navigationTitle("Books in iCloud")
                                        .navigationBarTitleDisplayMode(.inline)
                                }
                            } else {
                                ContentUnavailableView("Books in iCloud", systemImage: "books.vertical",
                                                       description: Text("Add iCloud Drive → Books in Book Sources."))
                            }
                        }
                    }
            }
        } else if filter == .knowledge {
            catalogShelf
                .navigationTitle(shelfTitle)
                .navigationBarTitleDisplayMode(.inline)
        } else {
            Group {
                if organizing {
                    catalogShelf
                } else {
                    catalogShelf.searchable(text: $query, prompt: filter?.isBookFolder == true ? Text("Book filename") : Text("Title or author"))
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            .navigationTitle(shelfTitle)
            // Folder headers sit above the scrolling list or grid. Keep the iPad
            // navigation bar at one height when switching shelves and layouts.
            .navigationBarTitleDisplayMode(UIDevice.current.userInterfaceIdiom == .pad ? .inline : .automatic)
            .toolbar { libraryToolbar }
            .readerWorkspaceInspector(isPresented: $showsLibraryInspector) { shelfInspector }
        }
        #endif
    }

    @ViewBuilder
    private var catalogShelf: some View {
        if organizing {
            let account = cloud.libraryRevision
            Group {
                if filter == .knowledge {
                    ReaderKnowledgeView(account: account, initialBaseID: knowledgeID, selectionChanged: { id in
                        knowledgeID = id
                        creatingKnowledge = false
                    }, startsNew: creatingKnowledge, drafts: shelfDrafts, open: openMember)
                        .id(knowledgeRouteID)
                        .accessibilityIdentifier("LibraryKnowledgeShelf")
                } else {
                    ReaderPARAView(request: paraRequest, account: account, drafts: shelfDrafts,
                                   finishAssignment: finishAssignment, selectionChanged: selectGroup, open: openMember)
                        .id(paraRequest.id)
                        .accessibilityIdentifier("LibraryPARAShelf")
                }
            }
            .id(account)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        } else if let shelf = filter?.bookFolderSelection {
            folderShelf(location: shelf.location, scope: shelf.scope,
                        opensIndependently: filter?.opensFolderBooksIndependently == true, showsInspector: showsLibraryInspector)
        } else {
            booksView
        }
    }

    @ViewBuilder
    private func folderShelf(location: String?, scope: ReaderBookFolder.ListingScope,
                             opensIndependently: Bool, showsInspector: Bool) -> some View {
        if let library = snapshotLibrary, let account = snapshotRevision, account == cloud.libraryRevision {
            let inbox = scope == .inbox
            let title = scope == .books ? shelfTitle : iCloudDriveBooks.flatMap { $0.id == location ? $0.displayName : nil }
            ReaderBookFolderView(library: library, location: location, scope: scope, title: title,
                                 categories: bookFolderLocations, thumbnails: thumbnails, snapshot: snapshot,
                                 query: inbox ? "" : query, formatFilter: inbox ? "" : formatFilter,
                                 opensIndependently: opensIndependently,
                                 showsInspector: showsInspector, inspection: inbox ? .constant(nil) : $inspectedFolderEntry,
                                 inspectionRequest: inbox ? nil : folderInspectionRequest,
                                 openSettings: openAppSettings, openDirect: { book in
                guard account == cloud.libraryRevision else { return }
                if usesReadingWindows {
                    route(.original(book, account: account), for: book.book)
                } else {
                    readingTabs.open(book)
                    controls.show()
                }
                ReaderRecentBooks.shared.record(book)
            }) { book in
                guard account == cloud.libraryRevision else { return }
                open(book)
                perform {}
            }
            .id("\(account)/\(location ?? "workspace")/\(scope.rawValue)")
        } else {
            ProgressView()
        }
    }

    private func fileAvailability(_ book: ReaderBook, inline: Bool) -> some View {
        ReaderFileAvailabilityView(scope: book.generation, account: cloud.libraryRevision, inline: inline,
                                   recordTab: inline ? $recordTab : nil, format: book.format,
                                   pdfReplaced: { result in
            pdfReplacement = result
            if inspectedBookID == book.id { inspectedBookID = result.book.id }
            if inspectedFolderEntry?.bookID == book.id { inspectedFolderEntry?.bookID = result.book.id }
        }, openReplacement: { updated in
            perform {}
            showVerifiedBook(updated)
        }) { original in
            if usesReadingWindows {
                route(.original(original, account: cloud.libraryRevision), for: book)
            } else {
                readingTabs.open(original)
            }
        }
    }

    private func editMetadata(_ book: ReaderBook, field: MetadataField = .title) {
        inspect(book, section: .details)
        bookTitle = book.title
        bookAuthor = book.author
        initialMetadataFocus = field
        editingDetails = book.generation
    }

    private func saveMetadata(_ book: ReaderBook) {
        guard editingDetails == book.generation else { return }
        editingDetails = nil
        guard book.removedAt == nil, let library = snapshotLibrary,
              let account = snapshotRevision, account == cloud.libraryRevision else { return }
        let trimmedTitle = bookTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        let title = trimmedTitle.isEmpty ? book.title : trimmedTitle
        let author = bookAuthor.trimmingCharacters(in: .whitespacesAndNewlines)
        guard title != book.title || author != book.author else { return }
        perform {
            guard account == cloud.libraryRevision else { throw ReaderFailure.cloudAccountChanged }
            try await library.updateMetadata(book.id, title: title, author: author, expectedGeneration: book.generation.number)
        }
    }

    @ViewBuilder
    private func inspectorMetadata(_ book: ReaderBook) -> some View {
        if editingDetails == book.generation, book.removedAt == nil {
            VStack(alignment: .leading, spacing: 8) {
                TextField("Title", text: $bookTitle)
                    .focused($metadataFocus, equals: .title)
                TextField("Author", text: $bookAuthor)
                    .focused($metadataFocus, equals: .author)
            }
            .textFieldStyle(.roundedBorder)
            .onAppear { metadataFocus = initialMetadataFocus }
            .onSubmit { saveMetadata(book) }
            .onChange(of: metadataFocus) { previous, current in
                if previous != nil && current == nil { saveMetadata(book) }
            }
            .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { metadataFrame = $0 }
            .onDisappear { saveMetadata(book) }
            #if os(macOS)
            .onExitCommand { editingDetails = nil }
            #else
            .onKeyPress(.escape) {
                editingDetails = nil
                return .handled
            }
            #endif
        } else {
            metadataLabel(book.title, for: book, field: .title)
                .font(.title2.weight(.semibold))
            let author = book.author.trimmingCharacters(in: .whitespacesAndNewlines)
            metadataLabel(author.isEmpty ? String(appLocalized: "Anonymous") : author, for: book, field: .author)
                .foregroundStyle(.secondary)
        }
    }

    @ViewBuilder
    private func metadataLabel(_ value: String, for book: ReaderBook, field: MetadataField) -> some View {
        let label = Text(verbatim: value)
            .lineLimit(1)
            .truncationMode(.middle)
            .textSelection(.enabled)
            .help(Text(verbatim: value))
        if book.removedAt == nil {
            label
                .simultaneousGesture(TapGesture(count: 2).onEnded { editMetadata(book, field: field) })
                .accessibilityAction(named: Text(field == .title ? "Edit Book Details" : "Edit Author")) {
                    editMetadata(book, field: field)
                }
        } else {
            label
        }
    }

    private func translationButton(_ book: ReaderBook) -> some View {
        Button("译成中文书", systemImage: "character.book.closed") { translatingBook = book }
            .buttonStyle(.bordered)
            .padding(.vertical, 8)
    }

    private var shelfInspector: some View {
        if filter?.isBookFolder == true {
            let book = inspectedFolderEntry?.bookID.flatMap { snapshot.book(id: $0) }
            if filter?.opensFolderBooksIndependently == true, book?.removedAt != nil {
                return bookInspector(nil, folder: inspectedFolderEntry)
            }
            return bookInspector(book, folder: inspectedFolderEntry)
        }
        return bookInspector(visibleBooks.first { $0.id == inspectedBookID }, folder: nil)
    }

    private func bookInspector(_ book: ReaderBook?, folder: ReaderBookFolderInspection?) -> some View {
        ReaderInspectorPanel(title: "Book Inspector", selection: $inspectorSection) {
            if let folder, book == nil, inspectorSection == .details {
                ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        Text(folder.entry.title).font(.headline)
                        Text(verbatim: folder.path).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                        Text(folder.entry.format.rawValue.uppercased()).font(.caption.monospaced()).foregroundStyle(.secondary)
                        HStack(spacing: 10) {
                            Button("Open Book", systemImage: "book") {
                                folderInspectionRequest = .init(entryID: folder.entry.id, action: .open)
                            }
                            .buttonStyle(.borderedProminent)
                            if filter?.opensFolderBooksIndependently == true {
                                Button("Register Book", systemImage: "books.vertical") {
                                    folderInspectionRequest = .init(entryID: folder.entry.id, action: .register)
                                }
                                .buttonStyle(.bordered)
                            }
                        }
                    }
                    .padding(20)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            } else if inspectorSection == .ai {
                if let book, book.removedAt == nil {
                    #if os(iOS)
                    if UIDevice.current.userInterfaceIdiom == .pad { translationButton(book) }
                    #else
                    translationButton(book)
                    #endif
                }
                #if os(macOS)
                ApplicationEntry(chatDetailOnly: true, bookDetails: book.map {
                    ReaderAISource(title: $0.title, author: $0.author, format: $0.format.rawValue.uppercased())
                })
                .environment(\.translationRequest, $translatingBook)
                .id(book?.generation)
                #else
                let hasUnencryptedPDF = book?.pdfEncrypted == false && book?.requiresPassword == false
                if let book, book.format != .pdf || hasUnencryptedPDF || book.removedAt != nil {
                    ReaderBookAIPanel(book: book, pdfAccess: hasUnencryptedPDF ? .unrestricted : nil,
                                      openBook: { openFromInspector(book, folder: folder) })
                        .id(book.generation)
                } else {
                    ApplicationEntry(chatDetailOnly: true)
                }
                #endif
            } else if let book {
                ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        cover(for: book)
                            .frame(width: 110, height: 150)
                            .background(.quaternary, in: .rect(cornerRadius: 8))
                            .clipShape(.rect(cornerRadius: 8))
                            .accessibilityHidden(true)
                        inspectorMetadata(book)
                        HStack(spacing: 10) {
                            Text(book.format.rawValue.uppercased()).font(.caption.monospaced())
                            Text(ByteCountFormatter.string(fromByteCount: book.bytes, countStyle: .file))
                            inspectorFileWarning(book)
                        }
                        .foregroundStyle(.secondary)
                        inspectorProgress(book)
                        if book.removedAt == nil {
                            HStack(spacing: 12) {
                                Button("Open Book", systemImage: "book") { openFromInspector(book, folder: folder) }
                                    .buttonStyle(.borderedProminent)
                                deleteBookButton(book)
                                    .labelStyle(.titleOnly)
                                    .buttonStyle(.bordered)
                            }
                        }
                        Divider()
                        VStack(alignment: .leading, spacing: 12) {
                            bookActions(book, inline: true)
                        }
                        .labelStyle(.titleAndIcon)
                        .buttonStyle(.borderless)
                        .multilineTextAlignment(.leading)
                    }
                    .padding(20)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            } else {
                ContentUnavailableView("Select a Book", systemImage: "book.closed")
            }
        }
        .accessibilityIdentifier("LibraryBookInspector")
        .modifier(ReaderRevisionTapScope())
        .simultaneousGesture(SpatialTapGesture(coordinateSpace: .global).onEnded { tap in
            if let book, editingDetails == book.generation, !metadataFrame.contains(tap.location) {
                saveMetadata(book)
            }
        }, isEnabled: editingDetails != nil)
    }

    private func openFromInspector(_ book: ReaderBook, folder: ReaderBookFolderInspection?) {
        if let folder { folderInspectionRequest = .init(entryID: folder.entry.id, action: .open) }
        else { open(book) }
    }

    private func openSavedNote(_ id: UUID) {
        if isReadingWindow {
            ReaderLibraryPresentation.shared.enqueue(.note(id, account: cloud.libraryRevision))
            revealLibrary()
            return
        }
        if !selection.showsWorkspace { readingTabs.select(.library) }
        requestedNote = id
        showShelf(.notes)
    }

    private func saveReadingPositionsBeforeSuspension() {
        let writer = positionWriter
        writer.captureVisibleReadingPositions()
        guard writer.hasPendingWrites else { return }
        #if os(iOS)
        var assertion = UIBackgroundTaskIdentifier.invalid
        let endAssertion: @MainActor @Sendable () -> Void = {
            guard assertion != .invalid else { return }
            UIApplication.shared.endBackgroundTask(assertion)
            assertion = .invalid
        }
        assertion = UIApplication.shared.beginBackgroundTask(withName: "Save reading positions", expirationHandler: endAssertion)
        #endif
        Task {
            await writer.flush()
            #if os(iOS)
            endAssertion()
            #endif
        }
    }

    private func importDroppedFiles(_ urls: [URL]) -> Bool {
        let files = urls.filter(\.isFileURL)
        guard !files.isEmpty else { return false }
        enqueueImports(files.map(ReaderImportSource.init))
        return true
    }

    private var openNotesButton: some View {
        Button("Notes", systemImage: "note.text") { filter = .notes }
            .labelStyle(.titleAndIcon)
            .accessibilityIdentifier("OpenReaderNotes")
    }

    private var libraryInspectorButton: some View {
        Button("Book Details and AI", systemImage: "sidebar.trailing") {
            showsLibraryInspector.toggle()
        }
        .accessibilityValue(showsLibraryInspector ? "Shown" : "Hidden")
    }

    @ToolbarContentBuilder
    private var libraryToolbar: some ToolbarContent {
        #if os(iOS)
        if !usesSeparateReadingPage { ToolbarItem(placement: .topBarLeading) { openNotesButton } }
        if let onClose {
            ToolbarItem(placement: .cancellationAction) {
                Button("Done", systemImage: "xmark", action: onClose)
            }
        }
        #endif
        ReaderWorkspaceToolbar(
            search: organizing ? nil : .init(
                prompt: filter?.isBookFolder == true ? "Book filename" : "Title or author",
                text: $query, identifier: "ReaderLibrarySearch"
            ),
            backup: .init(title: "Library Backup", icon: "externaldrive") { showingBackup = true },
            select: !organizing && filter?.isBookFolder != true
                ? .init(title: selectingBooks ? "Done Selecting" : "Select Books",
                        icon: selectingBooks ? "checkmark" : "checkmark.circle",
                        enabled: selectingBooks || !visibleBooks.isEmpty) {
                    selectionRange = nil
                    selectingBooks.toggle()
                    if !selectingBooks { selectedBooks.removeAll() }
                } : nil,
            display: organizing ? nil : .display(grid: thumbnails) { thumbnails.toggle() }
        ) {
            if importTask != nil {
                ProgressView().controlSize(.small).accessibilityLabel("Importing books")
                Button("Cancel Import", systemImage: "xmark.circle") {
                    pendingImports.removeAll()
                    importTask?.cancel()
                }
            }
            #if os(macOS)
            if pdfMergeTask != nil {
                ProgressView().controlSize(.small).accessibilityLabel("Merging PDFs")
                Button("Cancel PDF Merge", systemImage: "xmark.circle") { pdfMergeTask?.cancel() }
            }
            #endif
            #if os(iOS)
            Button("Open Book", systemImage: "folder", action: openBooksCommand)
            #endif
            Button("Import Books", systemImage: "square.and.arrow.down", action: importBooksCommand)
            if !usesSeparateReadingPage {
                Menu("新建", systemImage: "plus") { libraryCreationItems }
                    .accessibilityIdentifier("ReaderLibraryCreateMenu")
            }
        } filters: {
            if !organizing && filter?.isBookFolder != true {
                Menu("Sort", systemImage: "arrow.up.arrow.down") {
                    Picker("Sort", selection: Binding(get: { sort }, set: { sort = $0 })) {
                        ForEach(Sort.allCases.filter { $0 != .manual || activeCollection != nil }, id: \.self) {
                            Text($0.name).tag($0)
                        }
                    }
                }
            }
            if !organizing {
                Menu("Filter", systemImage: "line.3.horizontal.decrease.circle") {
                    Picker("Format", selection: $formatFilter) {
                        Text("All Formats").tag("")
                        ForEach(ReaderFormat.allCases, id: \.rawValue) { format in
                            Text(format.rawValue.uppercased()).tag(format.rawValue)
                        }
                    }
                    if filter?.isBookFolder != true { Toggle("Downloaded Only", isOn: $downloadedOnly) }
                }
            }
        } inspector: {
            libraryInspectorButton
        }
    }

    private var libraryCreationItems: some View {
        Group {
            ForEach(ReaderPARA.Category.allCases, id: \.self) { category in
                Button { beginGroupCreation(category) } label: { paraLabel(category) }
            }
            Button { beginGroupCreation(nil) } label: { paraLabel(nil) }
            if ReaderKnowledgeView.supported {
                Button("知识库", systemImage: "books.vertical") {
                    openKnowledge(nil)
                    creatingKnowledge = true
                }
            }
        }
        .labelStyle(.titleAndIcon)
        .disabled(snapshotRevision != cloud.libraryRevision)
    }

    private func selectionBar(_ books: [ReaderBook]) -> some View {
        let allSelected = !books.isEmpty && books.allSatisfy { selectedBooks.contains($0.id) }
        let pdfs = books.filter { selectedBooks.contains($0.id) && $0.format == .pdf }
        return Group {
            #if os(macOS)
            FlowLayout(spacing: 8) {
                selectionControls(books, allSelected: allSelected, pdfs: pdfs)
            }
            #else
            ViewThatFits(in: .horizontal) {
                HStack { selectionControls(books, allSelected: allSelected, pdfs: pdfs) }.fixedSize()
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 150), alignment: .leading)]) {
                    selectionControls(books, allSelected: allSelected, pdfs: pdfs)
                }
            }
            #endif
        }
        .buttonStyle(.bordered)
        .labelStyle(.titleOnly)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(.bar)
        .onChange(of: selectedBooks) { newBatchGroup = nil }
        .alert("新建\(newBatchGroup?.label ?? "分组")", isPresented: Binding(
            get: { newBatchGroup != nil }, set: { if !$0 { newBatchGroup = nil } }
        ), presenting: newBatchGroup) { category in
            TextField("分组名称", text: $batchGroupName)
            Button("创建并加入") {
                addSelection(books, to: category, groupID: nil, name: batchGroupName)
            }.disabled(batchGroupName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            Button("Cancel", role: .cancel) {}
        }
    }

    private func applySelection(_ books: [ReaderBook], sync: Bool,
                                action: @escaping @Sendable (ReaderLibrary, UUID, [ReaderBookGeneration]) async throws -> Void) {
        guard let library = snapshotLibrary, let account = snapshotRevision, account == cloud.libraryRevision else { return }
        let selection = books.filter { selectedBooks.contains($0.id) }.map(\.generation)
        guard !selection.isEmpty, selection.count == selectedBooks.count else { return }
        perform(sync: sync) {
            let scope = try await library.researchLocation().scope
            guard account == cloud.libraryRevision else { return }
            try await action(library, scope, selection)
        }
    }

    private func addSelection(_ books: [ReaderBook], to category: ReaderPARA.Category, groupID: UUID?, name: String) {
        applySelection(books, sync: false) { library, scope, selection in
            try await library.addBooksToPARA(selection, scope: scope, category: category, groupID: groupID, name: name)
        }
    }

    @ViewBuilder
    private func batchOrganizationMenus(_ books: [ReaderBook]) -> some View {
        let selection = books.filter { selectedBooks.contains($0.id) }
        let unavailable = selection.isEmpty || snapshotLibrary == nil || snapshotRevision != cloud.libraryRevision
        Menu("阅读状态") {
            ForEach(ReaderStatus.allCases) { status in
                let current = selection.allSatisfy { $0.status == status }
                Button {
                    applySelection(books, sync: true) { library, scope, generations in
                        try await library.setStatus(status, for: generations, scope: scope)
                    }
                } label: {
                    if current { Label(status.name, systemImage: "checkmark") }
                    else { Text(status.name) }
                }.disabled(current)
            }
        }.disabled(unavailable)
        Menu("加入 PARA 分组") {
            ForEach(ReaderPARA.Category.allCases, id: \.self) { category in
                Section(category.label) {
                    ForEach(organization.groups[category] ?? []) { group in
                        Button(group.name) {
                            addSelection(books, to: category, groupID: group.id, name: group.name)
                        }
                    }
                    Button("新建\(category.label)…", systemImage: "plus") {
                        batchGroupName = ""
                        newBatchGroup = category
                    }
                }
            }
        }.disabled(unavailable || selection.contains { $0.requiresPassword || $0.pdfEncrypted == true })
        removalMenu(books, selected: Set(selection.map(\.generation)))
            .disabled(unavailable)
    }

    private func removalMenu(_ books: [ReaderBook], selected: Set<ReaderBookGeneration>) -> some View {
        let matches = organization.bookGroups.filter { !$0.books.isDisjoint(with: selected) }
        return Menu("移出 PARA 分组") {
            ForEach(ReaderPARA.Category.allCases, id: \.self) { category in
                let groups = matches.filter { $0.category == category }
                if !groups.isEmpty {
                    Section(category.label) {
                        ForEach(groups) { group in
                            let count = group.books.intersection(selected).count
                            Button("\(group.name)（\(count) 本）") {
                                applySelection(books, sync: false) { library, scope, generations in
                                    try await library.removeBooksFromPARA(generations, scope: scope, groupID: group.id,
                                                                        expected: group.version)
                                }
                            }
                        }
                    }
                }
            }
        }
        .disabled(matches.isEmpty)
        .help(matches.isEmpty ? "所选书籍未加入可移出的分组" : "仅移出所选书籍，保留书籍和分组")
    }

    @ViewBuilder
    private func selectionControls(_ books: [ReaderBook], allSelected: Bool, pdfs: [ReaderBook]) -> some View {
        HStack(spacing: 8) {
            Button(allSelected ? "Deselect All" : "Select All") {
                selectionRange = nil
                selectedBooks = allSelected ? [] : Set(books.map(\.id))
            }
            .disabled(books.isEmpty)
            Text("\(selectedBooks.count) / \(books.count)").monospacedDigit().foregroundStyle(.secondary)
        }
        if filter != .deleted {
            batchOrganizationMenus(books)
            Button {
                runPDFScript(on: pdfs)
            } label: {
                HStack(spacing: 4) {
                    Text("Run PDF Script…")
                    Text("(\(pdfs.count))").monospacedDigit()
                }
            }
            .disabled(pdfs.isEmpty || snapshotLibrary == nil || snapshotRevision != cloud.libraryRevision)
        }
        Group {
            let ids = selectedBooks
            if filter == .deleted {
                Button("Restore", systemImage: "arrow.uturn.backward") {
                    restoreBooks(books.filter { ids.contains($0.id) })
                }
                Button("Delete Permanently", systemImage: "trash", role: .destructive) {
                    askToDelete(visibleBooks.filter { ids.contains($0.id) })
                }
            } else {
                if supportsPDFComparison, ids.count == 2, pdfs.count == 2 {
                    Button("Read Side by Side", systemImage: "rectangle.split.2x1") {
                        if usesReadingWindows {
                            route(.comparison(pdfs[0], pdfs[1]), for: pdfs[0])
                        } else {
                            openComparison(pdfs[0], with: pdfs[1])
                        }
                    }
                }
                if pdfs.count >= 2, pdfs.count == ids.count {
                    Button("Merge PDFs", systemImage: "doc.on.doc") {
                        pdfMergeRequest = ReaderPDFMergeRequest(books: pdfs)
                    }
                    .disabled(pdfMergeTask != nil || exportingMergedPDF)
                }
                if !collections.isEmpty {
                    Menu("Add to Collection") {
                        ForEach(collections) { collection in
                            Button(collection.name) {
                                let order = visibleList.ids.filter(ids.contains)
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
                Button("Delete", role: .destructive) {
                    askToTrash(visibleBooks.filter { ids.contains($0.id) })
                }
            }
        }.disabled(selectedBooks.isEmpty)
    }

    private func runPDFScript(on books: [ReaderBook]) {
        guard let library = snapshotLibrary, let account = snapshotRevision, account == cloud.libraryRevision else { return }
        pdfScriptRequest = ReaderPDFScriptRequest(books: books, library: library, account: account)
    }

    private func beginPDFMerge() {
        let scopes = orderedPDFsToMerge.map(\.generation)
        orderedPDFsToMerge.removeAll()
        guard scopes.count >= 2, pdfMergeTask == nil, let library = snapshotLibrary,
              let account = snapshotRevision, account == cloud.libraryRevision else { return }
        let cloud = cloud
        pdfMergeTask = Task {
            defer { pdfMergeTask = nil }
            do {
                let bytes = try await library.mergePDFs(scopes) { request in
                    switch request {
                    case .original(let book): _ = try await cloud.file(for: book, library: library, account: account)
                    case .pdf(let revision): _ = try await cloud.file(for: revision, library: library, account: account)
                    case .epub: throw ReaderFailure.unsupportedPDFEdit
                    }
                }
                guard !Task.isCancelled, cloud.libraryRevision == account else { return }
                mergedPDF = ReaderPDFExport(data: bytes)
                exportingMergedPDF = true
            } catch is CancellationError {
            } catch {
                if !Task.isCancelled, cloud.libraryRevision == account { self.error = error.localizedDescription }
            }
        }
    }

    private var booksView: some View {
        let list = visibleList
        return ScrollViewReader { proxy in
            bookShelf(list.books)
                .safeAreaInset(edge: .top, spacing: 0) {
                    VStack(spacing: 0) {
                        if filter == .deleted {
                            let trash = snapshot.books.filter { $0.removedAt != nil }
                            HStack {
                                Text("废纸篓共 \(trash.count) 本").foregroundStyle(.secondary)
                                Spacer()
                                Button("全部恢复") { restoreBooks(trash) }
                                    .help("恢复废纸篓中的所有书籍，包括被筛选隐藏的书籍")
                                Button("清空废纸篓…", role: .destructive) {
                                    askToDelete(trash, emptyTrash: true)
                                }
                            }
                            .buttonStyle(.bordered)
                            .disabled(trash.isEmpty || snapshotLibrary == nil || snapshotRevision != cloud.libraryRevision)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 8)
                            .background(.bar)
                        }
                        if selectingBooks { selectionBar(list.books) }
                    }
                }
                .onChange(of: list.ids) { _, ids in
                    // Wait for the new shelf order. A nil anchor scrolls only as far as needed.
                    guard let target = revealAfterTrash else { return }
                    revealAfterTrash = nil
                    guard ids.contains(target), inspectedBookID == target,
                          selectingBooks ? selectedBooks.contains(target) : showsLibraryInspector else { return }
                    proxy.scrollTo(target)
                }
        }
    }

    @ViewBuilder
    private func bookShelf(_ books: [ReaderBook]) -> some View {
        if books.isEmpty {
            ContentUnavailableView {
                Label(query.isEmpty && formatFilter.isEmpty && !downloadedOnly ? "No Books" : "No Matching Books",
                      systemImage: "books.vertical")
            } actions: {
                if !formatFilter.isEmpty || downloadedOnly {
                    Button("Clear Filters") { formatFilter = ""; downloadedOnly = false }
                } else if query.isEmpty && filter == .all {
                    Button("Import Books", action: importBooksCommand)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if thumbnails {
            ReaderShelfGrid {
                ForEach(books) { book in
                    reorderable(book) { shelfCard(book) }.id(book.id)
                }
            }
        } else if let collectionID = activeCollection {
            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(books) { book in
                        HStack(spacing: 8) {
                            libraryRow(book)
                            if !selectingBooks {
                                Image(systemName: "line.3.horizontal")
                                    .foregroundStyle(.secondary)
                                    .frame(width: 44, height: 44)
                                    .contentShape(.rect)
                                    .accessibilityLabel("Reorder \(book.title)")
                                    .draggable(ReaderCollectionDrag(collectionID: collectionID, bookID: book.id))
                            }
                        }
                        .frame(minHeight: 44)
                        .contentShape(.rect)
                        .collectionDropTarget(for: book.id) { handleLibraryDrop($0, onto: book.id) }
                        .id(book.id)
                        Divider()
                    }
                }
                .padding(.horizontal, 16)
            }
        } else {
            List(books, rowContent: libraryRow)
        }
    }

    private func shelfCard(_ book: ReaderBook) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            Button { choose(book) } label: {
                ReaderShelfCover(book: book, library: snapshotLibrary, available: snapshot.localBooks.contains(book.id))
                    .equatable()
                    .overlay(alignment: .topTrailing) {
                        if selectingBooks { selectionIcon(book).padding(8) }
                    }
                    .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(book.title)
            .accessibilityAddTraits(isBookSelected(book) ? .isSelected : [])
            #if os(iOS)
            // Keep the cover's context menu away from the compact more button.
            .contextMenu { bookMenu(book) }
            #endif

            HStack(spacing: 5) {
                if let progress = book.location?.progression, progress.isFinite {
                    Text(min(1, max(0, progress)), format: .percent.precision(.fractionLength(0)))
                        .monospacedDigit()
                }
                downloadIndicator(book)
                Spacer(minLength: 0)
                Menu {
                    bookMenu(book, compact: true)
                } label: {
                    let label = Label("Book Actions", systemImage: "ellipsis")
                    #if os(iOS)
                    if UIDevice.current.userInterfaceIdiom == .pad {
                        label
                            .font(.body)
                            .frame(width: 44, height: 44)
                            .contentShape(.interaction, Rectangle())
                    } else {
                        label
                    }
                    #else
                    label
                    #endif
                }
                .labelStyle(.iconOnly)
                .menuIndicator(.hidden)
                .buttonStyle(.borderless)
            }
            .font(.caption)
            .foregroundStyle(.secondary)
        }
        .padding(5)
        .background(isBookSelected(book) ? Color.accentColor.opacity(0.13) : Color.clear, in: .rect(cornerRadius: 8))
        #if os(macOS)
        .contextMenu { bookMenu(book) }
        #endif
    }

    private func libraryRow(_ book: ReaderBook) -> some View {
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
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .listRowBackground(isBookSelected(book) ? Color.accentColor.opacity(0.13) : Color.clear)
        .accessibilityAddTraits(isBookSelected(book) ? .isSelected : [])
        .contextMenu {
            #if os(iOS)
            bookMenu(book, compact: UIDevice.current.userInterfaceIdiom == .pad)
            #else
            bookMenu(book)
            #endif
        }
    }

    @ViewBuilder
    private func reorderable<Content: View>(_ book: ReaderBook, @ViewBuilder content: () -> Content) -> some View {
        if !selectingBooks, let collectionID = activeCollection {
            content()
                .draggable(ReaderCollectionDrag(collectionID: collectionID, bookID: book.id))
                .collectionDropTarget(for: book.id) { handleLibraryDrop($0, onto: book.id) }
        } else {
            content()
        }
    }

    private func handleLibraryDrop(_ items: [ReaderLibraryDrop], onto bookID: String?) -> Bool {
        guard case .member(let item) = items.first else {
            return importDroppedFiles(items.compactMap {
                if case .file(let url) = $0 { return url }
                return nil
            })
        }
        guard let collectionID = activeCollection, item.collectionID == collectionID,
              let bookID, !selectingBooks,
              let placement = ReaderCollectionOrder.Placement(dragging: item.bookID, onto: bookID,
                                                               displayed: visibleList.ids) else { return false }
        sort = .manual
        perform { try await ReaderLibrary.shared.moveBook(item.bookID, to: placement, in: collectionID) }
        return true
    }

    @ViewBuilder
    private func cover(for book: ReaderBook) -> some View {
        ReaderShelfCover(book: book, library: snapshotLibrary, compact: true, available: snapshot.localBooks.contains(book.id))
            .equatable()
    }

    private func inspectorProgress(_ book: ReaderBook) -> some View {
        let progress: Double
        switch book.status {
        case .unread, .wantToRead:
            progress = 0
        case .reading:
            let value = book.location?.progression ?? 0
            progress = value.isFinite ? min(1, max(0, value)) : 0
        case .finished:
            progress = 1
        }
        let percent: FloatingPointFormatStyle<Double>.Percent = .percent.precision(.fractionLength(0))
        return HStack(spacing: 8) {
            ProgressView(value: progress)
                .progressViewStyle(.linear)
                .frame(maxWidth: .infinity)
                .accessibilityLabel("Reading progress")
            Text(1.0, format: percent)
                .hidden()
                .overlay(alignment: .trailing) { Text(progress, format: percent) }
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
        }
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
    private func inspectorFileWarning(_ book: ReaderBook) -> some View {
        if book.removedAt == nil, !isDownloading(book), let state = fileStates[book.generation] {
            switch state {
            case .missing, .changed, .permission, .offline, .ambiguous:
                Image(systemName: "folder.badge.questionmark")
                    .foregroundStyle(.orange)
                    .accessibilityLabel(Text(verbatim: state.displayName))
                    .help(Text(verbatim: state.displayName))
            case .verified, .pending, .download:
                EmptyView()
            }
        }
    }

    @ViewBuilder
    private func downloadIndicator(_ book: ReaderBook) -> some View {
        if book.removedAt == nil {
            if isDownloading(book) {
                ProgressView().controlSize(.small).accessibilityLabel("Downloading")
            } else if let state = fileStates[book.generation], state != .verified {
                Image(systemName: "folder.badge.questionmark").foregroundStyle(.orange)
                    .accessibilityLabel(Text(state.rawValue)).help(Text(state.rawValue))
            } else if snapshot.linkedOriginals.contains(book.id) {
                Image(systemName: "folder").foregroundStyle(.secondary).accessibilityLabel("Linked Book Folder")
            } else if cloud.enabled && snapshot.localBooks.contains(book.id) && !snapshot.cloudBooks.contains(book.id) {
                Image(systemName: "icloud.and.arrow.up")
                    .foregroundStyle(.secondary).accessibilityLabel("Waiting to Upload")
            } else if snapshot.localBooks.contains(book.id) {
                Image(systemName: "checkmark.circle")
                    .foregroundStyle(.secondary).accessibilityLabel("Available Offline")
            } else if snapshot.cloudBooks.contains(book.id) {
                Image(systemName: "icloud.and.arrow.down")
                    .foregroundStyle(.secondary).accessibilityLabel("Available in iCloud")
            } else if book.originalFileUploaded == false {
                Image(systemName: "folder.badge.questionmark")
                    .foregroundStyle(.orange).accessibilityLabel("找不到原件")
            }
        }
    }

    private func isDownloading(_ book: ReaderBook) -> Bool {
        cloud.downloading.contains(book.id) || ((book.pdfRevisionID ?? book.epubRevisionID).map(cloud.downloadingRevisions.contains) ?? false)
    }

    @ViewBuilder
    private func bookMenu(_ book: ReaderBook, compact: Bool = false) -> some View {
        if book.removedAt == nil {
            Button("Open", systemImage: "book") { open(book) }
        }
        if !compact {
            Button("Show Book Details", systemImage: "info.circle") { inspect(book, section: .details) }
        }
        if !compact || book.removedAt == nil {
            Button("Ask AI", systemImage: "sparkles") { inspect(book, section: .ai) }
        }
        if compact && book.removedAt == nil {
            Divider()
            deleteBookButton(book)
        } else {
            bookActions(book, inline: false)
        }
    }

    private func mark(_ book: ReaderBook, as status: ReaderStatus) {
        guard book.status != status else { return }
        perform {
            try await ReaderLibrary.shared.setStatus(status, for: book.id, expectedGeneration: book.generation.number)
        }
    }

    private func readingStatusRow(_ book: ReaderBook) -> some View {
        ViewThatFits(in: .horizontal) {
            #if os(macOS)
            Picker("Mark As", selection: Binding(get: { book.status }, set: { mark(book, as: $0) })) {
                ForEach(ReaderStatus.allCases) { status in
                    Text(status.name).tag(status)
                }
            }
            .labelsHidden()
            .pickerStyle(.radioGroup)
            .horizontalRadioGroupLayout()
            .controlSize(.small)
            .fixedSize()
            #endif
            HStack(spacing: 4) {
                ForEach(ReaderStatus.allCases) { status in
                    let selected = book.status == status
                    Button {
                        mark(book, as: status)
                    } label: {
                        VStack(spacing: 4) {
                            Image(systemName: selected ? "circle.inset.filled" : "circle")
                            Text(status.name).font(.caption).multilineTextAlignment(.center)
                        }
                        .frame(maxWidth: .infinity, minHeight: 44)
                        .contentShape(Rectangle())
                    }
                    .accessibilityLabel(status.name)
                    .accessibilityAddTraits(selected ? .isSelected : [])
                }
            }
            .fixedSize(horizontal: false, vertical: true)
        }
    }

    @ViewBuilder
    private func bookActions(_ book: ReaderBook, inline: Bool) -> some View {
        if book.removedAt != nil {
            Button("Restore", systemImage: "arrow.uturn.backward") {
                perform { try await ReaderLibrary.shared.setRemoved(false, for: book.id) }
            }
            Button("Delete Permanently", systemImage: "trash", role: .destructive) { askToDelete([book]) }
        } else {
            if !inline {
                Button("阅读记录", systemImage: "book.pages") {
                    recordTab = .journal
                    inspect(book, section: .details)
                }
                Button("PARA 分组", systemImage: "square.grid.2x2") {
                    recordTab = .groups
                    inspect(book, section: .details)
                }
                if book.format == .azw3 {
                    Button("Reading Editions", systemImage: "books.vertical") {
                        recordTab = .editions
                        inspect(book, section: .details)
                    }
                }
                Button("核验与定位文件", systemImage: "folder.badge.questionmark") { inspect(book, section: .details) }
                if book.format == .pdf {
                    Button("Run PDF Script…", systemImage: "curlybraces") {
                        recordTab = .script
                        inspect(book, section: .details)
                    }
                }
            }
            if cloud.enabled {
                if snapshot.cloudBooks.contains(book.id), !snapshot.localBooks.contains(book.id), !snapshot.linkedOriginals.contains(book.id),
                   let library = snapshotLibrary, let account = snapshotRevision {
                    Button("Download for Offline Reading", systemImage: "arrow.down.circle") {
                        perform(sync: false) { try await cloud.downloadForOfflineReading(book, library: library, account: account) }
                    }.disabled(isDownloading(book))
                }
                if snapshot.booksWithRemovableFiles.contains(book.id), snapshot.cloudBooks.contains(book.id),
                   let library = snapshotLibrary, let revision = snapshotRevision {
                    Button("Remove Download", systemImage: "icloud.slash") {
                        perform(sync: false) {
                            guard revision == cloud.libraryRevision else { throw ReaderFailure.cloudAccountChanged }
                            try await library.removeDownloadedFile(book)
                        }
                    }.disabled(isDownloading(book))
                }
            }
            if !inline {
                Button("Edit Book Details", systemImage: "pencil") { editMetadata(book) }
            }
            if inline {
                Divider()
                readingStatusRow(book)
            } else {
                Menu("Mark As") {
                    ForEach(ReaderStatus.allCases) { status in
                        Button(status.name) { mark(book, as: status) }
                    }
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
                    perform { try await ReaderLibrary.shared.moveBook(book.id, to: .end, in: activeCollection) }
                }
            }
            if inline {
                Divider()
                fileAvailability(book, inline: true)
                    .id(book.generation)
                    .id(book.pdfRevisionID ?? book.epubRevisionID)
                    .id(cloud.libraryRevision)
                let active = recordTab.available(for: book.format)
                if active == .editions, let library = snapshotLibrary, let account = snapshotRevision,
                   account == cloud.libraryRevision {
                    ReaderEditionsView(book: book, library: library) {
                        guard account == cloud.libraryRevision else { return }
                        editionSwitch = (book.id, UUID())
                        perform {}
                    }
                    .id(book.generation)
                    .id(book.epubRevisionID)
                    .id(account)
                }
                ReaderJournalView(book: book, account: cloud.libraryRevision, visible: active == .journal,
                                  openNote: openSavedNote, read: { open(book) },
                                  compare: { recordTab = .groups })
                    .id(book.generation)
                    .id(cloud.libraryRevision)
                if active == .groups {
                    ReaderPARAView(request: .init(member: .book(book.generation)), account: cloud.libraryRevision,
                                   inlineAssignment: true, open: openMember)
                        .id(book.generation)
                        .id(cloud.libraryRevision)
                }
                if book.format == .pdf, let library = snapshotLibrary, let account = snapshotRevision,
                   account == cloud.libraryRevision {
                    ReaderPDFScriptView(request: .init(books: [book], library: library, account: account),
                                        inlineVisible: active == .script)
                        .id(book.generation)
                        .id(book.pdfRevisionID)
                        .id(account)
                }
            } else {
                deleteBookButton(book)
            }
        }
    }

    private func deleteBookButton(_ book: ReaderBook) -> some View {
        Button("Delete", systemImage: "trash", role: .destructive) {
            askToTrash([book])
        }
    }

    private func shelf(_ title: LocalizedStringKey, icon: String, tag: Shelf) -> some View {
        shelf(tag) { Label(title, systemImage: icon) }
    }

    @ViewBuilder
    private func shelf<LabelContent: View>(_ tag: Shelf, @ViewBuilder label: @escaping () -> LabelContent) -> some View {
        if usesSeparateReadingPage {
            ReaderWorkspaceSidebarRow(selected: filter == tag, action: { showShelf(tag) }, label: label)
        } else {
            NavigationLink(value: tag, label: label)
        }
    }

    private func showPARA(_ member: ReaderPARA.Member?) {
        if isReadingWindow {
            ReaderLibraryPresentation.shared.enqueue(.para(member, account: cloud.libraryRevision))
            revealLibrary()
            return
        }
        let origin = filter
        showShelf(.para)
        paraOrigin = origin
        paraRequest = .init(member: member)
    }

    @ViewBuilder
    private func paraLabel(_ category: ReaderPARA.Category?) -> some View {
        switch category {
        case .project: Label("项目", systemImage: "folder")
        case .area: Label("领域", systemImage: "square.grid.2x2")
        case .resource: Label("资源", systemImage: "books.vertical")
        case nil: Label("归档", systemImage: "archivebox")
        }
    }

    private func selectGroup(_ id: UUID?) {
        paraRequest.groupID = id
        paraRequest.startsNew = false
        guard id != nil else { return }
        switch paraRequest.category {
        case .project: projectsExpanded = true
        case .area: areasExpanded = true
        case .resource: resourcesExpanded = true
        case nil: archivesExpanded = true
        }
    }

    private func paraShelf(_ category: ReaderPARA.Category?, expanded: Binding<Bool>) -> some View {
        let active = filter == .para && paraRequest.member == nil && paraRequest.category == category
        return DisclosureGroup(isExpanded: expanded) {
            ForEach(organization.groups[category] ?? []) { group in
                ReaderWorkspaceSidebarRow(selected: active && paraRequest.groupID == group.id, action: {
                    showShelf(.para)
                    paraRequest = .init(member: nil, category: category, groupID: group.id)
                }) {
                    Label { Text(verbatim: group.name).lineLimit(1) } icon: { Image(systemName: "folder") }
                }
            }
        } label: {
            ReaderWorkspaceSidebarRow(selected: active && (paraRequest.groupID == nil || !expanded.wrappedValue), action: {
                withAnimation { expanded.wrappedValue.toggle() }
                showShelf(.para)
                paraRequest = .init(member: nil, category: category)
            }) { paraLabel(category) }
        }
    }

    private func finishAssignment() {
        if case .knowledge(let id) = paraRequest.member {
            openKnowledge(id)
        } else {
            showShelf(paraOrigin ?? .all)
        }
    }

    private func openKnowledge(_ id: UUID?) {
        knowledgeRouteID = UUID()
        creatingKnowledge = false
        knowledgeID = id
        showShelf(.knowledge)
    }

    private func beginGroupCreation(_ category: ReaderPARA.Category?) {
        showShelf(.para)
        paraRequest = .init(member: nil, category: category, startsNew: true)
    }

    private func openMember(_ destination: ReaderPARA.Destination) {
        switch destination {
        case .book(let book): open(book)
        case .note(let id): openSavedNote(id)
        case .knowledge(let base): openKnowledge(base.id)
        }
    }

    private func showShelf(_ shelf: Shelf) {
        if shelf == .knowledge { knowledgeExpanded = true }
        if shelf == .para { paraExpanded = true }
        if shelf == .para, paraRequest.member != nil {
            paraRequest = .init(member: nil)
            paraOrigin = nil
        }
        if filter == .notes && shelf != .notes {
            noteDrafts.rememberOpenNote()
            if case .note = selection { readingTabs.select(.library) }
        }
        filter = shelf
        libraryCompactColumn = .detail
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
        case .all, nil: String(appLocalized: "All Books")
        case .reading: String(appLocalized: "Continue Reading")
        case .ebooks: String(appLocalized: "Ebooks")
        case .pdf: String(appLocalized: "PDFs")
        case .wantToRead: String(appLocalized: "Want to Read")
        case .finished: String(appLocalized: "Finished")
        case .downloaded: String(appLocalized: "Downloaded")
        case .deleted: String(appLocalized: "Trash")
        case .notes: String(appLocalized: "Notes")
        case .myFiles: String(appLocalized: "My Files")
        case .bookFolder(nil): String(appLocalized: "主目录")
        case .bookFolder(""): String(appLocalized: "本机书库")
        case .bookFolder(let id):
            if let iCloudDriveBooks, id == iCloudDriveBooks.id { iCloudDriveBooks.displayName }
            else { String(appLocalized: "书籍目录") }
        case .syncFolder(.books): String(appLocalized: "Synomancer In Cloud")
        case .syncFolder(.inbox): String(appLocalized: "收件箱")
        case .syncFolder: String(appLocalized: "同步目录")
        case .knowledge: String(appLocalized: "知识库")
        case .para: String(appLocalized: "PARA 分组")
        case .collection(let id):
            collections.first { $0.id == id }?.name ?? String(appLocalized: "Collection")
        }
    }

    private var visibleList: ReaderBookList.Result {
        bookList.visible(in: snapshot, filter: filter, sort: sort, query: query,
                         formatFilter: formatFilter, downloadedOnly: downloadedOnly)
    }

    private var visibleBooks: [ReaderBook] { visibleList.books }

    private func beginCollectionCreation() {
        libraryExpanded = true
        collectionsExpanded = true
        creatingCollection = true
    }

    private func createCollection(_ name: String) async throws {
        let revision = cloud.libraryRevision
        let library = try await ReaderLibrary.shared.currentLibrary()
        guard revision == cloud.libraryRevision else { throw ReaderFailure.cloudAccountChanged }
        let collection = try await library.addCollection(name: name)
        guard revision == cloud.libraryRevision else { return }
        creatingCollection = false
        filter = .collection(collection.id)
        perform {}
    }

    private func editCollection(_ collection: ReaderCollection) {
        collectionToRename = collection
        collectionName = collection.name
        editingCollection = true
    }

    private func open(_ book: ReaderBook) {
        openingLinked?.cancel()
        guard snapshot.linkedOriginals.contains(book.id) || book.originalFileUploaded == false,
              let library = snapshotLibrary, let account = snapshotRevision, account == cloud.libraryRevision else {
            showVerifiedBook(book)
            return
        }
        openingLinked = Task {
            do {
                let updated = try await library.hasExternalUpdate(book)
                guard !Task.isCancelled, account == cloud.libraryRevision else { return }
                if updated { checkingFiles = book }
                else { showVerifiedBook(book) }
            } catch is CancellationError {
            } catch {
                if !Task.isCancelled && account == cloud.libraryRevision { self.error = error.localizedDescription }
            }
        }
    }

    private func showVerifiedBook(_ book: ReaderBook) {
        if usesReadingWindows {
            route(.book(book), for: book)
        } else {
            readingTabs.open(book)
        }
    }

    private func route(_ request: ReaderLibraryPresentation.ReadingRequest, for book: ReaderBook) {
        ReaderLibraryPresentation.route(request, for: book, account: cloud.libraryRevision, using: openWindow)
    }

    private func revalidateActiveCitation(in books: [ReaderBook]) {
        guard let request = noteCitationRequest, let scope = request.reference.source.bookScope,
              selection == .book(scope.bookID) else { return }
        guard let book = books.first(where: { $0.id == scope.bookID && $0.removedAt == nil }) else {
            request.finish(false)
            return
        }
        let revision = book.format == .pdf ? book.pdfRevisionID : book.epubRevisionID
        if !request.matches(book.generation, revision: revision) { request.finish(false) }
    }

    private func openSourceCitation(_ reference: ReaderSourceCitation) async throws {
        guard reference.target.belongs(to: reference.source) else { throw ReaderAINoteCitationError.passageUnavailable }
        if case .note = reference.source {
            try await openNotePassage(reference.target)
            return
        }
        guard let snapshotLibrary, let account = snapshotRevision, account == cloud.libraryRevision else {
            throw ReaderAINoteCitationError.sourceUnavailable
        }
        let sourceTab = selection
        let prepared = try await snapshotLibrary.prepareCitedBookEdition(for: reference, refreshCatalog: { [cloud] in
            try await cloud.refreshCitationCatalog(account: account)
        }) { [cloud] request in
            try await cloud.download(request, library: snapshotLibrary, account: account)
        }
        try Task.checkCancellation()
        guard account == cloud.libraryRevision else { throw ReaderFailure.cloudAccountChanged }
        guard selection == sourceTab, selection.showsWorkspace, filter == .notes else { throw CancellationError() }
        let edition = prepared.edition
        let presentation = ReaderCitedEditionPresentation(prepared: prepared, reference: reference,
                                                          library: snapshotLibrary, account: account)
        let legacyCitation = if case .web = reference.target.anchor { true } else { false }
        if !edition.isCurrent || legacyCitation {
            citedEdition = presentation
            return
        }
        let resolved = ReaderSourceCitation(source: edition.source, target: reference.target)
        if usesReadingWindows {
            route(.citation(presentation, resolved), for: edition.book)
        } else {
            showCitation(presentation, resolved: resolved, fallbackTab: sourceTab)
        }
    }

    private func showCitation(_ presentation: ReaderCitedEditionPresentation, resolved: ReaderSourceCitation,
                              fallbackTab: ReaderTabs.Selection) {
        let edition = presentation.prepared.edition
        let account = cloud.libraryRevision
        let id = UUID()
        let wasOpen = readingTabs.books.contains { $0.id == edition.book.id }
        noteCitationRequest = ReaderAINoteCitationRequest(id: id, reference: resolved) { opened in
            guard noteCitationRequest?.id == id, account == cloud.libraryRevision else { return }
            noteCitationRequest = nil
            if !opened, selection == .book(edition.book.id) {
                if !isReadingWindow {
                    readingTabs.select(fallbackTab)
                    if !wasOpen { closeReaderTab(.book(edition.book.id)) }
                }
                citedEdition = presentation
            }
        }
        readingTabs.open(edition.book)
    }

    private func openNotePassage(_ target: ReaderAICitationTarget) async throws {
        guard let snapshotLibrary, let account = snapshotRevision, account == cloud.libraryRevision else {
            throw ReaderFailure.cloudAccountChanged
        }
        let sourceTab = selection
        let passage = try await snapshotLibrary.prepareCitedNote(for: target) { [cloud] in
            try await cloud.refreshCitationCatalog(account: account)
        }
        try Task.checkCancellation()
        guard account == cloud.libraryRevision else { throw ReaderFailure.cloudAccountChanged }
        guard selection == sourceTab, selection.showsWorkspace, filter == .notes else { throw CancellationError() }
        citedNote = passage
    }

    private func askToTrash(_ books: [ReaderBook]) {
        let active = books.filter { $0.removedAt == nil }
        guard !active.isEmpty, let snapshotLibrary, let account = snapshotRevision,
              account == cloud.libraryRevision else { return }
        pendingTrash = BookDeletionRequest(books: active, libraryRevision: account, library: snapshotLibrary)
    }

    private func confirmTrash(_ request: BookDeletionRequest) {
        pendingTrash = nil
        let shelf = filter
        let list = visibleList
        let inspected = inspectedBookID
        let selected = selectedBooks
        perform {
            guard request.libraryRevision == cloud.libraryRevision else { throw ReaderFailure.cloudAccountChanged }
            let removed = try await request.library.moveToTrash(Set(request.books.map(\.generation)))
            guard !removed.isEmpty, request.libraryRevision == cloud.libraryRevision,
                  filter == shelf, inspectedBookID == inspected, selectedBooks == selected else { return }
            let next = list.neighbor(afterRemoving: removed)
            inspectedBookID = next
            revealAfterTrash = next
            if selectingBooks && !selected.isDisjoint(with: removed) {
                selectionRange = nil
                selectedBooks.subtract(removed)
                if selectedBooks.isEmpty, let next { selectedBooks.insert(next) }
            }
        }
    }

    private func restoreBooks(_ books: [ReaderBook]) {
        guard let library = snapshotLibrary, let account = snapshotRevision, account == cloud.libraryRevision else { return }
        let generations = Set(books.filter { $0.removedAt != nil }.map(\.generation))
        guard !generations.isEmpty else { return }
        perform {
            guard account == cloud.libraryRevision else { throw ReaderFailure.cloudAccountChanged }
            try await library.restoreFromTrash(generations)
        }
    }

    private func askToDelete(_ books: [ReaderBook], emptyTrash: Bool = false) {
        let deleted = books.filter { $0.removedAt != nil }
        guard !deleted.isEmpty, let snapshotLibrary, snapshotRevision == cloud.libraryRevision else { return }
        pendingDeletion = BookDeletionRequest(emptyTrash: emptyTrash, books: deleted,
                                              libraryRevision: cloud.libraryRevision, library: snapshotLibrary)
    }

    private func permanentDeletionMessage(_ request: BookDeletionRequest) -> String {
        let message: String
        if request.emptyTrash {
            message = "将永久删除书库废纸篓中的全部 \(request.books.count) 本书，包括未选中和被筛选隐藏的书籍。此操作无法撤销。未同步的笔记可在“恢复的笔记”中找到。"
        } else if request.books.count == 1, let book = request.books.first {
            message = String(appLocalized: "“\(book.title)” will be removed from your library. You can find unsent notes in Recovered Notes.")
        } else {
            message = String(appLocalized: "\(request.books.count) books will be removed from your library. You can find unsent notes in Recovered Notes.")
        }
        var paragraphs = [message]
        if request.books.contains(where: { snapshot.linkedOriginals.contains($0.id) }) {
            paragraphs.append(String(appLocalized: "For books in the main folder, verified originals and revision files move to the system Trash. Files shared with another book are kept."))
        }
        if cloud.enabled, request.books.contains(where: { $0.generation.number == 0 }) {
            paragraphs.append(String(appLocalized: "Shared files from older versions may remain in iCloud."))
        }
        return paragraphs.joined(separator: "\n\n")
    }

    private func permanentlyDelete(_ request: BookDeletionRequest) {
        pendingDeletion = nil
        perform {
            guard request.libraryRevision == cloud.libraryRevision else { throw ReaderFailure.cloudAccountChanged }
            // Publish the catalog closure before snapshot refresh drains the file queue.
            try await request.library.closeDeletedBooks(Set(request.books.map(\.generation)))
        }
    }

    private func choose(_ book: ReaderBook) {
        if selectingBooks {
            #if os(macOS)
            if NSEvent.modifierFlags.contains(.shift), let selectionRange,
               let range = selectionRange.extending(to: book.id, in: visibleList.ids) {
                selectedBooks = range
                return
            }
            #endif
            if selectedBooks.contains(book.id) { selectedBooks.remove(book.id) }
            else { selectedBooks.insert(book.id) }
            selectionRange = ReaderSelectionRange(anchor: book.id, baseline: selectedBooks)
        } else {
            let opensBook = book.removedAt == nil && (!showsLibraryInspector || inspectedBookID == book.id)
            inspectedBookID = book.id
            if opensBook { open(book) }
            else { showsLibraryInspector = true }
        }
    }

    private func inspect(_ book: ReaderBook, section: ReaderInspectorSection) {
        inspectedBookID = book.id
        inspectorSection = section
        showsLibraryInspector = true
    }

    private func isBookSelected(_ book: ReaderBook) -> Bool {
        selectingBooks ? selectedBooks.contains(book.id) : showsLibraryInspector && inspectedBookID == book.id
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
                if sync {
                    // The sender also receives this notification.
                    NotificationCenter.default.post(name: .readerLibraryChanged, object: nil)
                    cloud.requestSync()
                } else {
                    scheduleShelfRefresh()
                }
            } catch { self.error = error.localizedDescription }
        }
    }

    private static func monitoredBooks(in value: ReaderLibrarySnapshot) -> [ReaderBook] {
        value.books.filter {
            $0.removedAt == nil && (value.linkedOriginals.contains($0.id) ||
                ($0.originalFileUploaded == false && !value.localOriginals.contains($0.id)))
        }
    }

    // A database snapshot knows about managed files only. Keep the last observed
    // availability of external files across metadata-only refreshes. The active
    // monitor continues to verify them, including when the original is replaced.
    private func reuseFileMonitor(for latest: inout ReaderLibrarySnapshot) -> Bool {
        let old = Self.monitoredBooks(in: snapshot)
        let new = Self.monitoredBooks(in: latest)
        guard old.count == new.count, snapshot.linkedOriginals == latest.linkedOriginals else { return false }
        var local = latest.localBooks
        for book in new {
            guard let previous = snapshot.book(id: book.id), previous.removedAt == nil,
                  previous.generation == book.generation,
                  previous.pdfRevisionID == book.pdfRevisionID,
                  previous.preferredEditionID == book.preferredEditionID,
                  previous.originalFileUploaded == book.originalFileUploaded,
                  snapshot.localOriginals.contains(book.id) == latest.localOriginals.contains(book.id)
            else { return false }
            if let state = fileStates[book.generation] {
                if state == .verified { local.insert(book.id) }
                else { local.remove(book.id) }
            }
        }
        if local != latest.localBooks { latest.localBooks = local }
        return true
    }

    private func monitorLinkedBooks() async {
        guard let library = snapshotLibrary, snapshotRevision == cloud.libraryRevision else { return }
        let session = monitorSession
        let account = cloud.libraryRevision
        let linked = Self.monitoredBooks(in: snapshot)
        let scopes = Set(linked.map(\.generation))
        if fileStates.keys.contains(where: { !scopes.contains($0) }) {
            fileStates = fileStates.filter { scopes.contains($0.key) }
        }
        _ = try? await library.recoverPublications()
        let accesses = (try? await library.watchedFolders()) ?? []
        guard !Task.isCancelled else { return }
        let (events, signal) = AsyncStream<Bool>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let observers = accesses.map { access in
            ReaderBookFolder.Presenter(access.url) { signal.yield(true) }
        }
        for observer in observers { NSFileCoordinator.addFilePresenter(observer) }
        let timer = Task {
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(3)) } catch { return }
                signal.yield(false)
            }
        }
        defer {
            timer.cancel()
            signal.finish()
            for observer in observers { NSFileCoordinator.removeFilePresenter(observer) }
            withExtendedLifetime(accesses) {}
        }
        var checked = Set<ReaderBookGeneration>()
        var tick = 0
        signal.yield(false)
        for await changed in events {
            guard !Task.isCancelled, session == monitorSession, account == cloud.libraryRevision else { return }
            if changed {
                do { try await Task.sleep(for: .milliseconds(300)) } catch { return }
                NotificationCenter.default.post(name: ReaderBookFolder.changed, object: nil)
            }
            tick += 1
            if changed || tick.isMultiple(of: 10),
               let current = try? await library.watchedFolders(),
               Set(current.map(\.url)) != Set(accesses.map(\.url)) {
                guard !Task.isCancelled, session == monitorSession, account == cloud.libraryRevision else { return }
                monitorSession = UUID()
                return
            }
            let open = Set(readingTabs.books.flatMap { [$0.primaryPDFID, $0.comparisonID].compactMap { $0 } })
            let ordered = linked.filter { open.contains($0.id) } + linked.filter { !open.contains($0.id) }
            // Publishing a Set mutation, even a no-op insert, invalidates the entire
            // availability revision and the focused scene's command tree.
            var pending: [ReaderBookGeneration: ReaderBookFolder.Availability.State] = [:]
            var lastPublication = ContinuousClock.now
            func publishAvailability() {
                guard !pending.isEmpty else { return }
                var states = fileStates
                var local = snapshot.localBooks
                for (scope, state) in pending {
                    states[scope] = state
                    if state == .verified { local.insert(scope.bookID) }
                    else { local.remove(scope.bookID) }
                }
                if states != fileStates { fileStates = states }
                if local != snapshot.localBooks { snapshot.localBooks = local }
                pending.removeAll(keepingCapacity: true)
                lastPublication = .now
            }
            for book in ordered {
                guard !Task.isCancelled, session == monitorSession, account == cloud.libraryRevision else { return }
                let scope = book.generation
                let previous = fileStates[scope]
                let initial = checked.insert(scope).inserted
                let relocate = initial || previous == .verified || changed || tick.isMultiple(of: 10)
                let state: ReaderBookFolder.Availability.State
                do { state = try await library.monitoredFileState(book, relocate: relocate) }
                catch is CancellationError { return }
                catch ReaderFailure.pdfRevisionChanged { continue }
                catch { state = .offline }
                guard !Task.isCancelled, session == monitorSession, account == cloud.libraryRevision else { return }
                if state != previous || (initial && snapshot.localBooks.contains(book.id) != (state == .verified)) {
                    pending[scope] = state
                }
                if open.contains(book.id) || lastPublication.duration(to: .now) >= .milliseconds(250) {
                    publishAvailability()
                }
                guard state != .verified else { continue }
                var affected = false
                for tab in readingTabs.books where tab.direct == nil {
                    if tab.primaryPDFID == book.id {
                        // A disconnected file can still be exported from the live revision.
                        guard editors(in: tab.id, comparison: nil).allSatisfy({ $0.canClose(false) }) else { continue }
                        readingTabs.close(tab.id)
                        affected = true
                    } else if tab.comparisonID == book.id {
                        guard editors(in: tab.id, comparison: true).allSatisfy({ $0.canClose(false) }) else { continue }
                        readingTabs.setComparison(nil, in: tab.id)
                        affected = true
                    }
                }
                if affected && checkingFiles == nil { checkingFiles = book }
            }
            publishAvailability()
        }
    }

    private func scheduleShelfRefresh(_ change: ReaderShelfChange? = nil) {
        let account = cloud.libraryRevision
        shelfRefresh.schedule(change) { changes in
            guard account == cloud.libraryRevision else { return }
            do {
                let request = snapshotRequest
                if let changes, snapshotRevision == account, let library = snapshotLibrary,
                   changes.allSatisfy({ snapshot.book(id: $0.scope.bookID)?.generation == $0.scope }),
                   let patch = try await library.shelfPatch(for: changes),
                   request == snapshotRequest, let next = snapshot.applying(patch) {
                    guard !Task.isCancelled, account == cloud.libraryRevision else { return }
                    if next.listRevision != snapshot.listRevision || next.bookmarks != snapshot.bookmarks {
                        snapshot = next
                    }
                    return
                }
                guard !Task.isCancelled, account == cloud.libraryRevision else { return }
                try await loadSnapshot()
            } catch is CancellationError {
            } catch {
                if account == cloud.libraryRevision { self.error = error.localizedDescription }
            }
        }
    }

    private func loadSnapshot() async throws {
        let revision = cloud.libraryRevision
        let request = UUID()
        snapshotRequest = request
        if snapshotRevision != revision, let directory = try ReaderLibrary.fixedIPadWorkDirectory() {
            do {
                if try await ReaderLibrary.shared.prepareWorkDirectory(at: directory), revision == cloud.libraryRevision {
                    NotificationCenter.default.post(name: .readerNoteConnectionsChanged, object: nil)
                    NotificationCenter.default.post(name: .readerWorkDirectoryChanged, object: nil)
                }
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                guard revision == cloud.libraryRevision, !Task.isCancelled else { return }
                self.error = error.localizedDescription
            }
        }
        let library = try await ReaderLibrary.shared.currentLibrary()
        if snapshotRevision != revision { await recoverPDFEdits(in: library, libraryRevision: revision) }
        let locations = try? await library.bookFolderLocations()
        let primary = try? await library.primaryBookFolderConfiguration()
        var latest = try await library.snapshot()
        guard snapshotRequest == request, revision == cloud.libraryRevision, !Task.isCancelled else { return }
        let keepMonitor = snapshotRevision == revision && snapshotLibrary === library &&
            locations == bookFolderLocations && primary?.configured == primaryBookFolder.configured &&
            primary?.synced == primaryBookFolder.synced && reuseFileMonitor(for: &latest)
        if snapshotRevision == revision, snapshotLibrary === library {
            latest.reuseIndices(from: snapshot)
        }
        // A repeated notification can produce a new snapshot with identical
        // content but fresh list and availability IDs. Preserve the live index.
        if keepMonitor && latest.listRevision == snapshot.listRevision && latest.collections == snapshot.collections &&
            latest.availabilityRevision == snapshot.availabilityRevision && latest.bookmarks == snapshot.bookmarks &&
            latest.localOriginals == snapshot.localOriginals &&
            latest.linkedOriginals == snapshot.linkedOriginals &&
            latest.booksWithRemovableFiles == snapshot.booksWithRemovableFiles &&
            latest.cloudBooks == snapshot.cloudBooks && latest.hasRecoveredNotes == snapshot.hasRecoveredNotes {
            await drainClosedFiles(in: library, revision: revision)
            return
        }
        snapshot = latest
        snapshotLibrary = library
        if let primary {
            primaryBookFolder = primary
            if case .syncFolder(.books) = filter, !primary.synced {
                filter = .bookFolder(nil)
            } else if case .bookFolder("") = filter, primary.synced {
                filter = .syncFolder(.books)
            }
        }
        if let locations {
            bookFolderLocations = locations
            if case .bookFolder(let location?) = filter,
               location.isEmpty ? primary?.configured == false : !locations.contains(where: { $0.id == location }) {
                filter = .bookFolder(nil)
            }
        }
        revalidateActiveCitation(in: latest.books)
        readingTabs.reconcile(with: latest.books)
        snapshotRevision = revision
        if !keepMonitor { monitorSession = UUID() }
        await drainClosedFiles(in: library, revision: revision)
    }

    private func drainClosedFiles(in library: ReaderLibrary, revision: UUID) async {
        do {
            if try await library.resumeClosedFileCleanup(), revision == cloud.libraryRevision { fileCleanupIssue = nil }
        } catch is CancellationError {
        } catch {
            let issue = error.localizedDescription
            guard revision == cloud.libraryRevision, fileCleanupIssue != issue else { return }
            fileCleanupIssue = issue
            self.error = issue
        }
    }

    private func recoverPDFEdits(in library: ReaderLibrary, libraryRevision: UUID) async {
        let writes = revisionWrites
        var resumed = false
        do {
            try await library.cleanUnqueuedPDFEditFiles()
            for edit in try await library.pendingPDFEdits() {
                guard libraryRevision == cloud.libraryRevision, !Task.isCancelled else { return }
                guard writes.begin(edit.scope.bookID) else { continue }
                defer { writes.end(edit.scope.bookID) }
                do {
                    _ = try await library.commitPDFEdit(edit)
                    resumed = true
                    NotificationCenter.default.post(name: .readerPDFEditsChanged, object: edit.scope.bookID)
                } catch ReaderFailure.unsupportedPDFEdit where edit.editsOutline {
                    NotificationCenter.default.post(name: .readerPDFEditsChanged, object: edit.scope.bookID)
                } catch ReaderFailure.missingBook {
                    // A recently deleted PDF can resume its edit after restoring the book.
                } catch is CancellationError { return }
                catch {
                    if libraryRevision == cloud.libraryRevision { self.error = error.localizedDescription }
                }
            }
        } catch is CancellationError { return }
        catch { if libraryRevision == cloud.libraryRevision { self.error = error.localizedDescription } }
        if resumed, libraryRevision == cloud.libraryRevision {
            cloud.requestSync()
            NotificationCenter.default.post(name: .readerLibraryChanged, object: nil)
        }
    }

    private func startOpeningFiles() {
        guard snapshotRevision == cloud.libraryRevision, directOpenTask == nil else { return }
        let requests = presentation.takeRequests()
        guard !requests.isEmpty else { return }
        directOpenTask = Task {
            defer {
                directOpenTask = nil
                if !Task.isCancelled {
                    #if os(macOS)
                    presentation.windowSlot.fileOpenFinished()
                    #endif
                    startOpeningFiles()
                }
            }
            #if os(iOS)
            do {
                let configured = try await !ReaderLibrary.shared.importLocations().isEmpty
                try Task.checkCancellation()
                if configured {
                    enqueueImports(requests, opening: true)
                    return
                }
            } catch is CancellationError { return }
            catch { self.error = error.localizedDescription; return }
            #endif
            var failures: [String] = []
            for source in requests {
                do {
                    let direct = try await ReaderLibrary.openDirect(source)
                    try Task.checkCancellation()
                    #if os(iOS)
                    if usesReadingWindows {
                        route(.original(direct, account: cloud.libraryRevision), for: direct.book)
                    } else {
                        readingTabs.open(direct)
                    }
                    #else
                    readingTabs.open(direct)
                    #endif
                    controls.show()
                    ReaderRecentBooks.shared.record(direct)
                } catch is CancellationError { return }
                catch { failures.append("\(source.url.lastPathComponent) — \(error.localizedDescription)") }
            }
            if !failures.isEmpty { error = failures.joined(separator: "\n") }
        }
    }

    private func continueReading(_ activity: NSUserActivity) {
        ReaderHandoff.log.notice("SwiftUI received reading activity")
        guard let payload = ReaderHandoff(activity: activity) else {
            error = ReaderFailure.invalidCloudData.localizedDescription
            return
        }
        presentation.routeHandoff(payload, account: cloud.libraryRevision, using: usesReadingWindows ? openWindow : nil)
    }

    private func openComparison(_ first: ReaderBook, with second: ReaderBook) {
        if readingTabs.books.first(where: { $0.id == first.id })?.comparison == .book(second.id) {
            readingTabs.open(first)
            return
        }
        leavingPDF(first.id, comparison: true) { readingTabs.compare(first, with: second) }
    }

    private func openHandoffBook(_ book: ReaderBook, request: ReaderHandoffRequest) {
        let open: @MainActor () -> Void = {
            guard request.account == cloud.libraryRevision else { return }
            handoffInbox.pending = request
            readingTabs.open(book)
            readingTabs.replacePrimaryPDF(in: book.id, with: book)
        }
        if readingTabs.books.first(where: { $0.id == book.id })?.replacementPDFID != nil {
            leavingPDF(book.id, comparison: false, finish: open)
        } else {
            open()
        }
    }

    private func openHandoff(_ request: ReaderHandoffRequest) async {
        defer { if incomingReading?.id == request.id { incomingReading = nil } }
        guard request.account == cloud.libraryRevision else { return }
        do {
            #if os(macOS)
            positionWriter.captureVisibleReadingPositions()
            await positionWriter.flush()
            guard !Task.isCancelled, incomingReading?.id == request.id, request.account == cloud.libraryRevision else { return }
            #endif
            let payload = request.payload
            let catalogMatch = snapshot.books.contains(where: payload.matches)
            if !catalogMatch || (ReaderLANController.shared.enabled && !snapshot.localBooks.contains(payload.generation.bookID)) {
                if let local = try? await ReaderLANController.shared.resolve(payload) {
                    guard !Task.isCancelled, incomingReading?.id == request.id, request.account == cloud.libraryRevision else { return }
                    if !snapshot.books.contains(where: payload.matches) { try await loadSnapshot() }
                    guard !Task.isCancelled, incomingReading?.id == request.id, request.account == cloud.libraryRevision else { return }
                    openHandoffBook(local, request: request)
                    return
                }
                try Task.checkCancellation()
                if cloud.enabled && !snapshot.books.contains(where: payload.matches) {
                    try await cloud.refreshCitationCatalog(account: request.account)
                }
                try await loadSnapshot()
            }
            guard !Task.isCancelled, incomingReading?.id == request.id, request.account == cloud.libraryRevision else { return }
            guard let book = snapshot.books.first(where: { $0.id == payload.generation.bookID }) else {
                throw ReaderFailure.missingBook
            }
            guard payload.matches(book) else { throw ReaderFailure.externalBookChanged }
            ReaderHandoff.log.notice("Matched catalog edition and queued reading position")
            openHandoffBook(book, request: request)
        } catch is CancellationError {
            return
        } catch {
            ReaderHandoff.log.error("Could not resolve catalog edition: \(String(describing: error), privacy: .private)")
            if incomingReading?.id == request.id { self.error = error.localizedDescription }
        }
    }

    private func openPendingBooks() {
        guard snapshotRevision == cloud.libraryRevision else { return }
        for request in presentation.takeReadingRequests() {
            switch request {
            case .handoff(let request):
                incomingReading = request
            case .original(let original, let account):
                if account == cloud.libraryRevision { readingTabs.open(original) }
            case .book(let book):
                if let available = snapshot.books.first(where: { $0.id == book.id && $0.generation == book.generation }) {
                    readingTabs.open(available)
                } else if isReadingWindow {
                    #if os(macOS)
                    error = ReaderFailure.missingBook.localizedDescription
                    #endif
                }
            case .comparison(let primary, let secondary):
                if let first = snapshot.books.first(where: { $0.id == primary.id && $0.generation == primary.generation }),
                   let second = snapshot.books.first(where: { $0.id == secondary.id && $0.generation == secondary.generation }) {
                    openComparison(first, with: second)
                }
            case .citation(let citation, let resolved):
                guard citation.account == cloud.libraryRevision else { continue }
                showCitation(citation, resolved: resolved, fallbackTab: selection)
            case .para(let member, let account):
                if account == cloud.libraryRevision { showPARA(member) }
            case .note(let id, let account):
                if account == cloud.libraryRevision { openSavedNote(id) }
            }
        }
        startOpeningFiles()
    }

    private func enqueueImports(_ requests: [ReaderImportSource], opening: Bool = false, requiresLocation: Bool = false) {
        guard !requests.isEmpty else { return }
        pendingImports.append(.init(sources: requests, opening: opening, requiresLocation: opening || requiresLocation))
        resumeImports()
    }

    private func resumeImports() {
        guard importTask == nil, setupBatch == nil, importPreview == nil, importFailure == nil else { return }
        if let (plan, choices, moving) = approvedImports {
            approvedImports = nil
            let batch = ImportBatch(sources: plan.items.map(\.source), opening: previewOpening, requiresLocation: true)
            importTask = Task { await drainImports(batch, approved: plan, choices: choices, moving: moving) }
        } else if !pendingImports.isEmpty {
            let batch = pendingImports.removeFirst()
            importTask = Task { await drainImports(batch) }
        }
    }

    private func drainImports(_ batch: ImportBatch, approved: ReaderBookFolder.Plan? = nil,
                              choices: [UUID: String] = [:], moving: Set<UUID> = []) async {
        defer {
            importTask = nil
            resumeImports()
        }
        let revision = cloud.libraryRevision
        var plan = approved
        if plan == nil {
            do {
                if let directory = try ReaderLibrary.fixedIPadWorkDirectory() {
                    try await ReaderLibrary.shared.prepareWorkDirectory(at: directory)
                }
                plan = try await ReaderLibrary.shared.previewImports(batch.sources)
                guard !Task.isCancelled, revision == cloud.libraryRevision else { return }
                if let plan, plan.items.contains(where: { $0.inPlace == nil || $0.existing != nil }) {
                    previewOpening = batch.opening
                    importPreview = plan
                    return
                }
                if plan == nil {
                    if ReaderLibrary.usesFixedIPadWorkDirectory { throw ReaderBookFolder.Failure.unavailable }
                    setupBatch = batch
                    return
                }
            } catch {
                guard !Task.isCancelled, revision == cloud.libraryRevision else { return }
                importFailure = ImportFailure(messages: [error.localizedDescription], retry: batch.sources, opening: batch.opening,
                                              requiresLocation: batch.requiresLocation)
                return
            }
        }
        var failure = ImportFailure(messages: [], retry: [])
        var imported = false
        for (index, request) in batch.sources.enumerated() {
            guard !Task.isCancelled, revision == cloud.libraryRevision else { break }
            do {
                guard let plan else { throw ReaderBookFolder.Failure.unavailable }
                let item = plan.items[index]
                let book = try await ReaderLibrary.shared.confirmImport(plan, item: item, category: choices[item.id] ?? "",
                                                                        moveExisting: moving.contains(item.id))
                imported = true
                if batch.opening, revision == cloud.libraryRevision, !Task.isCancelled {
                    open(book)
                    controls.show()
                    if let url = try? await ReaderLibrary.shared.originalForReading(book), revision == cloud.libraryRevision {
                        ReaderRecentBooks.shared.record(url, id: book.id)
                    }
                }
            } catch is CancellationError { break }
            catch {
                failure.messages.append("\(request.url.lastPathComponent) — \(error.localizedDescription)")
                failure.retry.append(request)
            }
        }
        guard revision == cloud.libraryRevision else { return }
        if imported {
            NotificationCenter.default.post(name: .readerLibraryChanged, object: nil)
            cloud.requestSync()
        }
        if !failure.messages.isEmpty {
            failure.opening = batch.opening
            failure.requiresLocation = plan != nil
            importFailure = failure
        }
    }
}

enum ReaderInspectorSection: Hashable {
    case details, ai
}

extension EnvironmentValues {
    @Entry var readerWorkspaceWidth: CGFloat = 0
}

extension View {
    func readerWorkspaceInspector<Inspector: View>(isPresented: Binding<Bool>,
                                                   @ViewBuilder inspector: @escaping () -> Inspector) -> some View {
        modifier(ReaderWorkspaceInspector(isPresented: isPresented, inspector: inspector))
    }
}

private struct ReaderWorkspaceInspector<Inspector: View>: ViewModifier {
    @Environment(\.readerWorkspaceWidth) private var workspaceWidth
    @Binding var isPresented: Bool
    @ViewBuilder var inspector: () -> Inspector
    #if os(macOS)
    private var width = ReaderChatSidebarWidth()
    #endif

    func body(content: Content) -> some View {
        #if os(macOS)
        HStack(alignment: .top, spacing: 0) {
            content.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            if isPresented {
                width.column(in: max(0, workspaceWidth - 220), content: inspector)
            }
        }
        #else
        let ideal = UIDevice.current.userInterfaceIdiom == .pad ? max(310, (workspaceWidth / 3).rounded()) : 310
        content.inspector(isPresented: $isPresented) {
            ReaderDeferredContent(content: inspector)
                .inspectorColumnWidth(min: 245, ideal: ideal, max: max(450, ideal))
        }
        #endif
    }
}

struct ReaderInspectorPanel<Content: View>: View {
    let title: LocalizedStringKey
    @Binding var selection: ReaderInspectorSection
    @ViewBuilder var content: () -> Content

    var body: some View {
        VStack(spacing: 0) {
            Picker(title, selection: $selection) {
                Label("Details", systemImage: "info.circle").tag(ReaderInspectorSection.details)
                Label("AI", systemImage: "sparkles").tag(ReaderInspectorSection.ai)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .padding(12)
            Divider()
            content()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    }
}

struct ReaderWorkspaceSearch {
    let prompt: LocalizedStringKey
    let text: Binding<String>
    let identifier: String
}

struct ReaderWorkspaceToolbarButton: View {
    let title: LocalizedStringKey
    let icon: String
    var enabled = true
    let action: () -> Void

    static func display(grid: Bool, action: @escaping () -> Void) -> Self {
        .init(title: grid ? "List View" : "Grid View", icon: grid ? "list.bullet" : "square.grid.2x2",
              action: action)
    }

    var body: some View {
        Button(title, systemImage: icon, action: action)
            .disabled(!enabled)
    }
}

struct ReaderWorkspaceToolbar<Actions: View, Filters: View, Inspector: View>: ToolbarContent {
    let search: ReaderWorkspaceSearch?
    var knowledgeIsLocal = false
    var backup: ReaderWorkspaceToolbarButton?
    var select: ReaderWorkspaceToolbarButton?
    var display: ReaderWorkspaceToolbarButton?
    var pinsInspector = false
    @ViewBuilder var actions: () -> Actions
    @ViewBuilder var filters: () -> Filters
    @ViewBuilder var inspector: () -> Inspector

    var body: some ToolbarContent {
        ToolbarItemGroup {
            ReaderWorkspaceCloudButton(knowledgeIsLocal: knowledgeIsLocal)
            backup
            actions()
            select
            display
            filters()
        }
        #if os(macOS)
        // A custom field avoids NSSearchToolbarItem changing the initial window width.
        if let search {
            ToolbarItem(placement: .primaryAction) { ReaderWorkspaceSearchField(search: search) }
        }
        ToolbarItem(placement: .primaryAction) { inspector() }
        #else
        if search != nil { DefaultToolbarItem(kind: .search, placement: .topBarTrailing) }
        ToolbarItem(placement: pinsInspector ? .topBarPinnedTrailing : .topBarTrailing) { inspector() }
        #endif
    }
}

private struct ReaderWorkspaceCloudButton: View {
    let knowledgeIsLocal: Bool
    @State private var showingSync = false
    private let cloud = ReaderCloudController.shared

    var body: some View {
        Button("iCloud Library", systemImage: cloud.isSyncing ? "arrow.triangle.2.circlepath" : "icloud") {
            showingSync.toggle()
        }
        .popover(isPresented: $showingSync) {
            VStack(alignment: .leading, spacing: 12) {
                if knowledgeIsLocal {
                    Text("知识库及索引保存在本机。这里管理书籍和笔记的 iCloud 同步。")
                        .font(.callout)
                }
                ReaderCloudSettingsView(showsWorkDirectory: false)
            }
            .padding()
            .frame(width: 320)
        }
    }
}

#if os(macOS)
private struct ReaderWorkspaceSearchField: View {
    let search: ReaderWorkspaceSearch
    @FocusState private var focused: Bool

    var body: some View {
        let empty = search.text.wrappedValue.isEmpty
        HStack(spacing: 6) {
            Button("Search", systemImage: "magnifyingglass") { focused = true }
                .keyboardShortcut("f", modifiers: .command)
            TextField(search.prompt, text: search.text)
                .textFieldStyle(.plain)
                .focused($focused)
                .accessibilityIdentifier(search.identifier)
                .onExitCommand {
                    if empty { focused = false } else { search.text.wrappedValue = "" }
                }
            Button("Clear", systemImage: "xmark.circle.fill") { search.text.wrappedValue = "" }
                .opacity(empty ? 0 : 1)
                .disabled(empty)
                .accessibilityHidden(empty)
        }
        .labelStyle(.iconOnly)
        .buttonStyle(.plain)
        .frame(width: 154)
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .background(.quaternary, in: .rect(cornerRadius: 7))
    }
}
#endif

struct ReaderWorkspaceColumns<Items: View, Detail: View>: View {
    let showsDetail: Bool
    @ViewBuilder var items: () -> Items
    @ViewBuilder var detail: (_ split: Bool) -> Detail

    var body: some View {
        GeometryReader { geometry in
            if geometry.size.width >= 620 {
                HStack(alignment: .top, spacing: 0) {
                    items().frame(width: min(285, geometry.size.width * 0.36))
                    Divider()
                    detail(true).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                }
            } else if showsDetail {
                detail(false).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            } else {
                items().frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            }
        }
    }
}

struct ReaderWorkspaceSidebarRow<LabelContent: View>: View {
    let selected: Bool
    let action: () -> Void
    @ViewBuilder let label: () -> LabelContent

    var body: some View {
        Button(action: action) {
            label()
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .listRowBackground(selected ? Color.accentColor.opacity(0.16) : Color.clear)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

struct ReaderSidebarFooter: View {
    let isTrashSelected: Bool
    let openTrash: () -> Void
    var openSettings: (() -> Void)? = nil

    var body: some View {
        VStack(spacing: 0) {
            Divider()
            HStack(spacing: 4) {
                Button(action: openTrash) {
                    Label("Trash", systemImage: "trash")
                        .padding(.horizontal, 10)
                        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                        .background(isTrashSelected ? Color.accentColor.opacity(0.16) : .clear,
                                    in: .rect(cornerRadius: 8))
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(isTrashSelected ? .isSelected : [])
                if let openSettings {
                    Button(action: openSettings) {
                        Label("Settings", systemImage: "gearshape")
                            .labelStyle(.iconOnly)
                            .frame(width: 44, height: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("LibrarySettings")
                }
            }
            .padding(.horizontal, 10)
        }
        .background(.bar)
    }
}

extension Notification.Name {
    static let readerPDFEditsChanged = Self("Synomancer.readerPDFEditsChanged")
}

private struct ReaderJournalView: View {
    let book: ReaderBook
    let account: UUID
    let visible: Bool
    let openNote: (UUID) -> Void
    let read: () -> Void
    let compare: () -> Void
    @State private var refreshID = UUID()
    @State private var query = ""
    @State private var entries = [ReaderPersonalNote]()
    @State private var unbound = [ReaderPersonalNote]()
    @State private var binding: UUID?
    @State private var projects: ReaderPARA.Catalog?
    @State private var comparing: ReaderPARA.Group?
    @State private var mode = "基础"
    @State private var goal = ""
    @State private var chapters = ""
    @State private var question = ""
    @State private var issue: String?
    @State private var saving = false
    private let cloud = ReaderCloudController.shared

    var body: some View {
        if visible {
            VStack(alignment: .leading, spacing: 10) {
                Group {
                    Text("新建记录").font(.headline)
                    Picker("读法", selection: $mode) {
                        ForEach(["基础", "检视", "分析", "主题"], id: \.self) { Text(verbatim: $0) }
                    }.pickerStyle(.segmented).labelsHidden()
                    TextField("阅读目的", text: $goal)
                    TextField("关键章节 / 页码", text: $chapters)
                    TextField(mode == "分析" ? "问题、主张、论据与判断" : "问题或感想", text: $question, axis: .vertical)
                    if mode == "主题" {
                        ForEach(projects?.groups.filter { $0.details.category == .project && !$0.details.archived &&
                            $0.members.contains(.book(book.generation)) } ?? []) { project in
                            Button("主题对照 · " + project.details.name) { comparing = project }
                        }
                        Button("将书加入其他项目…") { compare() }
                            .task(id: refreshID) { await loadProjects() }
                    } else if mode == "检视" {
                        Button("返回书中查看目录与书签") { read() }
                    }
                    Button("保存到笔记") {
                        saving = true
                        Task {
                            defer { saving = false }
                            do {
                                let note = try await ReaderLibrary.shared.createReadingRecord(book, mode: mode,
                                    goal: goal, chapters: chapters, question: question)
                                guard account == cloud.libraryRevision else { return }
                                goal = ""
                                chapters = ""
                                question = ""
                                cloud.requestSync()
                                NotificationCenter.default.post(name: .readerLibraryChanged, object: nil)
                                openNote(note.noteID)
                            } catch { issue = error.localizedDescription }
                        }
                    }.disabled(saving || [goal, chapters, question].joined().trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    if let issue { Text(verbatim: issue).foregroundStyle(.orange) }
                }.disabled(saving)
                if !unbound.isEmpty {
                    Divider()
                    Text("关联已有笔记").font(.headline)
                    Picker("未绑定记录", selection: $binding) {
                        Text("请选择").tag(UUID?.none)
                        ForEach(unbound) { note in Text(verbatim: note.displayTitle).tag(Optional(note.id)) }
                    }
                    Button("在所选笔记末尾追加本书标识") {
                        guard let current = unbound.first(where: { $0.id == binding })?.current else { return }
                        saving = true
                        Task {
                            defer { saving = false }
                            do {
                                guard account == cloud.libraryRevision else { return }
                                let result = try await ReaderLibrary.shared.bindReadingRecord(current, to: book)
                                guard account == cloud.libraryRevision else { return }
                                cloud.requestSync()
                                NotificationCenter.default.post(name: .readerLibraryChanged, object: nil)
                                openNote(result.noteID)
                            } catch { issue = error.localizedDescription }
                        }
                    }.disabled(binding == nil || saving)
                }
                Divider()
                Group {
                    Text("本书记录与摘录").font(.headline)
                    TextField("搜索记录", text: $query)
                    ForEach(entries.filter { query.isEmpty || $0.displayTitle.localizedStandardContains(query) ||
                        $0.current.markdown.localizedStandardContains(query) }) { note in
                        Button(note.displayTitle) { openNote(note.id) }
                    }
                }
            }
            .textFieldStyle(.roundedBorder)
            .onReceive(NotificationCenter.default.publisher(for: .readerLibraryChanged).receive(on: RunLoop.main)) { _ in
                refreshID = UUID()
            }
            .task(id: refreshID) { await loadRecords() }
            .sheet(item: $comparing) { project in
                if let scope = projects?.scope {
                    ReaderComparisonView(scope: scope, project: project, account: account) { id in
                        comparing = nil
                        openNote(id)
                    }
                }
            }
        }
    }

    private func loadRecords() async {
        do {
            // Skip transient selections while moving through the shelf with the arrow keys.
            try await Task.sleep(for: .milliseconds(150))
            guard account == cloud.libraryRevision else { return }
            let records = try await ReaderLibrary.shared.journalRecords(for: book.generation)
            guard !Task.isCancelled, account == cloud.libraryRevision else { return }
            entries = records.entries
            unbound = records.unbound
            if let binding, !unbound.contains(where: { $0.id == binding }) { self.binding = nil }
        } catch {
            if !Task.isCancelled { issue = error.localizedDescription }
        }
    }

    private func loadProjects() async {
        do {
            let library = ReaderLibrary.shared
            let scope = try await library.researchLocation().scope
            let catalog = try await library.paraCatalog(scope: scope)
            guard !Task.isCancelled, account == cloud.libraryRevision else { return }
            projects = catalog
        } catch {
            if !Task.isCancelled { issue = error.localizedDescription }
        }
    }
}

private extension ReaderLibrary {
    func journalRecords(for generation: ReaderBookGeneration) throws
        -> (entries: [ReaderPersonalNote], unbound: [ReaderPersonalNote]) {
        try Task.checkCancellation()
        let marker = "阅读书目 · " + generation.key
        var entries = [ReaderPersonalNote]()
        var unbound = [ReaderPersonalNote]()
        for note in try personalNotes() {
            try Task.checkCancellation()
            let lines = note.current.markdown.split(separator: "\n")
            if !note.current.isPrivate && note.versions.count == 1 &&
                !lines.contains(where: { $0.hasPrefix("阅读书目 · ") }) {
                unbound.append(note)
            }
            if lines.contains(Substring(marker)) ||
                note.current.excerpts?.contains(where: { $0.draft.source.bookScope == generation }) == true {
                entries.append(note)
            }
        }
        return (entries, unbound)
    }
}

private struct ReaderSelectionRange {
    let anchor: String
    let baseline: Set<String>

    func extending(to target: String, in order: [String]) -> Set<String>? {
        guard let start = order.firstIndex(of: anchor), let end = order.firstIndex(of: target) else { return nil }
        return baseline.union(order[min(start, end)...max(start, end)])
    }
}

struct ReaderShelfGrid<Content: View>: View {
    @ViewBuilder var content: () -> Content

    var body: some View {
        ScrollView {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 145, maximum: 245), spacing: 24)], spacing: 28) {
                content()
            }
            .padding(.horizontal, 24)
            .padding(.vertical, 22)
        }
    }
}

struct ReaderShelfCover: View, Equatable {
    let title: String
    let author: String
    let format: ReaderFormat
    let coverPreview: Data?

    private let request: Request?
    private let compact: Bool
    @State private var loaded: (LoadID, ReaderLibrary.ShelfCover)?

    // A reading-position update changes the book, but not its artwork.
    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.request?.id == rhs.request?.id && lhs.compact == rhs.compact &&
            lhs.format == rhs.format && lhs.title == rhs.title && lhs.author == rhs.author &&
            lhs.coverPreview == rhs.coverPreview
    }

    private struct Key: Equatable {
        let library: ObjectIdentifier
        let generation: ReaderBookGeneration?
        let entry: ReaderBookFolder.Entry?
        let tier: ReaderCoverTier
    }

    private struct LoadID: Equatable {
        let key: Key
        var revision: UUID?
        var available: Bool?
        var preview: Data?
    }

    private struct Request {
        let id: LoadID
        let load: @Sendable (Bool, ReaderLibrary.ShelfCover?) async throws -> ReaderLibrary.ShelfCover?
    }

    init(book: ReaderBook, library: ReaderLibrary?, tier: ReaderCoverTier = .shelf, compact: Bool = false, available: Bool? = nil) {
        title = book.title
        author = book.author
        format = book.format
        coverPreview = book.coverPreview
        self.compact = compact
        if let library, !book.requiresPassword, book.pdfEncrypted != true {
            let key = Key(library: ObjectIdentifier(library), generation: book.generation, entry: nil, tier: tier)
            request = Request(id: LoadID(key: key, available: available, preview: book.coverPreview)) { cached, _ in
                try await library.coverImage(for: book, tier: cached ? .shelf : tier, cachedOnly: cached)
                    .map(ReaderLibrary.ShelfCover.init(image:))
            }
        } else { request = nil }
    }

    init(entry: ReaderBookFolder.Entry, listing: ReaderBookFolder.Listing, library: ReaderLibrary,
         book: ReaderBook?, revision: UUID) {
        title = book?.title ?? entry.title
        author = book?.author ?? ""
        format = entry.format
        coverPreview = book?.coverPreview
        compact = false
        if !entry.needsInspection, !entry.requiresDownload, book?.pdfEncrypted != true, book?.requiresPassword != true {
            let key = Key(library: ObjectIdentifier(library), generation: book?.generation, entry: entry, tier: .shelf)
            // Unregistered entries may have no file stamp. Recheck the cache on
            // refresh without discarding the displayed image while awaiting it.
            request = Request(id: LoadID(key: key, revision: entry.identity == nil ? revision : nil)) { cached, displayed in
                try await library.shelfCover(for: entry, in: listing, cachedOnly: cached, displayed: displayed)
            }
        } else { request = nil }
    }

    var body: some View {
        let bitmap = loaded?.0.key == request?.id.key ? loaded?.1.image : nil
        return Artwork(title: title, author: author, format: format, coverPreview: coverPreview,
                       compact: compact, bitmap: bitmap)
            .equatable()
            .task(id: request?.id, priority: .utility) {
                guard let request else {
                    if loaded != nil { loaded = nil }
                    return
                }
                let key = request.id.key
                let displayed = loaded?.0.key == key ? loaded?.1 : nil
                if loaded?.0 == request.id { return }
                if let shelf = try? await request.load(true, displayed), !Task.isCancelled {
                    loaded = (request.id, shelf)
                    if key.tier == .shelf { return }
                }
                if key.tier != .opening {
                    // Do not start file coordination for cards scrolled past in a fling.
                    try? await Task.sleep(for: .milliseconds(90))
                }
                guard !Task.isCancelled else { return }
                let image = try? await request.load(false, displayed)
                guard !Task.isCancelled else { return }
                if let image { loaded = (request.id, image) }
                else if loaded != nil && key.tier == .shelf { loaded = nil }
            }
    }

    #if os(macOS)
    // Keep a visible cover in its own layer across library progress updates.
    // The SwiftUI button still owns hit testing, sizing and accessibility.
    private struct ShelfBitmap: NSViewRepresentable {
        let image: CGImage
        let compact: Bool

        final class CoverView: NSView {
            var displayed: CGImage?
            override func hitTest(_ point: NSPoint) -> NSView? { nil }
        }

        func makeNSView(context: Context) -> CoverView {
            let view = CoverView()
            let layer = CALayer()
            layer.contentsGravity = .resizeAspect
            layer.minificationFilter = .trilinear
            view.layer = layer
            view.wantsLayer = true
            return view
        }

        func updateNSView(_ view: CoverView, context: Context) {
            guard let layer = view.layer else { return }
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            if view.displayed !== image {
                view.displayed = image
                layer.contents = image
            }
            layer.cornerRadius = compact ? 0 : 5
            layer.masksToBounds = !compact
            CATransaction.commit()
        }
    }
    #endif

    // A folder notification may require validation, but it is not itself an artwork change.
    private struct Artwork: View, Equatable {
        let title: String
        let author: String
        let format: ReaderFormat
        let coverPreview: Data?
        let compact: Bool
        let bitmap: CGImage?

        nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
            guard lhs.compact == rhs.compact, lhs.bitmap === rhs.bitmap else { return false }
            return lhs.bitmap != nil || (lhs.coverPreview == rhs.coverPreview && lhs.format == rhs.format &&
                lhs.title == rhs.title && lhs.author == rhs.author)
        }

        private var image: Image? {
            if let bitmap {
                return Image(decorative: bitmap, scale: 1)
            }
            return coverPreview.flatMap(Self.coverImage)
        }

        var body: some View {
            Color.clear.aspectRatio(0.74, contentMode: .fit)
                .overlay(alignment: compact ? .center : .bottom) {
                    if let image {
                        Group {
                            #if os(macOS)
                            if let bitmap {
                                ShelfBitmap(image: bitmap, compact: compact)
                                    .aspectRatio(CGFloat(bitmap.width) / CGFloat(bitmap.height), contentMode: .fit)
                                    .allowsHitTesting(false)
                            } else {
                                image.resizable().interpolation(.high).scaledToFit()
                                    .clipShape(.rect(cornerRadius: compact ? 0 : 5))
                            }
                            #else
                            image.resizable().interpolation(.high).scaledToFit()
                                .clipShape(.rect(cornerRadius: compact ? 0 : 5))
                            #endif
                        }
                        .shadow(color: .black.opacity(compact ? 0 : 0.17), radius: 5, y: 3)
                    } else if compact {
                        Image(systemName: format == .pdf ? "doc.richtext" : "book.closed")
                            .font(.system(size: 39))
                            .foregroundStyle(.secondary)
                    } else {
                        VStack(alignment: .leading, spacing: 8) {
                            Text(format.rawValue.uppercased()).font(.caption.monospaced())
                            Text(title).font(.title3.weight(.semibold)).lineLimit(5)
                            Spacer(minLength: 0)
                            if !author.isEmpty { Text(author).font(.caption).lineLimit(2) }
                        }
                        .padding(12)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                        .background(Color.accentColor.opacity(0.12), in: .rect(cornerRadius: 6))
                    }
                }
        }

        static func coverImage(_ data: Data) -> Image? {
            guard ReaderPublicationMetadata.isDisplayableCover(data) else { return nil }
            #if os(macOS)
            return NSImage(data: data).map(Image.init(nsImage:))
            #else
            return UIImage(data: data).map(Image.init(uiImage:))
            #endif
        }
    }
}
