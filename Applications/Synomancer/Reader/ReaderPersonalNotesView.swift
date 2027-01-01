import Observation
import QuickLook
import SwiftUI
import UniformTypeIdentifiers
#if os(macOS)
import AppKit
#elseif os(iOS)
import CoreTransferable
import PhotosUI
import UIKit
#endif

enum ReaderSidebarCreation: Hashable {
    case notebook, tag, collection
}

struct ReaderUnifiedNotesWorkspace {
    let showsNotes: Bool
    let column: Binding<NavigationSplitViewColumn>
    let libraryNavigation: AnyView
    let organizationNavigation: AnyView
    let libraryDetail: AnyView
    let showNotes: () -> Void
    let newCollection: () -> Void
    let libraryCreationItems: AnyView
    let creatingCollection: Bool
    let isLibraryTrashSelected: Bool
    let openLibraryTrash: () -> Void
    let tab: ReaderTabs.Selection
    let didOpenNote: (ReaderPersonalNote) -> Void
    let didRefreshNotes: ([ReaderPersonalNote]) -> Void
}

struct ReaderPersonalNotesView: View {
    private enum Scope: Hashable {
        case all, stickies, inbox, conflicts, privateNotes, notebook(UUID), recentlyDeleted, recoveredDrafts

        var title: LocalizedStringKey {
            switch self {
            case .all: "All Notes"
            case .stickies: "即时贴"
            case .inbox: "收件箱"
            case .conflicts: "Multiple Versions"
            case .privateNotes: "Private Notes"
            case .notebook: "Notebook"
            case .recentlyDeleted: "Trash"
            case .recoveredDrafts: "Recovered Drafts"
            }
        }
    }

    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @State private var compactEditorToolbar = false
    @AppStorage("reader.notes.sort") private var sort = ReaderNoteSort.modified
    @AppStorage("reader.notes.grid") private var grid = false
    @SceneStorage("reader.notes.sidebar.expanded") private var notesExpanded = true
    @Environment(\.scenePhase) private var scenePhase
    @State private var scope: Scope? = .all
    @State private var inbox = [UUID: ReaderDatabase.InboxItem]()
    @State private var origin: ReaderDatabase.InboxItem.Origin?
    @State private var recentDays = 0
    @State private var newStickyID: UUID?
    @State private var showingStickyLimit = false
    @State private var stickyGuidesReady = false
    @AppStorage("reader.sticky.showInstructions") private var showStickyInstructions = true
    @AppStorage("reader.sticky.showOverview") private var showStickyOverview = true
    @Environment(\.openReaderPARA) private var openPARA
    @Environment(\.openReaderSourceCitation) private var openSourceCitation
    @State private var showingProcessed = false
    @State private var processing: ReaderInboxEditor.Request?
    @State private var compactColumn: NavigationSplitViewColumn = .content
    @State private var cloud = ReaderCloudController.shared
    @State private var library: ReaderLibrary?
    @State private var markdownFolder: URL?
    @State private var workspaceIssue: String?
    @State private var githubBinding: ReaderGitHubBinding?
    @State private var githubSyncing = false
    @State private var githubStatus: String?
    @State private var lastGitHubSync = Date.distantPast
    @State private var refreshingWorkspace = false
    @State private var notes: [ReaderPersonalNote] = []
    @State private var trashedNotes: [ReaderPersonalNote] = []
    @State private var recoveredDrafts: [ReaderPersonalNote] = []
    @State private var deletionRequest: ReaderPersonalNote?
    @State private var archivedNotePreview: ReaderCitedNote?
    @State private var notebooks = [ReaderNotebook.defaultNotebook]
    @State private var creationMenuHovered = false
    @State private var sidebarCreation: ReaderSidebarCreation?
    @State private var notebooksExpanded = false
    @State private var tagsExpanded = false
    @State private var notebookRequest: ReaderNotebookEditor.Request?
    @State private var tags: [ReaderNoteTag] = []
    @State private var selectedTagID: UUID?
    @State private var tagRequest: ReaderNoteTagEditor.Request?
    @State private var selection: UUID?
    @State private var positionToReturn: ReaderNoteReturnPosition?
    @State private var returnedPosition: ReaderNoteReturnPosition?
    @State private var query = ""
    @State private var searchResults: SearchResults?
    @State private var attachmentSearchRevisions: Set<UUID> = []
    @State private var searchFocus: ReaderCitedNote?
    @State private var noteLinkChoice: NoteLinkChoice?
    @State private var noteLinkRepair: NoteLinkRepair?
    @State private var repairDestination: ReaderNoteWikiLink.Destination?
    @State private var savedSearchPassage: ReaderCitedNote?
    @State private var showsInspector = false
    @State private var inspectorSection: ReaderInspectorSection = .details
    @State private var showingBackup = false
    @State private var selectingNotes = false
    @State private var selectedNotes = Set<UUID>()
    @State private var trashSelection = [UUID]()
    @State private var movingNotesToTrash = false
    @State private var noteLinksRevision = UUID()
    @State private var graphRequest: ReaderNoteGraphRequest?
    let drafts: ReaderNoteDrafts
    @Binding var requestedNote: UUID?
    var workspace: ReaderUnifiedNotesWorkspace? = nil
    let openSettings: () -> Void
    let returnToLibrary: () -> Void
    @State private var error: String?
    @State private var creating = false
    @State private var pendingSync = false
    @State private var readRequest = UUID()

    private struct SearchRequest: Hashable {
        let query: String
        let revisions: Set<UUID>
        let attachments: Set<UUID>
    }

    private struct SearchResults {
        let request: SearchRequest
        var hits: [UUID: [ReaderNoteSearchHit]] = [:]
        var failure: String?
    }

    private struct NoteLinkRequest {
        let sourceID: UUID
        let account: UUID
        let markdown: String
        let sourceBytes: Range<Int>
    }

    private struct NoteLinkChoice {
        let request: NoteLinkRequest
        let destinations: [ReaderNoteWikiLink.Destination]
    }

    private struct NoteLinkRepair: Identifiable {
        let id = UUID()
        let request: NoteLinkRequest
        let previous: ReaderNoteLinkBinding
        let destinations: [ReaderNoteWikiLink.Destination]
    }

    var body: some View {
        observedNavigation
        .sheet(isPresented: $showingBackup) { ReaderBackupView() }
        .sheet(item: $processing) { request in
            if let library {
                ReaderInboxEditor(request: request, library: library, drafts: drafts) { result in
                    requestedNote = result
                    Task { await refresh() }
                }
            }
        }
        .sheet(item: $notebookRequest) { request in
            ReaderNotebookEditor(request: request, notebooks: notebooks, apply: updateNotebook)
        }
        .sheet(item: $tagRequest) { request in
            ReaderNoteTagEditor(request: request, apply: updateTag)
        }
        .sheet(item: $savedSearchPassage) { ReaderCitedNoteView(passage: $0) }
        .sheet(item: $archivedNotePreview) { ReaderCitedNoteView(passage: $0) }
        .sheet(item: $graphRequest) { request in
            if let library {
                ReaderNoteGraphView(library: library, request: request, revision: noteLinksRevision) { id in
                    guard notes.contains(where: { $0.id == id && $0.current.isPrivate == request.isPrivate }) else { return }
                    graphRequest = nil
                    openRequestedNote(id)
                }
            }
        }
        .alert("Notes Unavailable", isPresented: Binding(
            get: { error != nil }, set: { if !$0 { error = nil } }
        )) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(error ?? "")
        }
        .confirmationDialog("Choose Linked Note", isPresented: Binding(
            get: { noteLinkChoice != nil }, set: { if !$0 { noteLinkChoice = nil } }
        ), titleVisibility: .visible, presenting: noteLinkChoice) { choice in
            ForEach(choice.destinations) { destination in
                Button {
                    confirmNoteLink(destination, request: choice.request)
                } label: {
                    noteLinkDestinationLabel(destination, among: choice.destinations)
                }
            }
        }
        .sheet(item: $noteLinkRepair) { repair in
            noteLinkRepairSheet(repair)
        }
        .confirmationDialog("Permanently Delete Note?", isPresented: Binding(
            get: { deletionRequest != nil }, set: { if !$0 { deletionRequest = nil } }),
            titleVisibility: .visible, presenting: deletionRequest) { note in
            Button("Delete Permanently", role: .destructive) {
                editOrganization { try await $0.retirePersonalNote(note.id) }
            }
        } message: { note in
            Text(note.displayTitle)
        }
        .confirmationDialog("将所选笔记移到废纸篓？", isPresented: Binding(
            get: { !trashSelection.isEmpty }, set: { if !$0 { trashSelection = [] } }
        ), titleVisibility: .visible, presenting: trashSelection) { ids in
            Button("Move to Trash", role: .destructive) { moveToTrash(ids) }
        } message: { ids in
            Text("将把 \(ids.count) 条笔记移到废纸篓。")
        }
    }

    private var observedNavigation: some View {
        let request = searchRequest
        let active = scenePhase == .active && notesAreActive
        let automaticGitHub = active && githubBinding?.automatic == true ? githubBinding?.credentialID : nil
        return navigation
        .onAppear {
            if let tab = workspace?.tab, tab != .library {
                restoreSelectedTab()
            } else if let position = drafts.takeReturnPosition() {
                positionToReturn = position
            }
        }
        .onChange(of: scope) { _, _ in
            if let selection, !isShowingNoteTab, !visibleNotes.contains(where: { $0.id == selection }) {
                changeSelection(nil)
            }
            clearNoteSelection()
        }
        .onChange(of: selectedTagID) { _, _ in
            if let selection, !isShowingNoteTab, !visibleNotes.contains(where: { $0.id == selection }) {
                changeSelection(nil)
            }
        }
        .onChange(of: requestedNote) { _, id in
            if let id {
                positionToReturn = nil
                openRequestedNote(id)
            }
        }
        .onChange(of: workspace?.tab) { _, _ in restoreSelectedTab() }
        .onChange(of: notesAreActive) { _, active in if !active { clearNoteSelection() } }
        .onChange(of: searchRequest) { _, _ in selectedNotes.removeAll() }
        .onChange(of: visibleNotes.map(\.id)) { _, ids in selectedNotes.formIntersection(ids) }
        .task { await openLibrary() }
        .task(id: cloud.progressRevision) { await refresh() }
        .task(id: request) {
            do {
                try await Task.sleep(for: .milliseconds(160))
                await search(request)
            } catch {}
        }
        .task(id: active) {
            guard active else { return }
            while !Task.isCancelled {
                await readMarkdownFolder()
                if markdownFolder != nil { await reconcileMarkdownFolder() }
                do { try await Task.sleep(for: .seconds(3)) }
                catch { return }
            }
        }
        .task(id: automaticGitHub) {
            guard automaticGitHub != nil else { return }
            while !Task.isCancelled {
                if Date().timeIntervalSince(lastGitHubSync) >= 45 { await synchronizeGitHub() }
                do { try await Task.sleep(for: .seconds(45)) }
                catch { return }
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .readerNoteConnectionsChanged)) { _ in
            Task {
                await readGitHubBinding()
                await readMarkdownFolder()
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .readerLibraryChanged)) { _ in
            Task { await refresh() }
        }
    }

    private var notesAreActive: Bool { workspace?.showsNotes ?? true }

    private var isShowingNoteTab: Bool {
        if case .note = workspace?.tab { return true }
        return false
    }

    @ViewBuilder
    private var navigation: some View {
        if case .note(let id) = workspace?.tab {
            if selection == id {
                editor(for: id).readerWorkspaceInspector(isPresented: $showsInspector) { notesInspector }
            } else {
                ProgressView("Opening Note")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        } else if let workspace {
            NavigationSplitView(preferredCompactColumn: workspace.column) {
                unifiedSidebar(workspace)
                    .navigationSplitViewColumnWidth(min: 175, ideal: 220)
            } detail: {
                if workspace.showsNotes {
                    notesShelfChrome(unifiedNotePane)
                        .readerWorkspaceInspector(isPresented: $showsInspector) { notesInspector }
                        .navigationTitle(scopeTitle)
                        #if os(iOS)
                        // Measure the shared navigation column, not just the editor.
                        // Keep room for the title before UIKit starts hiding it.
                        .onGeometryChange(for: Bool.self) { $0.size.width < 720 } action: {
                            compactEditorToolbar = $0
                        }
                        .navigationBarTitleDisplayMode(UIDevice.current.userInterfaceIdiom == .pad ? .inline : .automatic)
                        #endif
                } else {
                    workspace.libraryDetail
                }
            }
            .navigationSplitViewStyle(.balanced)
        } else {
            NavigationSplitView(preferredCompactColumn: $compactColumn) {
                notesSidebar
                    .navigationTitle("Notes")
                    .navigationSplitViewColumnWidth(min: 150, ideal: 185, max: 265)
            } content: {
                notesShelfChrome(noteShelf)
                    .navigationTitle(scopeTitle)
                    .navigationSplitViewColumnWidth(min: 225, ideal: 285, max: 405)
            } detail: {
                selectedNoteEditor
            }
            .navigationSplitViewStyle(.balanced)
            .readerWorkspaceInspector(isPresented: $showsInspector) { notesInspector }
        }
    }

    private var notesSearch: ReaderWorkspaceSearch? {
        switch scope {
        case .stickies, .recentlyDeleted, .recoveredDrafts: nil
        default: .init(prompt: "Search Notes", text: $query, identifier: "ReaderNotesSearch")
        }
    }

    private func notesShelfChrome<Content: View>(_ content: Content) -> some View {
        Group {
            #if os(iOS)
            if let notesSearch {
                content.searchable(text: notesSearch.text, prompt: Text(notesSearch.prompt))
            } else {
                content
            }
            #else
            content
            #endif
        }
        .toolbar {
            ReaderWorkspaceToolbar(
                search: notesSearch,
                backup: .init(title: "Library Backup", icon: "externaldrive") { showingBackup = true },
                select: notesSearch == nil ? nil : .init(
                    title: selectingNotes ? "Done Selecting" : "Select Notes",
                    icon: selectingNotes ? "checkmark" : "checkmark.circle",
                    enabled: selectingNotes || !visibleNotes.isEmpty
                ) {
                    selectingNotes.toggle()
                    selectedNotes.removeAll()
                    if selectingNotes { compactColumn = .content }
                },
                display: notesSearch == nil ? nil : .display(grid: grid) { grid.toggle() },
                pinsInspector: true
            ) {
                if notesSearch != nil {
                    Button("New Note", systemImage: "square.and.pencil") { createNote() }
                        .disabled(library == nil || creating)
                    Button("Note Graph", systemImage: "point.3.connected.trianglepath.dotted") {
                        graphRequest = .init(isPrivate: scope == .privateNotes)
                    }
                    .accessibilityIdentifier("OpenNoteGraph")
                    .disabled(library == nil)
                }
            } filters: {
                if notesSearch != nil {
                    Menu("Filter and Sort", systemImage: "line.3.horizontal.decrease.circle") {
                        if scope != .inbox {
                            Picker("Sort Notes", selection: $sort) {
                                Text("Date Modified").tag(ReaderNoteSort.modified)
                                Text("Title").tag(ReaderNoteSort.title)
                            }
                        }
                        Picker("Filter by Tag", selection: $selectedTagID) {
                            Text("All Tags").tag(nil as UUID?)
                            ForEach(tags) { tag in Text(tag.name).tag(Optional(tag.id)) }
                        }
                    }
                }
            } inspector: {
                Button("Note Details and AI", systemImage: "sidebar.trailing") {
                    if selection == nil && !showsInspector { inspectorSection = .ai }
                    showsInspector.toggle()
                }
                .accessibilityValue(showsInspector ? "Shown" : "Hidden")
            }
        }
    }

    private var notesInspector: some View {
        ReaderInspectorPanel(title: "Note Details and AI", selection: $inspectorSection) {
            if let selection, let editing = drafts.editors[selection] {
                if inspectorSection == .ai {
                    noteAIInspector(editing)
                } else if let library {
                    ReaderNoteLinksPanel(noteID: selection, revision: noteLinksRevision,
                                         library: library, openLink: openIndexedLink,
                                         openPassage: openLinkPassage, linkMention: linkMention)
                } else {
                    ContentUnavailableView("Note Links", systemImage: "link")
                }
            } else if selection == nil && inspectorSection == .ai {
                ApplicationEntry(chatDetailOnly: true)
            } else {
                ContentUnavailableView("Select a Note", systemImage: "note.text")
            }
        }
        .accessibilityIdentifier("LibraryNoteInspector")
    }

    private func noteAIInspector(_ editing: ReaderNoteEditing) -> some View {
        let noteID = editing.base.noteID
        let privateSession = editing.base.isPrivate
        let account = cloud.libraryRevision
        return ReaderSourceAIPanel(
            key: .note(noteID),
            source: .init(title: editing.title.isEmpty ? String(appLocalized: "Untitled Note") : editing.title,
                          noteMarkdown: editing.markdown),
            isPrivate: privateSession,
            readNote: {
                let revision = try await editing.savedVersionForAI()
                guard revision.isPrivate == privateSession else { throw ReaderNoteError.versionsChanged }
                if !privateSession { try await editing.library.validatePublicNote(revision) }
                guard account == cloud.libraryRevision else { throw ReaderFailure.cloudAccountChanged }
                return revision
            },
            openCitation: { target in
                guard selection == noteID, account == cloud.libraryRevision, let openSourceCitation else { return false }
                do {
                    try await openSourceCitation(.init(source: .note(noteID), target: target))
                    return true
                } catch is CancellationError {
                    return false
                } catch {
                    if selection == noteID && account == cloud.libraryRevision { self.error = error.localizedDescription }
                    return false
                }
            },
            appendToNote: { draft, operation in
                try await editing.appendAIAnswer(draft, operation: operation)
            }
        )
        .id(noteID)
    }

    @ViewBuilder
    private var noteShelf: some View {
        if scope == .stickies {
            stickyBoard
        } else if scope == .recentlyDeleted || scope == .recoveredDrafts {
            archivedNotes
        } else {
            noteList
        }
    }

    @ViewBuilder
    private var selectedNoteEditor: some View {
        if let selection {
            editor(for: selection)
        } else {
            ContentUnavailableView("Select a Note", systemImage: "note.text")
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    @ViewBuilder
    private var unifiedNotePane: some View {
        if scope == .stickies {
            stickyBoard
        } else {
            ReaderWorkspaceColumns(showsDetail: selection != nil && compactColumn == .detail) {
                noteShelf
            } detail: { split in
                selectedNoteEditor
                    #if os(iOS)
                    .toolbar {
                        if !split {
                            ToolbarItem(placement: .topBarLeading) {
                                Button("Notes", systemImage: "chevron.backward") { compactColumn = .content }
                            }
                        }
                    }
                    #else
                    .safeAreaInset(edge: .top, spacing: 0) {
                        if !split {
                            Button("Notes", systemImage: "chevron.backward") { compactColumn = .content }
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(.horizontal, 12)
                                .padding(.vertical, 8)
                                .background(.bar)
                        }
                    }
                    #endif
            }
        }
    }

    private func noteLinkRepairSheet(_ repair: NoteLinkRepair) -> some View {
        NavigationStack {
            List {
                Section {
                    ForEach(repair.destinations) { destination in
                        Button {
                            repairDestination = destination
                        } label: {
                            HStack {
                                noteLinkDestinationLabel(destination, among: repair.destinations)
                                Spacer()
                                if repairDestination == destination {
                                    Image(systemName: "checkmark").foregroundStyle(Color.accentColor)
                                }
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("RepairNoteLinkDestination")
                        .accessibilityAddTraits(repairDestination == destination ? .isSelected : [])
                    }
                } header: {
                    Text("Choose a new destination for this unavailable link.")
                }
            }
            .navigationTitle("Repair Linked Note")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel", role: .cancel) { noteLinkRepair = nil }
                        .keyboardShortcut(.cancelAction)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Repair Link") {
                        guard noteLinkRepair?.id == repair.id, let destination = repairDestination else { return }
                        noteLinkRepair = nil
                        confirmNoteLink(destination, request: repair.request, replacingUnavailable: repair.previous)
                    }
                    .disabled(repairDestination == nil)
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: 380, minHeight: 220)
        #endif
    }

    private func noteLinkDestinationLabel(_ destination: ReaderNoteWikiLink.Destination,
                                          among choices: [ReaderNoteWikiLink.Destination]) -> Text {
        if let line = destination.line {
            Text("\(destination.title) · \(destination.notebook) · Line \(line)")
        } else if choices.filter({ $0.notebook == destination.notebook }).count > 1 {
            Text("\(destination.title) · \(destination.notebook) · \(destination.noteID.uuidString.prefix(8))")
        } else {
            Text("\(destination.title) · \(destination.notebook)")
        }
    }

    private struct NoteMonth: Identifiable {
        let id: Date
        let notes: [ReaderPersonalNote]
    }

    private func noteMonths(_ notes: [ReaderPersonalNote]) -> [NoteMonth] {
        let calendar = Calendar.current
        let groups = Dictionary(grouping: notes) { note in
            calendar.dateInterval(of: .month, for: note.current.modifiedAt)?.start ?? note.current.modifiedAt
        }
        return groups.keys.sorted(by: >).compactMap { month in
            groups[month].map { NoteMonth(id: month, notes: $0) }
        }
    }

    private func unifiedSidebar(_ workspace: ReaderUnifiedNotesWorkspace) -> some View {
        sidebarWithHeader {
            ScrollViewReader { proxy in
                List {
                    workspace.libraryNavigation
                    Section(isExpanded: $notesExpanded) {
                        scopeRows
                        DisclosureGroup(isExpanded: $notebooksExpanded) { notebookRows } label: {
                            ReaderSidebarDisclosureLabel(title: "Notebooks", isExpanded: $notebooksExpanded)
                        }
                        DisclosureGroup(isExpanded: $tagsExpanded) { tagRows } label: {
                            ReaderSidebarDisclosureLabel(title: "Tags", isExpanded: $tagsExpanded)
                        }
                    } header: {
                        ReaderSidebarDisclosureLabel(title: "Notes", isExpanded: $notesExpanded, isSectionHeader: true)
                    }
                    workspace.organizationNavigation
                }
                .onChange(of: sidebarCreation) { _, creation in
                    if let creation { proxy.scrollTo(creation, anchor: .center) }
                }
                .onChange(of: workspace.creatingCollection) { _, creating in
                    if creating { proxy.scrollTo(ReaderSidebarCreation.collection, anchor: .center) }
                }
            }
            .listStyle(.sidebar)
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if workspace.showsNotes { notesSyncStatus }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            ReaderSidebarFooter(isTrashSelected: workspace.showsNotes
                                ? scope == .recentlyDeleted : workspace.isLibraryTrashSelected,
                                openTrash: workspace.showsNotes ? openNotesTrash : workspace.openLibraryTrash,
                                openSettings: openSettings)
        }
    }

    private func sidebarWithHeader<Rows: View>(@ViewBuilder rows: () -> Rows) -> some View {
        let selected = (workspace?.showsNotes ?? true) && scope == .stickies
        return VStack(spacing: 0) {
            newNoteButton
            Button {
                scope = .stickies
                compactColumn = .content
                workspace?.showNotes()
            } label: {
                Label(stickyBoardTitle, systemImage: "note")
                    .labelStyle(.titleAndIcon)
                    .padding(.horizontal, 12)
                    .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                    .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .background(selected ? Color.accentColor.opacity(0.16) : Color.clear,
                        in: .rect(cornerRadius: 8))
            .padding(.horizontal, 10)
            .accessibilityAddTraits(selected ? .isSelected : [])
            .accessibilityIdentifier("ReaderStickyNotes")
            rows().clipped()
        }
    }

    private var notesSidebar: some View {
        sidebarWithHeader {
            ScrollViewReader { proxy in
                List(selection: $scope) {
                    Button(action: returnToLibrary) {
                        Label("Library", systemImage: "books.vertical")
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("ReturnToLibraryFromNotes")

                    Section("Notes") { scopeRows }
                    Section("Notebooks") { notebookRows }
                    Section("Tags") { tagRows }
                }
                .onChange(of: sidebarCreation) { _, creation in
                    if let creation { proxy.scrollTo(creation, anchor: .center) }
                }
            }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) { notesSyncStatus }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            ReaderSidebarFooter(isTrashSelected: scope == .recentlyDeleted, openTrash: openNotesTrash,
                                openSettings: openSettings)
        }
    }

    @ViewBuilder
    private var scopeRows: some View {
        scopeLink(.all) { Label(Scope.all.title, systemImage: "note.text") }
            .accessibilityIdentifier("OpenReaderNotes")
        scopeLink(.inbox) { Label(Scope.inbox.title, systemImage: "tray") }
        if workspace == nil, let openPARA {
            Button("PARA 分组", systemImage: "square.grid.2x2") { openPARA(nil) }
        }
        scopeLink(.privateNotes) { Label(Scope.privateNotes.title, systemImage: "lock") }
        scopeLink(.conflicts) { Label(Scope.conflicts.title, systemImage: "exclamationmark.circle") }
        if !recoveredDrafts.isEmpty {
            scopeLink(.recoveredDrafts) {
                Label(Scope.recoveredDrafts.title, systemImage: "arrow.counterclockwise")
            }
        }
    }

    @ViewBuilder
    private func scopeLink<LabelContent: View>(_ destination: Scope,
                                              @ViewBuilder label: @escaping () -> LabelContent) -> some View {
        if let workspace {
            ReaderWorkspaceSidebarRow(selected: workspace.showsNotes && scope == destination, action: {
                scope = destination
                compactColumn = .content
                workspace.showNotes()
            }, label: label)
        } else {
            NavigationLink(value: destination, label: label)
        }
    }

    @ViewBuilder
    private var notebookRows: some View {
        if sidebarCreation == .notebook {
            ReaderSidebarCreationField(prompt: "Notebook Name", identifier: "CreateNotebookInline") { name in
                try await updateNotebook(.create(name))
                if sidebarCreation == .notebook { sidebarCreation = nil }
            } cancel: { sidebarCreation = nil }
            .id(ReaderSidebarCreation.notebook)
        }
        ForEach(notebooks) { notebook in
            scopeLink(.notebook(notebook.id)) { Label(notebook.name, systemImage: "folder") }
                .contextMenu {
                    if !notebook.isDefault {
                        Button("Rename Notebook") { notebookRequest = .init(kind: .rename(notebook)) }
                        Button("Delete Notebook", role: .destructive) {
                            notebookRequest = .init(kind: .delete(notebook))
                        }
                    }
                }
        }
    }

    @ViewBuilder
    private var tagRows: some View {
        if sidebarCreation == .tag {
            ReaderSidebarCreationField(prompt: "Tag Name", identifier: "CreateTagInline") { name in
                try await updateTag(.create(name, noteID: nil))
                if sidebarCreation == .tag { sidebarCreation = nil }
            } cancel: { sidebarCreation = nil }
            .id(ReaderSidebarCreation.tag)
        }
        ForEach(tags) { tag in
            Button {
                selectedTagID = selectedTagID == tag.id ? nil : tag.id
                compactColumn = .content
                workspace?.showNotes()
            } label: {
                Label(tag.name, systemImage: selectedTagID == tag.id ? "checkmark" : "tag")
            }
            .buttonStyle(.plain)
            .contextMenu {
                Button("Edit Tag") { tagRequest = .init(tag: tag) }
            }
        }
    }

    private func isSticky(_ note: ReaderPersonalNote) -> Bool {
        guard !note.current.isPrivate, let item = inbox[note.id] else { return false }
        return item.origin == .fleeting && !item.processed
    }

    private var stickyNotes: [ReaderPersonalNote] {
        notes.filter { isSticky($0) }.sorted { (inbox[$0.id]?.captured ?? .distantPast) > (inbox[$1.id]?.captured ?? .distantPast) }
    }

    private var stickyBoardTitle: String {
        "即时贴（\(stickyNotes.count)/\(ReaderLibrary.stickyLimit)）"
    }

    private var stickyBoard: some View {
        ScrollView {
            ReaderStickyGrid(notes: stickyNotes) {
                Button(action: createSticky) {
                    Image(systemName: "plus")
                        .font(.title3)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .contentShape(.rect)
                }
                .buttonStyle(.plain)
                .aspectRatio(1, contentMode: .fit)
                .overlay { RoundedRectangle(cornerRadius: 12).strokeBorder(.secondary.opacity(0.35)) }
                .accessibilityLabel("新建即时贴")
                .disabled(library == nil || creating || !stickyGuidesReady)
            } card: { note, reorder, dragging in
                Color.clear.aspectRatio(1, contentMode: .fit)
                    .overlay {
                        if let editing = drafts.editors[note.id] {
                            ReaderStickyCard(editing: editing, autofocus: newStickyID == note.id,
                                             drafts: drafts, reorder: reorder, dragging: dragging,
                                             archive: { finishSticky(note.id, trash: false) },
                                             remove: { finishSticky(note.id, trash: true) })
                                .task { if newStickyID == note.id { newStickyID = nil } }
                        }
                    }
                    .task {
                        if drafts.editors[note.id] == nil, let library {
                            drafts.editors[note.id] = ReaderNoteEditing(note.current, library: library)
                        }
                    }
            }
            .padding(16)
        }
        .task(id: library != nil) { await prepareStickyGuides() }
        .alert("即时贴最多保留 \(ReaderLibrary.stickyLimit) 条", isPresented: $showingStickyLimit) {
            Button("知道了", role: .cancel) {}
        } message: {
            Text(ReaderLibrary.StickyLimitReached().localizedDescription)
        }
    }

    private func prepareStickyGuides() async {
        guard let library, !stickyGuidesReady else { return }
        let account = cloud.libraryRevision
        var guides: [(text: String, color: Int)] = []
        if showStickyInstructions {
            var lines = ["使用「即时贴」可以快速记下待办事项、列表或其他信息。"]
            #if os(macOS)
            lines.append("• 点击右上角的 ↗ 在桌面显示，用小窗上的 📌 切换置顶。")
            #endif
            lines.append("• 点击「…」里的「" + String(appLocalized: "Delete") + "」，将即时贴移入回收站。")
            lines.append("• 点击「…」里的「" + String(appLocalized: "Create Note") + "」，将内容保存为笔记。")
            guides.append((lines.joined(separator: "\n\n"), 1))
        }
        if showStickyOverview {
            var lines = ["「即时贴」与「笔记」的区别", "• 即时贴适合记录简短、临时的待办、闪念或其他信息。"]
            #if os(macOS)
            lines.append("• 将即时贴置顶到桌面，随时补充内容。")
            #endif
            lines.append("• 需要长期保存时，可以将即时贴转为笔记。")
            guides.append((lines.joined(separator: "\n\n"), 2))
        }
        do {
            let colors = try await library.installStickyGuides(guides)
            guard account == cloud.libraryRevision, !Task.isCancelled else { return }
            for (id, color) in colors {
                let key = "reader.sticky.color.\(id)"
                if UserDefaults.standard.object(forKey: key) == nil {
                    UserDefaults.standard.set(color, forKey: key)
                }
            }
            if colors.keys.contains(where: { inbox[$0] == nil }) {
                ReaderNoteEditing.didSave()
                await refresh()
            }
        } catch {
            guard account == cloud.libraryRevision, !Task.isCancelled else { return }
            self.error = error.localizedDescription
        }
        if !Task.isCancelled { stickyGuidesReady = true }
    }

    private func createSticky() {
        guard let library, !creating else { return }
        let account = cloud.libraryRevision
        creating = true
        Task {
            defer { creating = false }
            do {
                let revision = try await library.createStickyNote()
                guard account == cloud.libraryRevision else { return }
                newStickyID = revision.noteID
                ReaderNoteEditing.didSave()
                await refresh()
            } catch is ReaderLibrary.StickyLimitReached {
                guard account == cloud.libraryRevision else { return }
                showingStickyLimit = true
                await refresh()
            } catch {
                if account == cloud.libraryRevision { self.error = error.localizedDescription }
            }
        }
    }

    private func finishSticky(_ id: UUID, trash: Bool) {
        editOrganization { library in
            try await drafts.finishSticky(id, in: library, trash: trash)
            guard self.library === library else { return }
            if !trash { openRequestedNote(id) }
            NotificationCenter.default.post(name: .readerLibraryChanged, object: nil)
        }
    }

    private var newNoteButton: some View {
        HStack(spacing: 0) {
            Button {
                workspace?.showNotes()
                createNote()
            } label: {
                HStack(spacing: 10) {
                    Image(systemName: "plus")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(.white)
                        .frame(width: 32, height: 32)
                        .background(.green.gradient, in: Circle())
                        .accessibilityHidden(true)
                    Text("New Note")
                        .font(.body.weight(.medium))
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                }
                .padding(.horizontal, 4)
                .frame(maxWidth: .infinity, minHeight: 40, alignment: .leading)
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .disabled(library == nil || creating)
            .keyboardShortcut("n", modifiers: [.command, .shift])

            Divider()
            Menu {
                Group {
                    Button("Notebook", systemImage: "book.closed") {
                        notesExpanded = true
                        notebooksExpanded = true
                        sidebarCreation = .notebook
                    }
                    .disabled(library == nil)
                    Button("Tag", systemImage: "tag") {
                        notesExpanded = true
                        tagsExpanded = true
                        sidebarCreation = .tag
                    }
                    .disabled(library == nil)
                    if let workspace {
                        Divider()
                        Button("收藏夹", systemImage: "folder.badge.plus") {
                            sidebarCreation = nil
                            workspace.newCollection()
                        }
                        Divider()
                        workspace.libraryCreationItems
                    }
                }
                .labelStyle(.titleAndIcon)
            } label: {
                Image(systemName: "command")
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(creationMenuHovered ? Color.primary : Color.secondary)
                    .frame(width: 40, height: 40)
                    .background(.primary.opacity(creationMenuHovered ? 0.1 : 0))
                    .contentShape(.rect)
            }
            #if os(macOS)
            .menuStyle(.button)
            .menuIndicator(.hidden)
            #endif
            .buttonStyle(.plain)
            .fixedSize()
            .onHover { creationMenuHovered = $0 }
            .accessibilityLabel("More Creation Options")
        }
        .frame(height: 40)
        .clipShape(Capsule())
        .background(.primary.opacity(0.09), in: Capsule())
        .padding(10)
    }

    private var notesSyncStatus: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(syncStatus).lineLimit(2)
                Spacer(minLength: 4)
                if githubBinding != nil || markdownFolder != nil {
                    Menu("Sync Now", systemImage: "arrow.clockwise") {
                        if cloud.enabled {
                            Button("Sync iCloud Now", systemImage: "icloud", action: cloud.syncNow)
                                .disabled(cloud.isSyncing)
                        }
                        if githubBinding != nil {
                            Button("Sync GitHub Now", systemImage: "arrow.clockwise") {
                                Task { await synchronizeGitHub() }
                            }
                            .disabled(githubSyncing)
                        }
                        if markdownFolder != nil {
                            Button("Check for External Edits", systemImage: "folder") {
                                Task { await reconcileMarkdownFolder() }
                            }
                            .disabled(refreshingWorkspace)
                        }
                    }
                    .labelStyle(.iconOnly)
                } else if cloud.enabled {
                    Button { cloud.syncNow() } label: {
                        Label("Sync Now", systemImage: "arrow.clockwise").labelStyle(.iconOnly)
                    }
                    .disabled(cloud.isSyncing)
                }
            }
            if let githubStatus { Text(verbatim: githubStatus) }
            if let workspaceIssue { Text(verbatim: workspaceIssue).textSelection(.enabled) }
        }
        .font(.caption)
        .foregroundStyle(.secondary)
        .padding(10)
        .background(.bar)
    }

    private func openNotesTrash() {
        scope = .recentlyDeleted
        compactColumn = .content
        workspace?.showNotes()
    }

    @ViewBuilder
    private var archivedNotes: some View {
        let isTrash = scope == .recentlyDeleted
        let items = isTrash ? trashedNotes : recoveredDrafts
        if items.isEmpty {
            ContentUnavailableView(isTrash ? "No Notes in Trash" : "No Recovered Drafts",
                                   systemImage: isTrash ? "trash" : "note.text")
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            List(items) { note in
                ForEach(note.versions, id: \.id) { version in
                    HStack {
                        Button {
                            archivedNotePreview = ReaderCitedNote(revision: version, sourceBytes: 0..<version.source.count)
                        } label: {
                            noteRow(ReaderPersonalNote(id: note.id, versions: [version]))
                        }
                        .buttonStyle(.plain)
                        Spacer()
                        if isTrash {
                            Menu("Note Actions", systemImage: "ellipsis.circle") {
                                Button("Restore Note", systemImage: "arrow.uturn.backward") {
                                    editOrganization { try await $0.restoreTrashedPersonalNote(note.id) }
                                }
                                Button("Delete Permanently", systemImage: "trash", role: .destructive) {
                                    deletionRequest = note
                                }
                            }
                            .labelStyle(.iconOnly)
                        } else {
                            Button("Restore as New Note", systemImage: "arrow.uturn.backward") {
                                restoreDraft(version.id, from: note.id)
                            }
                            .labelStyle(.iconOnly)
                        }
                    }
                }
            }
            .listStyle(.plain)
        }
    }

    private var inboxFilters: some View {
        HStack {
            Picker("来源", selection: $origin) {
                Text("全部来源").tag(nil as ReaderDatabase.InboxItem.Origin?)
                Text("阅读摘录").tag(ReaderDatabase.InboxItem.Origin.reading)
                Text("即时贴").tag(ReaderDatabase.InboxItem.Origin.fleeting)
                Text("已有笔记").tag(ReaderDatabase.InboxItem.Origin.existing)
            }
            Picker("时间", selection: $recentDays) {
                Text("全部时间").tag(0)
                Text("最近 7 天").tag(7)
                Text("最近 30 天").tag(30)
            }
        }.labelsHidden().pickerStyle(.menu).padding(.horizontal, 10)
    }

    private var noteList: some View {
        let visible = visibleNotes
        let request = searchRequest(in: visible)
        let results = searchResults.flatMap { $0.request == request ? $0 : nil }
        let matches = request == nil ? visible : visible.filter { results?.hits[$0.id] != nil }
        let shown = scope == .inbox ? matches.sorted {
            (inbox[$0.id]?.captured ?? .distantPast) > (inbox[$1.id]?.captured ?? .distantPast)
        } : sort.ordered(matches)
        let pinned = shown.filter(\.isPinned)
        let unpinned = shown.filter { !$0.isPinned }
        return VStack(spacing: 0) {
            if selectingNotes {
                HStack(spacing: 10) {
                    let ids = Set(shown.map(\.id))
                    let all = !ids.isEmpty && selectedNotes == ids
                    Button(all ? "Deselect All" : "Select All") { selectedNotes = all ? [] : ids }
                        .disabled(ids.isEmpty || movingNotesToTrash)
                    Spacer()
                    Button("Move to Trash", systemImage: "trash", role: .destructive) {
                        trashSelection = shown.map(\.id).filter(selectedNotes.contains)
                    }
                    .labelStyle(.iconOnly)
                    .disabled(selectedNotes.isDisjoint(with: ids) || movingNotesToTrash)
                }
                .padding(10)
            }
            if scope == .inbox {
                Picker("处理状态", selection: $showingProcessed) {
                    Text("待处理").tag(false)
                    Text("已处理").tag(true)
                }
                .pickerStyle(.segmented).padding(.horizontal, 10)
                inboxFilters
            }
            if let selectedTagID, let tag = tags.first(where: { $0.id == selectedTagID }) {
                HStack {
                    Label(tag.name, systemImage: "tag").lineLimit(1)
                    Button("Clear Tag Filter", systemImage: "xmark.circle.fill") { self.selectedTagID = nil }
                        .labelStyle(.iconOnly)
                        .buttonStyle(.plain)
                    Spacer()
                }
                .font(.caption)
                .padding(.horizontal, 12)
                .padding(.bottom, 8)
            }
            Divider()
            if library == nil && error == nil {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let request, let failure = results?.failure {
                ContentUnavailableView {
                    Label("Could Not Search Notes", systemImage: "magnifyingglass")
                } description: {
                    Text(failure)
                } actions: {
                    Button("Retry") { Task { await search(request) } }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if request != nil && results == nil {
                ProgressView("Searching Notes").frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if shown.isEmpty {
                Group {
                    if request != nil {
                        ContentUnavailableView.search(text: query)
                    } else {
                        ContentUnavailableView(scope == .conflicts ? "No Conflicting Notes" : "No Notes",
                                               systemImage: "note.text")
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if grid {
                ScrollView {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 110), spacing: 8)], spacing: 8) {
                        ForEach(pinned + unpinned) { note in
                            VStack(alignment: .leading, spacing: 8) {
                                noteLinks(note, matches: results?.hits[note.id])
                            }
                            .padding(8)
                            .frame(maxWidth: .infinity, minHeight: 88, alignment: .topLeading)
                            .background(.quaternary, in: .rect(cornerRadius: 8))
                        }
                    }
                    .padding(8)
                }
            } else {
                List(selection: Binding(get: { selection }, set: { changeSelection($0) })) {
                    if !pinned.isEmpty {
                        Section("Pinned Notes") { ForEach(pinned) { noteLinks($0, matches: results?.hits[$0.id]) } }
                    }
                    if sort == .modified && scope != .inbox {
                        ForEach(noteMonths(unpinned)) { month in
                            Section {
                                ForEach(month.notes) { noteLinks($0, matches: results?.hits[$0.id]) }
                            } header: {
                                HStack {
                                    Text(month.id, format: .dateTime.month(.wide).year())
                                    Spacer()
                                    Text(month.notes.count, format: .number)
                                }
                                .font(.caption.weight(.semibold))
                            }
                        }
                    } else {
                        ForEach(unpinned) { noteLinks($0, matches: results?.hits[$0.id]) }
                    }
                }
                .listStyle(.plain)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    @ViewBuilder
    private func noteLinks(_ note: ReaderPersonalNote, matches: [ReaderNoteSearchHit]?) -> some View {
        if let matches, !selectingNotes {
            ForEach(matches) { hit in
                noteLink(note, hit: hit)
            }
        } else {
            noteLink(note, hit: matches?.first)
        }
    }

    private func noteLink(_ note: ReaderPersonalNote, hit: ReaderNoteSearchHit? = nil) -> some View {
        Group {
            if selectingNotes {
                let selected = selectedNotes.contains(note.id)
                Button {
                    if selected { selectedNotes.remove(note.id) } else { selectedNotes.insert(note.id) }
                } label: {
                    HStack(alignment: .top, spacing: 6) {
                        Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                            .foregroundStyle(selected ? Color.accentColor : .secondary)
                        noteRow(note, hit: hit)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(.rect)
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(selected ? .isSelected : [])
                .disabled(movingNotesToTrash)
            } else if hit != nil || grid {
                Button {
                    if let hit { openSearchHit(hit, in: note) }
                    else {
                        changeSelection(note.id)
                        if selection == note.id { compactColumn = .detail }
                    }
                } label: {
                    noteRow(note, hit: hit)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            } else if workspace != nil {
                ReaderWorkspaceSidebarRow(selected: selection == note.id, action: {
                    changeSelection(note.id)
                    if selection == note.id { compactColumn = .detail }
                }) {
                    noteRow(note)
                }
            } else {
                NavigationLink(value: note.id) { noteRow(note) }
            }
        }
        .contextMenu { if !selectingNotes { noteActions(note) } }
        #if os(iOS)
        .swipeActions(edge: .trailing, allowsFullSwipe: true) {
            if UIDevice.current.userInterfaceIdiom == .pad && !selectingNotes {
                deleteNoteButton(note)
            }
        }
        #endif
    }

    private func clearNoteSelection() {
        selectingNotes = false
        selectedNotes.removeAll()
        trashSelection = []
    }

    private func moveToTrash(_ ids: [UUID]) {
        guard !movingNotesToTrash, let library else { return }
        let account = cloud.libraryRevision
        movingNotesToTrash = true
        Task {
            defer { movingNotesToTrash = false }
            do {
                let scope = try await library.researchLocation().scope
                for id in ids { try await drafts.flushBeforeAppend(to: id) }
                guard account == cloud.libraryRevision else { return }
                try await library.trashPersonalNotes(ids, scope: scope)
                guard account == cloud.libraryRevision else { return }
                clearNoteSelection()
                ReaderNoteEditing.didSave()
                await refresh()
            } catch {
                if account == cloud.libraryRevision { self.error = error.localizedDescription }
            }
        }
    }

    private func prepareInbox(_ note: ReaderPersonalNote, kind: ReaderLibrary.InboxAction.Kind) {
        guard let library else { return }
        let account = cloud.libraryRevision
        Task {
            do {
                try await drafts.flushBeforeAppend(to: note.id)
                let current = try await library.personalNotes()
                guard account == cloud.libraryRevision else { return }
                guard let source = current.first(where: { $0.id == note.id }),
                      source.versions.count == 1, !source.current.isPrivate else { throw ReaderNoteError.versionsChanged }
                processing = .init(source: source.current, kind: kind, account: account, direct: inbox[note.id] == nil,
                                   targets: current.filter { $0.id != note.id && !$0.current.isPrivate })
            } catch {
                if account == cloud.libraryRevision { self.error = error.localizedDescription }
            }
        }
    }

    @ViewBuilder
    private func inboxActions(_ note: ReaderPersonalNote, item: ReaderDatabase.InboxItem) -> some View {
        if !item.processed {
            Button("写文献笔记…", systemImage: "book") { prepareInbox(note, kind: .literature) }
            Button("新建永久笔记…", systemImage: "lightbulb") { prepareInbox(note, kind: .permanent) }
            Button("关联已有笔记…", systemImage: "link") { prepareInbox(note, kind: .link) }
        }
        if let result = item.latestResult, notes.contains(where: { $0.id == result && !$0.current.isPrivate }) {
            Button("查看上次处理结果", systemImage: "arrow.up.right") { openRequestedNote(result) }
        }
        Button(item.processed ? "撤销处理" : "标为已处理", systemImage: item.processed ? "arrow.uturn.backward" : "checkmark.circle") {
            editOrganization { try await $0.setNoteInInbox(note.id, pending: item.processed) }
        }
    }

    @ViewBuilder
    private func noteActions(_ note: ReaderPersonalNote) -> some View {
        if !note.current.isPrivate {
            if let openPARA {
                Button("加入分组…", systemImage: "square.grid.2x2") { openPARA(.note(note.id)) }
                    .disabled(note.versions.count != 1)
            }
            if let item = inbox[note.id] {
                inboxActions(note, item: item)
            } else {
                Button("派生文献卡片…") { prepareInbox(note, kind: .literature) }
                Button("派生永久卡片…") { prepareInbox(note, kind: .permanent) }
                Button("关联并说明…") { prepareInbox(note, kind: .link) }
                Button("加入收件箱", systemImage: "tray.and.arrow.down") {
                    editOrganization { try await $0.setNoteInInbox(note.id, pending: true) }
                }
            }
        }
        Button(note.isPinned ? "Unpin Note" : "Pin Note", systemImage: note.isPinned ? "pin.slash" : "pin") {
            editOrganization { try await $0.setNotePinned(note.id, pinned: !note.isPinned) }
        }
        Menu("Tags", systemImage: "tag") {
            ForEach(tags) { tag in
                let attached = note.tagIDs.contains(tag.id)
                Button {
                    editOrganization { try await $0.setNoteTag(tag.id, on: note.id, attached: !attached) }
                } label: {
                    Label(tag.name, systemImage: attached ? "checkmark" : "tag")
                }
            }
            Button("New Tag", systemImage: "plus") { tagRequest = .init(noteID: note.id) }
        }
        Menu("Move to Notebook", systemImage: "folder") {
            ForEach(notebooks) { notebook in
                Button {
                    editOrganization { try await $0.moveNote(note.id, to: notebook.id) }
                } label: {
                    Label(notebook.name, systemImage: note.notebookID == notebook.id ? "checkmark" : "folder")
                }
                .disabled(note.notebookID == notebook.id)
            }
        }
        deleteNoteButton(note)
    }

    private func deleteNoteButton(_ note: ReaderPersonalNote) -> some View {
        Button("Delete", systemImage: "trash", role: .destructive) {
            editOrganization { library in
                try await drafts.flushBeforeAppend(to: note.id)
                try await library.trashPersonalNote(note.id)
            }
        }
    }

    private func noteRow(_ note: ReaderPersonalNote, hit: ReaderNoteSearchHit? = nil) -> some View {
        let tagNames = tags.filter { note.tagIDs.contains($0.id) }.map(\.name).joined(separator: " · ")
        let title = hit.map { $0.title.isEmpty ? String(appLocalized: "Untitled Note") : $0.title } ?? note.displayTitle
        return VStack(alignment: .leading, spacing: 5) {
            Text(title).font(.headline).lineLimit(2)
            if let hit {
                if hit.id.target != .title, !hit.snippet.isEmpty {
                    Text(hit.snippet).font(.subheadline).foregroundStyle(.secondary).lineLimit(2)
                }
            } else if !note.current.blocks.isEmpty {
                ReaderNoteListSummary(revision: note.current)
            }
            HStack(spacing: 8) {
                Text(note.current.modifiedAt, format: .dateTime.month().day().hour().minute())
                if note.versions.count > 1 {
                    Label("Multiple Versions", systemImage: "exclamationmark.circle")
                }
            }
            .font(.caption)
            .foregroundStyle(.secondary)
            if !tagNames.isEmpty {
                Label(tagNames, systemImage: "tag").font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
        }
        .padding(.vertical, 5)
    }

    private var syncStatus: String {
        if !cloud.enabled { return String(appLocalized: "iCloud Sync Off") }
        if cloud.isSyncing { return String(appLocalized: "Syncing with iCloud…") }
        if let status = cloud.status { return status }
        if pendingSync { return String(appLocalized: "Waiting to Sync") }
        return String(appLocalized: "iCloud Sync On")
    }

    private var visibleNotes: [ReaderPersonalNote] {
        notes.filter { note in
            switch scope {
            case .privateNotes: guard note.current.isPrivate else { return false }
            case .conflicts: guard note.versions.count > 1, !note.current.isPrivate else { return false }
            case .inbox:
                guard !note.current.isPrivate, let item = inbox[note.id], item.processed == showingProcessed,
                      origin == nil || item.origin == origin,
                      recentDays == 0 || item.captured >= Date.now.addingTimeInterval(-Double(recentDays) * 86400)
                else { return false }
            case .all, nil: guard !note.current.isPrivate, !isSticky(note) else { return false }
            case .notebook(let id): guard note.notebookID == id, !note.current.isPrivate, !isSticky(note) else { return false }
            case .stickies, .recentlyDeleted, .recoveredDrafts: return false
            }
            return selectedTagID.map(note.tagIDs.contains) ?? true
        }
    }

    private var searchRequest: SearchRequest? { searchRequest(in: visibleNotes) }

    private func searchRequest(in notes: @autoclosure () -> [ReaderPersonalNote]) -> SearchRequest? {
        let normalized = ReaderSearchText.normalize(query)
        guard library != nil, !normalized.isEmpty else { return nil }
        return .init(query: normalized, revisions: Set(notes().lazy.flatMap { $0.versions.lazy.map(\.id) }),
                     attachments: attachmentSearchRevisions)
    }

    private func search(_ request: SearchRequest?) async {
        guard let request, let library else {
            if !Task.isCancelled { searchResults = nil }
            return
        }
        let account = cloud.libraryRevision
        searchResults = nil
        do {
            let hits = try await library.searchPersonalNotes(request.query, visibleRevisions: request.revisions)
            guard !Task.isCancelled, account == cloud.libraryRevision, request == searchRequest else { return }
            searchResults = .init(request: request, hits: Dictionary(grouping: hits, by: \.noteID))
        } catch {
            guard !Task.isCancelled, account == cloud.libraryRevision, request == searchRequest else { return }
            searchResults = .init(request: request, failure: error.localizedDescription)
        }
    }

    private func openSearchHit(_ hit: ReaderNoteSearchHit, in note: ReaderPersonalNote) {
        guard let revision = note.versions.first(where: { $0.id == hit.id.revisionID }) else { return }
        changeSelection(note.id)
        guard let editing = drafts.editors[note.id] else { return }
        if let bytes = hit.sourceBytes(in: revision) {
            let passage = ReaderCitedNote(revision: revision, sourceBytes: bytes)
            if editing.hasEdits || editing.saving || passage.sourceRange.flatMap({
                ReaderMarkdownDocument(revision.markdown).visibleRange(overlapping: $0)
            }) == nil {
                savedSearchPassage = passage
            } else {
                editing.open(revision)
                searchFocus = passage
            }
        } else {
            editing.open(revision)
            searchFocus = nil
        }
        compactColumn = .detail
    }

    private func resolveNoteLink(_ link: ReaderNoteWikiLink.Match, markdown: String, from sourceID: UUID)
        -> (NoteLinkRequest, ReaderNoteWikiLink.Resolution, Bool)? {
        guard selection == sourceID, let source = notes.first(where: { $0.id == sourceID }),
              let editing = drafts.editors[sourceID], editing.markdown.utf8.elementsEqual(markdown.utf8),
              let resolution = link.resolve(from: source, revision: editing.base, markdown: markdown,
                                            notes: notes, notebooks: notebooks) else { return nil }
        let request = NoteLinkRequest(sourceID: sourceID, account: cloud.libraryRevision, markdown: markdown, sourceBytes: resolution.source)
        return (request, resolution, source.current.isPrivate)
    }

    private func openNoteLink(_ link: ReaderNoteWikiLink.Match, markdown: String, from sourceID: UUID) {
        guard let (request, resolution, _) = resolveNoteLink(link, markdown: markdown, from: sourceID) else { return }
        switch resolution.destinations.count {
        case 0:
            if resolution.alreadyBound, let editing = drafts.editors[sourceID],
               let previous = editing.base.linkBinding(at: request.sourceBytes, in: Data(markdown.utf8)) {
                let replacements = link.target.destinations(from: sourceID, isPrivate: editing.base.isPrivate,
                                                            notes: notes, notebooks: notebooks)
                if !replacements.isEmpty {
                    repairDestination = nil
                    noteLinkRepair = NoteLinkRepair(request: request, previous: previous, destinations: replacements)
                    return
                }
            }
            error = String(appLocalized: "The linked note or passage is unavailable. Check its name or anchor in Markdown.")
        case 1:
            openResolvedNoteLink(resolution.destinations[0], request: request, alreadyBound: resolution.alreadyBound)
        default:
            noteLinkChoice = NoteLinkChoice(request: request, destinations: resolution.destinations)
        }
    }

    private func previewNoteLink(_ link: ReaderNoteWikiLink.Match, markdown: String, from sourceID: UUID)
        -> ReaderNoteLinkPreviewPresentation? {
        guard let (request, resolution, isPrivate) = resolveNoteLink(link, markdown: markdown, from: sourceID) else { return nil }
        let preview = ReaderNoteLinkPreview(resolution: resolution, anchor: link.target.anchor, notes: notes, isPrivate: isPrivate)
        return .init(preview: preview) { destination in
            guard request.account == cloud.libraryRevision,
                  let (current, resolved, _) = resolveNoteLink(link, markdown: markdown, from: sourceID),
                  resolved.destinations.contains(destination) else {
                error = String(appLocalized: "The linked note changed. Open the link again.")
                return
            }
            openResolvedNoteLink(destination, request: current, alreadyBound: resolved.alreadyBound)
        }
    }

    private func openResolvedNoteLink(_ destination: ReaderNoteWikiLink.Destination,
                                      request: NoteLinkRequest, alreadyBound: Bool) {
        if alreadyBound { followNoteLink(destination, request: request) }
        else { confirmNoteLink(destination, request: request) }
    }

    private func confirmNoteLink(_ destination: ReaderNoteWikiLink.Destination, request: NoteLinkRequest,
                                 replacingUnavailable previous: ReaderNoteLinkBinding? = nil) {
        guard request.account == cloud.libraryRevision, selection == request.sourceID,
              let editing = drafts.editors[request.sourceID],
              let target = notes.first(where: { $0.id == destination.noteID }),
              let binding = ReaderNoteLinkBinding(source: request.sourceBytes, destination: destination, revision: target.current) else {
            error = String(appLocalized: "The linked note changed. Open the link again.")
            return
        }
        Task {
            do {
                let confirmed: ReaderNoteRevision
                if let previous {
                    confirmed = try await editing.repairLink(binding, replacing: previous, in: request.markdown,
                                                             targetRevision: destination.id.revision)
                } else {
                    confirmed = try await editing.confirmLink(binding, in: request.markdown, targetRevision: destination.id.revision)
                }
                guard request.account == cloud.libraryRevision, selection == request.sourceID else { return }
                followNoteLink(destination, request: request, confirmedSource: confirmed)
            } catch {
                if request.account == cloud.libraryRevision, selection == request.sourceID { self.error = error.localizedDescription }
            }
        }
    }

    private func followNoteLink(_ destination: ReaderNoteWikiLink.Destination, request: NoteLinkRequest,
                                confirmedSource: ReaderNoteRevision? = nil) {
        guard request.account == cloud.libraryRevision, selection == request.sourceID,
              let source = notes.first(where: { $0.id == request.sourceID }),
              let note = notes.first(where: { $0.id == destination.noteID }),
              note.current.isPrivate == source.current.isPrivate else {
            error = String(appLocalized: "The linked note changed. Open the link again.")
            return
        }
        let revision = note.id == request.sourceID ? confirmedSource ?? note.current : note.current
        guard revision.id == destination.id.revision || (confirmedSource?.id == revision.id
            && revision.parents.contains(destination.id.revision)) else {
            error = String(appLocalized: "The linked note changed. Open the link again.")
            return
        }
        showLinkedNote(note, revision: revision, at: destination.id.sourceBytes)
    }

    private func openEmbeddedNote(_ destination: ReaderNoteWikiLink.Destination, from id: UUID) {
        guard selection == id, let source = notes.first(where: { $0.id == id }),
              let target = notes.first(where: { $0.id == destination.noteID }), target.current.id == destination.id.revision,
              source.current.isPrivate == target.current.isPrivate else {
            error = ReaderNoteError.versionsChanged.localizedDescription
            return
        }
        showLinkedNote(target, revision: target.current, at: destination.id.sourceBytes)
    }

    private func showLinkedNote(_ note: ReaderPersonalNote, revision: ReaderNoteRevision, at range: Range<Int>?) {
        openRequestedNote(note.id)
        guard let editing = drafts.editors[note.id] else { return }
        if !editing.hasEdits, !editing.saving, editing.base.id != revision.id { editing.open(revision) }
        let passage = ReaderCitedNote(revision: revision, sourceBytes: range ?? 0..<0)
        if range != nil, (editing.hasEdits || editing.saving || passage.sourceRange.flatMap({
            ReaderMarkdownDocument(revision.markdown).visibleRange(overlapping: $0)
        }) == nil) {
            savedSearchPassage = passage
        } else {
            searchFocus = passage
        }
    }

    private func openIndexedLink(_ link: ReaderNoteLinks.Outgoing) {
        if link.destinations.isEmpty {
            openLinkPassage(link.passage)
            return
        }
        guard let editor = drafts.editors[link.passage.noteID], editor.base.id == link.passage.id.revision,
              !editor.hasEdits, !editor.saving,
              let match = ReaderNoteWikiLink.matches(in: ReaderMarkdownDocument(editor.markdown),
                                                     excludingAIAnswerRanges: editor.base.aiAnswerBlocks?.map(\.noteBytes) ?? []).first(where: {
                  $0.sourceBytes(in: editor.markdown) == link.passage.id.range
              }) else {
            error = ReaderNoteError.versionsChanged.localizedDescription
            return
        }
        if horizontalSizeClass == .compact { showsInspector = false }
        openNoteLink(match, markdown: editor.markdown, from: link.passage.noteID)
    }

    private func openLinkPassage(_ link: ReaderNoteLinks.Passage) {
        guard let note = notes.first(where: { $0.id == link.noteID }), note.current.id == link.id.revision else {
            error = ReaderNoteError.versionsChanged.localizedDescription
            return
        }
        openRequestedNote(note.id)
        guard let editing = drafts.editors[note.id] else { return }
        if horizontalSizeClass == .compact { showsInspector = false }
        let passage = ReaderCitedNote(revision: note.current, sourceBytes: link.id.range)
        if editing.hasEdits || editing.saving || passage.sourceRange.flatMap({
            ReaderMarkdownDocument(note.current.markdown).visibleRange(overlapping: $0)
        }) == nil {
            savedSearchPassage = passage
        } else {
            if editing.base.id != note.current.id { editing.open(note.current) }
            searchFocus = passage
        }
    }

    private func linkMention(_ mention: ReaderNoteLinks.Mention, to destination: ReaderNoteWikiLink.Destination) async throws {
        guard let library, let source = notes.first(where: { $0.id == mention.passage.noteID }),
              source.current.id == mention.passage.id.revision else { throw ReaderNoteError.versionsChanged }
        let account = cloud.libraryRevision
        let editor = drafts.editors[source.id] ?? ReaderNoteEditing(source.current, library: library)
        drafts.editors[source.id] = editor
        try await editor.linkMention(mention.passage, to: destination)
        if account == cloud.libraryRevision { await refresh() }
    }

    private var selectedNotebook: UUID? {
        if case .notebook(let id) = scope { return id }
        return nil
    }

    private var scopeTitle: String {
        if let selectedNotebook, let notebook = notebooks.first(where: { $0.id == selectedNotebook }) { return notebook.name }
        switch scope ?? .all {
        case .all: return String(appLocalized: "All Notes")
        case .stickies: return stickyBoardTitle
        case .inbox: return "收件箱"
        case .conflicts: return String(appLocalized: "Multiple Versions")
        case .privateNotes: return String(appLocalized: "Private Notes")
        case .notebook: return String(appLocalized: "Notebook")
        case .recentlyDeleted: return String(appLocalized: "Trash")
        case .recoveredDrafts: return String(appLocalized: "Recovered Drafts")
        }
    }

    private func restoreDraft(_ revision: UUID, from note: UUID) {
        guard let library else { return }
        let account = cloud.libraryRevision
        Task {
            do {
                let recovered = try await library.restorePersonalNoteDraft(revision, from: note)
                guard account == cloud.libraryRevision else { return }
                requestedNote = recovered
                ReaderNoteEditing.didSave()
                await refresh()
            } catch {
                if account == cloud.libraryRevision { self.error = error.localizedDescription }
            }
        }
    }

    private func updateNotebook(_ action: ReaderNotebookEditor.Action) async throws {
        guard let library else { throw ReaderNotebookError.unavailable }
        let account = cloud.libraryRevision
        var showNotebook: UUID?
        switch action {
        case .create(let name):
            let notebook = try await library.createNotebook(name)
            showNotebook = notebook.id
        case .rename(let id, let title):
            try await library.renameNotebook(id, title: title)
        case .delete(let id, let destination):
            try await library.deleteNotebook(id, movingNotesTo: destination)
            if selectedNotebook == id { showNotebook = destination }
        }
        guard account == cloud.libraryRevision else { throw ReaderFailure.cloudAccountChanged }
        ReaderNoteEditing.didSave()
        await refresh()
        guard account == cloud.libraryRevision else { throw ReaderFailure.cloudAccountChanged }
        if let showNotebook {
            query = ""
            scope = .notebook(showNotebook)
            compactColumn = .content
        }
    }

    private func updateTag(_ action: ReaderNoteTagEditor.Action) async throws {
        guard let library else { throw ReaderNoteTagError.unavailable }
        let account = cloud.libraryRevision
        switch action {
        case .create(let name, let noteID): _ = try await library.createNoteTag(name, attachingTo: noteID)
        case .rename(let id, let name): try await library.renameNoteTag(id, title: name)
        case .delete(let id): try await library.deleteNoteTag(id)
        }
        guard account == cloud.libraryRevision else { throw ReaderFailure.cloudAccountChanged }
        ReaderNoteEditing.didSave()
        await refresh()
    }

    private func editOrganization(_ change: @escaping @MainActor (ReaderLibrary) async throws -> Void) {
        guard let library else { return }
        let account = cloud.libraryRevision
        Task {
            do {
                try await change(library)
                guard account == cloud.libraryRevision else { return }
                ReaderNoteEditing.didSave()
                await refresh()
                if let selection, !isShowingNoteTab, !visibleNotes.contains(where: { $0.id == selection }) {
                    changeSelection(nil)
                }
            } catch {
                if account == cloud.libraryRevision { self.error = error.localizedDescription }
            }
        }
    }

    @ViewBuilder
    private func editor(for id: UUID) -> some View {
        if let editing = drafts.editors[id], let note = notes.first(where: { $0.id == id }) {
            ReaderNoteEditor(showsInspector: $showsInspector,
                             showsInspectorButton: workspace == nil || isShowingNoteTab,
                             compactToolbar: compactEditorToolbar,
                             editing: editing, versions: note.versions, searchFocus: searchFocus,
                             drafts: drafts, returnedPosition: $returnedPosition,
                             openNoteLink: { openNoteLink($0, markdown: $1, from: id) },
                             previewNoteLink: { previewNoteLink($0, markdown: $1, from: id) },
                             openEmbeddedNote: { openEmbeddedNote($0, from: id) }, linkNotes: notes, notebooks: notebooks,
                             networkLibrary: library, noteLinksRevision: noteLinksRevision, openGraph: {
                                 graphRequest = .init(isPrivate: note.current.isPrivate, focus: id)
                             },
                             markdownFolder: note.current.isPrivate ? nil : markdownFolder,
                             gitLibrary: library, githubBinding: githubBinding, gitSync: cloud.progressRevision)
            .id(id)
            .safeAreaInset(edge: .bottom) {
                if let item = inbox[id], !note.current.isPrivate {
                    HStack {
                        Label(item.processed ? "已处理" : "收件箱", systemImage: "tray").foregroundStyle(.secondary)
                        Spacer()
                        Menu("处理笔记") {
                            inboxActions(note, item: item)
                            if let openPARA {
                                Button("加入分组…", systemImage: "square.grid.2x2") { openPARA(.note(id)) }
                                    .disabled(note.versions.count != 1)
                            }
                        }.fixedSize()
                    }.padding(8).background(.bar)
                }
            }
        } else {
            ContentUnavailableView("Select a Note", systemImage: "note.text")
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func openLibrary() async {
        let account = cloud.libraryRevision
        do {
            let library = try await ReaderLibrary.shared.currentLibrary()
            guard !Task.isCancelled, account == cloud.libraryRevision else { return }
            self.library = library
            await readGitHubBinding()
            await readMarkdownFolder()
            if notesAreActive && markdownFolder != nil { await reconcileMarkdownFolder() }
            await refresh()
        } catch {
            self.error = error.localizedDescription
        }
    }

    private func readGitHubBinding() async {
        guard let library else { return }
        let account = cloud.libraryRevision
        do {
            let binding = try await library.githubNotesBinding()
            guard !Task.isCancelled, account == cloud.libraryRevision, githubBinding != binding else { return }
            githubBinding = binding
            githubStatus = nil
            lastGitHubSync = .distantPast
        } catch {
            guard !Task.isCancelled, account == cloud.libraryRevision else { return }
            githubStatus = error.localizedDescription
        }
    }

    private func synchronizeGitHub() async {
        guard let library, let binding = githubBinding, !githubSyncing else { return }
        githubSyncing = true
        defer {
            githubSyncing = false
            if githubBinding == binding { lastGitHubSync = .now }
        }
        let account = cloud.libraryRevision
        githubStatus = String(appLocalized: "Syncing GitHub…")
        do {
            if let selection, let editor = drafts.editors[selection] { try await editor.flushForSync() }
            if markdownFolder != nil { await reconcileMarkdownFolder() }
            try Task.checkCancellation()
            guard account == cloud.libraryRevision, githubBinding == binding else { return }
            let token = try ChatSecrets.read(binding.credentialAccount)
            let key = try ReaderGitHubNotesClient.privateKey(ChatSecrets.read(binding.privateKeyAccount))
            let client = ReaderGitHubNotesClient(binding: binding, token: token)
            let fingerprints = try await library.gitHubFingerprints(for: binding)
            let head = try await client.head()
            let snapshot = try await client.snapshot(at: head, known: fingerprints, key: key)
            try Task.checkCancellation()
            guard account == cloud.libraryRevision, githubBinding == binding else { return }
            let plan = try await library.prepareGitHubNotes(snapshot, binding: binding, canEncrypt: key != nil)
            if !snapshot.notes.isEmpty {
                cloud.requestSync()
                await refresh()
            }
            var uploaded = 0
            if !plan.uploads.isEmpty {
                let objectFormat = try await client.objectFormat()
                var parent = snapshot.head
                for start in stride(from: 0, to: plan.uploads.count, by: 4) {
                    try Task.checkCancellation()
                    guard account == cloud.libraryRevision, githubBinding == binding else { return }
                    let batch = try plan.uploads[start..<min(start + 4, plan.uploads.count)].map {
                        try ReaderGitHubNotesClient.publication($0, key: key, objectFormat: objectFormat)
                    }
                    parent = try await client.push(batch, expecting: parent)
                    try await library.confirmGitHubNotes(batch, commit: parent, binding: binding)
                    cloud.requestSync()
                    uploaded += batch.count
                }
            }
            guard account == cloud.libraryRevision, githubBinding == binding else { return }
            githubStatus = String(appLocalized: "GitHub · \(plan.imported) received, \(uploaded) sent, \(plan.conflicts) conflicts, \(plan.skipped) skipped")
        } catch is CancellationError {
            githubStatus = nil
        } catch {
            guard account == cloud.libraryRevision, githubBinding == binding else { return }
            githubStatus = error.localizedDescription
        }
    }

    private func readMarkdownFolder() async {
        guard let library else { return }
        let account = cloud.libraryRevision
        do {
            let folder = try await library.markdownWorkspaceFolder()
            guard !Task.isCancelled, account == cloud.libraryRevision else { return }
            if markdownFolder != folder { workspaceIssue = nil }
            markdownFolder = folder
        } catch {
            guard !Task.isCancelled, account == cloud.libraryRevision else { return }
            markdownFolder = nil
            workspaceIssue = error.localizedDescription
        }
    }

    private func reconcileMarkdownFolder() async {
        guard let library, !refreshingWorkspace else { return }
        let account = cloud.libraryRevision
        refreshingWorkspace = true
        defer { refreshingWorkspace = false }
        do {
            let result = try await library.reconcileMarkdownWorkspace()
            guard account == cloud.libraryRevision, !Task.isCancelled else { return }
            workspaceIssue = result.issue
            if result.addedRevisions {
                await refresh()
                cloud.requestSync()
            }
        } catch is CancellationError {
            return
        } catch {
            guard account == cloud.libraryRevision, !Task.isCancelled else { return }
            workspaceIssue = error.localizedDescription
        }
    }

    private func refresh() async {
        guard let library else { return }
        let request = UUID()
        let account = cloud.libraryRevision
        readRequest = request
        do {
            let shelf = try await library.personalNoteShelf()
            let captures = try await library.noteInbox()
            let pending = try await library.hasPendingPersonalNoteChanges()
            guard !Task.isCancelled, request == readRequest, account == cloud.libraryRevision else { return }
            notes = shelf.notes
            inbox = captures
            #if os(macOS)
            drafts.stickyWindows.close(except: Set(stickyNotes.map(\.id)))
            #endif
            trashedNotes = shelf.trashed
            recoveredDrafts = shelf.recoveries
            notebooks = shelf.notebooks
            tags = shelf.tags
            attachmentSearchRevisions = shelf.attachmentRevisions
            noteLinksRevision = UUID()
            if let selectedNotebook, !notebooks.contains(where: { $0.id == selectedNotebook }) { scope = .all }
            if let selectedTagID, !tags.contains(where: { $0.id == selectedTagID }) { self.selectedTagID = nil }
            pendingSync = pending
            for note in notes { drafts.editors[note.id]?.receive(note) }
            let availableNoteIDs = Set(notes.map(\.id))
            drafts.stopReading(except: availableNoteIDs)
            workspace?.didRefreshNotes(notes)
            if let selection, !availableNoteIDs.contains(selection) {
                changeSelection(nil)
                compactColumn = .content
            }
            if let requestedNote {
                positionToReturn = nil
                openRequestedNote(requestedNote)
            } else if case .note(let id) = workspace?.tab {
                if selection != id { openRequestedNote(id, opensTab: false) }
            } else if let position = positionToReturn, selection == nil {
                positionToReturn = nil
                openRequestedNote(position.noteID, opensTab: false)
                if selection == position.noteID { returnedPosition = position }
            }
        } catch {
            guard request == readRequest, account == cloud.libraryRevision else { return }
            self.error = error.localizedDescription
        }
    }

    private func changeSelection(_ id: UUID?, opensTab: Bool = true) {
        guard selection != id else { return }
        if let selection {
            drafts.rememberOpenNote(selection)
            drafts.editors[selection]?.flush()
        }
        searchFocus = nil
        returnedPosition = nil
        if let id, drafts.editors[id] == nil {
            guard let library, let note = notes.first(where: { $0.id == id }) else { return }
            drafts.editors[id] = ReaderNoteEditing(note.current, library: library)
        }
        selection = id
        if opensTab, let id, let note = notes.first(where: { $0.id == id }) {
            workspace?.didOpenNote(note)
        }
    }

    private func restoreSelectedTab() {
        switch workspace?.tab {
        case .note(let id):
            positionToReturn = nil
            if selection != id { openRequestedNote(id, opensTab: false) }
        case .newTab:
            positionToReturn = nil
            changeSelection(nil)
            compactColumn = .content
        case .library:
            changeSelection(nil)
            if let position = drafts.takeReturnPosition() {
                openRequestedNote(position.noteID, opensTab: false)
                if selection == position.noteID { returnedPosition = position }
                else { positionToReturn = position }
            }
        case .book, nil:
            break
        }
    }

    private func openRequestedNote(_ id: UUID, opensTab: Bool = true) {
        guard let note = notes.first(where: { $0.id == id }) else { return }
        query = ""
        if let selectedTagID, !note.tagIDs.contains(selectedTagID) { self.selectedTagID = nil }
        scope = note.current.isPrivate ? .privateNotes : .all
        changeSelection(id, opensTab: opensTab)
        compactColumn = .detail
        requestedNote = nil
    }

    private func createNote(title: String = "", source: Data = Data(), privateNote: Bool? = nil) {
        guard let library, !creating else { return }
        let isPrivate = privateNote ?? (scope == .privateNotes)
        let notebookID = selectedNotebook ?? ReaderNotebook.defaultID
        let tagID = selectedTagID
        let account = cloud.libraryRevision
        creating = true
        Task {
            defer { creating = false }
            do {
                let revision = try await library.savePersonalNote(noteID: UUID(), revisionID: UUID(), baseID: nil,
                                                                  title: title, source: source, privateNote: isPrivate,
                                                                  notebookID: notebookID, tagID: tagID)
                ReaderNoteEditing.didSave()
                guard account == cloud.libraryRevision else { return }
                let note = ReaderPersonalNote(id: revision.noteID, versions: [revision], notebookID: notebookID,
                                              tagIDs: Set(tagID.map { [$0] } ?? []))
                if !notes.contains(where: { $0.id == note.id }) { notes.insert(note, at: 0) }
                if isPrivate { scope = .privateNotes }
                else if selectedNotebook != notebookID { scope = .all }
                query = ""
                changeSelection(note.id)
                compactColumn = .detail
            } catch {
                guard account == cloud.libraryRevision else { return }
                self.error = error.localizedDescription
            }
        }
    }
}

private struct ReaderInboxEditor: View {
    typealias Action = ReaderLibrary.InboxAction
    struct Request: Identifiable {
        let id = UUID()
        let source: ReaderNoteRevision
        let kind: Action.Kind
        let account: UUID
        let direct: Bool
        let targets: [ReaderPersonalNote]
    }

    let request: Request
    let library: ReaderLibrary
    let drafts: ReaderNoteDrafts
    let saved: (UUID) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var title = ""
    @State private var markdown = ""
    @State private var targetID: UUID?
    @State private var excerptID: UUID?
    @State private var bold = ""
    @State private var highlight = ""
    @State private var summary = ""
    @State private var usage = ""
    @State private var saving = false
    @State private var issue: String?
    private let cloud = ReaderCloudController.shared

    private var target: ReaderNoteRevision? {
        request.targets.first { $0.id == targetID }?.current
    }

    private var heading: String {
        switch request.kind {
        case .literature: "写文献笔记"
        case .permanent: "新建永久笔记"
        case .link: "关联已有笔记"
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(verbatim: heading).font(.title2.bold())
            Text(verbatim: request.source.title).font(.headline).lineLimit(2)
            if let excerpts = request.source.excerpts, !excerpts.isEmpty {
                Picker("原文", selection: $excerptID) {
                    ForEach(excerpts) { excerpt in
                        Text("\(excerpt.draft.bookTitle) · \(excerpt.draft.target.label)").tag(Optional(excerpt.id))
                    }
                    Text("仅关联来源笔记").tag(nil as UUID?)
                }
            }
            if let excerpt = request.source.excerpts?.first(where: { $0.id == excerptID }) {
                preview(excerpt.draft.quote.isEmpty ? "仅保留原文位置" : excerpt.draft.quote)
            } else {
                preview(request.source.markdown)
            }
            if request.kind == .link {
                ReaderNoteDestinationPicker(notes: request.targets, selection: $targetID)
                Text("在所选笔记末尾追加来源链接和选定的摘录。").font(.caption)
                TextField("关联说明", text: $markdown, axis: .vertical)
            } else {
                TextField(request.kind == .permanent ? "核心观点（作为标题）" : "标题", text: $title)
                    .textFieldStyle(.roundedBorder)
                DisclosureGroup("渐进式提炼") {
                    TextField("加粗原句", text: $bold)
                    TextField("重点短语", text: $highlight)
                    TextField("个人摘要", text: $summary, axis: .vertical)
                    TextField("用途标签", text: $usage)
                }
                Text("正文会保留来源链接和选定的摘录。可按需编辑以下 Markdown 模板。")
                    .font(.caption).foregroundStyle(.secondary)
                TextEditor(text: $markdown).frame(minHeight: 115, idealHeight: 180)
            }
            if let issue { Text(verbatim: issue).foregroundStyle(.orange) }
            HStack {
                Button("稍后处理") { dismiss() }
                Spacer()
                Button(request.direct ? "保存" : "保存并完成处理") { save() }
                    .buttonStyle(.borderedProminent)
                    .disabled(request.kind == .link ? target == nil : title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .disabled(saving)
        .padding()
        .frame(idealWidth: 520)
        .interactiveDismissDisabled(saving)
        .onAppear {
            title = request.kind == .literature ? request.source.title : ""
            markdown = request.kind.template
            excerptID = request.source.excerpts?.first?.id
        }
        .onChange(of: cloud.libraryRevision) { dismiss() }
    }

    private func preview(_ text: String) -> some View {
        ScrollView {
            Text(verbatim: text).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
        }.frame(minHeight: 50, idealHeight: 80, maxHeight: 110)
    }

    private func save() {
        guard !saving, request.account == cloud.libraryRevision else { return }
        let destination = target
        let quote = request.source.excerpts?.first { $0.id == excerptID }?.draft.quote ?? request.source.markdown
        guard (bold.isEmpty || quote.contains(bold)), (highlight.isEmpty || (bold.isEmpty ? quote : bold).contains(highlight))
        else { issue = "加粗句须来自原文，重点须来自加粗句或原文。"; return }
        let layers = [bold.isEmpty ? "" : "**\(bold)**", highlight.isEmpty ? "" : "重点 · \(highlight)",
                      summary.isEmpty ? "" : "个人摘要 · \(summary)", usage.isEmpty ? "" : "用途 · \(usage)", markdown]
        let action = Action(operation: request.id, sourceRevision: request.source.id, excerptID: excerptID,
                            kind: request.kind, title: title, body: layers.filter { !$0.isEmpty }.joined(separator: "\n\n"), targetRevision: destination?.id, direct: request.direct ? true : nil)
        saving = true
        Task {
            defer { saving = false }
            do {
                try await drafts.flushBeforeAppend(to: request.source.noteID)
                if let destination { try await drafts.flushBeforeAppend(to: destination.noteID) }
                guard request.account == cloud.libraryRevision else { return }
                let result = try await library.processInbox(action)
                guard request.account == cloud.libraryRevision else { return }
                drafts.didSaveNote()
                dismiss()
                saved(result.noteID)
            } catch ReaderNoteError.versionsChanged {
                issue = "来源、目标或处理状态已变化。请保留输入内容，关闭后重新核对最新版本。"
            } catch { issue = error.localizedDescription }
        }
    }
}

#if os(macOS)
@MainActor
@Observable
private final class ReaderStickyWindows: NSObject, NSWindowDelegate {
    private var panels: [UUID: NSPanel] = [:]

    private var floating: Set<UUID> = []
    // Keep the original key so desktop windows from earlier versions still reopen.
    private let desktopIDsKey = "reader.sticky.pinnedIDs"
    var savedIDs: Set<UUID> {
        Set((UserDefaults.standard.stringArray(forKey: desktopIDsKey) ?? []).compactMap(UUID.init(uuidString:)))
    }

    private func remember(_ id: UUID, onDesktop: Bool) {
        var ids = savedIDs
        if onDesktop { ids.insert(id) } else { ids.remove(id) }
        UserDefaults.standard.set(ids.map(\.uuidString), forKey: desktopIDsKey)
    }

    private struct Placement: Codable {
        var frame: CGRect
        let screenFrame: CGRect?
        let display: UUID?
        let pinned: Bool? // Older placements were always pinned.

        static func displayID(_ screen: NSScreen) -> UUID? {
            guard let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber,
                  let uuid = CGDisplayCreateUUIDFromDisplayID(number.uint32Value)?.takeRetainedValue() else { return nil }
            return UUID(uuidString: CFUUIDCreateString(nil, uuid) as String)
        }

        @MainActor
        var restoredFrame: CGRect? {
            guard !frame.isEmpty, !frame.isInfinite, !frame.isNull else { return nil }
            let original = display.flatMap { id in NSScreen.screens.first { Self.displayID($0) == id } }
            var rect = frame
            if let original, let screenFrame {
                rect = rect.offsetBy(dx: original.frame.minX - screenFrame.minX,
                                     dy: original.frame.maxY - screenFrame.maxY)
            }
            let screens = NSScreen.screens
            if screens.contains(where: { $0.visibleFrame.contains(rect) }) { return rect }
            let center = CGPoint(x: rect.midX, y: rect.midY)
            guard let bounds = (original ?? screens.first { $0.frame.contains(center) } ?? NSScreen.main)?.visibleFrame else {
                return nil
            }
            rect.size.width = min(rect.width, bounds.width)
            rect.size.height = min(rect.height, bounds.height)
            rect.origin.x = min(max(rect.minX, bounds.minX), bounds.maxX - rect.width)
            rect.origin.y = min(max(rect.minY, bounds.minY), bounds.maxY - rect.height)
            return rect
        }
    }

    private func frameName(_ id: UUID) -> String { "reader.sticky.frame.\(id.uuidString)" }

    private func save(_ panel: NSPanel, id: UUID) {
        let placement = Placement(frame: panel.frame, screenFrame: panel.screen?.frame,
                                  display: panel.screen.flatMap(Placement.displayID), pinned: isPinned(id))
        if let data = try? JSONEncoder().encode(placement) {
            UserDefaults.standard.set(data, forKey: frameName(id))
        }
    }

    func isVisible(_ id: UUID) -> Bool { panels[id] != nil }

    func togglePin(_ id: UUID) {
        guard let panel = panels[id] else { return }
        floating.formSymmetricDifference([id])
        let pinned = floating.contains(id)
        panel.level = pinned ? .floating : .normal
        save(panel, id: id)
    }

    func show(_ card: ReaderStickyCard, restoring: Bool) {
        let id = card.editing.base.noteID
        if let panel = panels[id] {
            if !restoring { panel.makeKeyAndOrderFront(nil) }
            return
        }
        let placement = UserDefaults.standard.data(forKey: frameName(id)).flatMap {
            try? JSONDecoder().decode(Placement.self, from: $0)
        }
        if !restoring { remember(id, onDesktop: true) }
        let pinned = placement?.pinned ?? true
        if pinned { floating.insert(id) }
        let panel = NSPanel(contentRect: CGRect(x: 0, y: 0, width: 310, height: 310),
                            styleMask: [.titled, .closable, .utilityWindow],
                            backing: .buffered, defer: false)
        panel.isReleasedWhenClosed = false
        panel.title = String(appLocalized: "即时贴")
        panel.level = pinned ? .floating : .normal
        if let closeButton = panel.standardWindowButton(.closeButton) {
            closeButton.target = self
            closeButton.action = #selector(closeFromDesktop(_:))
        }
        panel.hidesOnDeactivate = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.titleVisibility = .hidden
        panel.titlebarAppearsTransparent = true
        panel.appearance = NSAppearance(named: .aqua)
        panels[id] = panel
        updateTitleBar(id, color: card.paperColor)
        let accessory = NSTitlebarAccessoryViewController()
        accessory.layoutAttribute = .right
        let controls = NSHostingView(rootView: titleControls(for: card).appInterfaceLocale())
        controls.frame.size = controls.fittingSize
        accessory.view = controls
        panel.addTitlebarAccessoryViewController(accessory)
        panel.contentView = NSHostingView(rootView: card.environment(\.readerDesktopSticky, true)
            .appInterfaceLocale { [weak panel] _ in
                panel?.title = String(appLocalized: "即时贴")
            })
        panel.isRestorable = false
        if let frame = placement?.restoredFrame {
            panel.setFrame(frame, display: false)
        } else {
            panel.center()
            let offset = CGFloat(panels.count % 6) * 24
            panel.setFrameOrigin(CGPoint(x: panel.frame.minX + offset, y: panel.frame.minY - offset))
        }
        let desiredFrame = panel.frame
        panel.minSize = desiredFrame.size
        panel.maxSize = desiredFrame.size
        if restoring { panel.orderFront(nil) }
        else { panel.makeKeyAndOrderFront(nil) }
        // AppKit can shift a panel during its first orderFront, especially across displays.
        if panel.frame != desiredFrame { panel.setFrame(desiredFrame, display: true) }
        panel.delegate = self
        save(panel, id: id)
    }

    func updateTitleBar(_ id: UUID, color: Color) {
        let paper = NSColor(color)
        panels[id]?.backgroundColor = paper.blended(withFraction: 0.10, of: .black) ?? paper
    }

    private func titleControls(for card: ReaderStickyCard) -> some View {
        let id = card.editing.base.noteID
        return HStack(spacing: 4) {
            ReaderStickyPin(windows: self, id: id)
            card.moreMenu
        }
        .font(.system(size: 13))
        .labelStyle(.iconOnly)
        .menuStyle(.button)
        .menuIndicator(.hidden)
        .buttonStyle(ReaderStickyToolStyle(size: 22))
        .padding(.trailing, 8)
        .frame(height: 22)
    }

    func isPinned(_ id: UUID) -> Bool { floating.contains(id) }

    func removeFromDesktop(_ id: UUID) {
        remember(id, onDesktop: false)
        panels[id]?.close()
    }

    func close(except active: Set<UUID>) {
        for id in panels.keys where !active.contains(id) { removeFromDesktop(id) }
    }

    // Account changes and workspace teardown close the windows without unpinning.
    func suspend() {
        for panel in panels.values { panel.close() }
    }

    @objc private func closeFromDesktop(_ sender: NSButton) {
        guard let id = panels.first(where: { $0.value === sender.window })?.key else { return }
        removeFromDesktop(id)
    }

    private func saveFrame(_ notification: Notification) {
        guard let panel = notification.object as? NSPanel,
              let id = panels.first(where: { $0.value === panel })?.key else { return }
        save(panel, id: id)
    }

    func windowDidMove(_ notification: Notification) { saveFrame(notification) }
    func windowDidResize(_ notification: Notification) { saveFrame(notification) }

    func windowWillClose(_ notification: Notification) {
        guard let panel = notification.object as? NSPanel,
              let id = panels.first(where: { $0.value === panel })?.key else { return }
        save(panel, id: id)
        panels.removeValue(forKey: id)
        floating.remove(id)
        panel.contentView = nil
    }
}

private struct ReaderStickyPin: View {
    let windows: ReaderStickyWindows
    let id: UUID

    var body: some View {
        let pinned = windows.isPinned(id)
        Button {
            windows.togglePin(id)
        } label: {
            Image(systemName: pinned ? "pin.slash" : "pin")
                .rotationEffect(.degrees(45))
                .frame(width: 22, height: 22)
                .contentShape(.rect)
        }
        .accessibilityLabel(pinned ? "取消置顶" : "置顶到桌面")
        .help(pinned ? "取消置顶" : "置顶到桌面")
    }
}
#endif

private extension EnvironmentValues {
    @Entry var readerDesktopSticky = false
}

private struct ReaderStickyGrid<Add: View, Card: View>: View {
    let notes: [ReaderPersonalNote]
    @ViewBuilder let add: () -> Add
    @ViewBuilder let card: (ReaderPersonalNote, AnyGesture<DragGesture.Value>, Bool) -> Card

    @AppStorage("reader.sticky.order") private var savedOrder = ""
    @Namespace private var space
    @State private var frames: [UUID: CGRect] = [:]
    @GestureState private var drag: (id: UUID, value: DragGesture.Value)?

    private var ordered: [ReaderPersonalNote] {
        let ids = savedOrder.split(separator: ",").compactMap { UUID(uuidString: String($0)) }
        // Unplaced cards keep their capture order ahead of the manually arranged ones.
        return notes.sorted { (ids.firstIndex(of: $0.id) ?? -1) < (ids.firstIndex(of: $1.id) ?? -1) }
    }

    private func moved(_ ids: [UUID], id: UUID, to point: CGPoint) -> [UUID] {
        guard let from = ids.firstIndex(of: id),
              let to = ids.firstIndex(where: { frames[$0]?.insetBy(dx: -6, dy: -6).contains(point) == true })
        else { return ids }
        var result = ids
        result.insert(result.remove(at: from), at: to)
        return result
    }

    private func gesture(for id: UUID, ids: [UUID]) -> AnyGesture<DragGesture.Value> {
        AnyGesture(DragGesture(minimumDistance: 4, coordinateSpace: .named(space))
            .updating($drag) { value, state, _ in state = (id, value) }
            .onEnded { value in
                let result = moved(ids, id: id, to: value.location)
                guard result != ids else { return }
                savedOrder = result.map(\.uuidString).joined(separator: ",")
            })
    }

    private func offset(for id: UUID, ids: [UUID], preview: [UUID]) -> CGSize {
        if let drag, drag.id == id { return drag.value.translation }
        guard let index = preview.firstIndex(of: id), let target = frames[ids[index]], let origin = frames[id]
        else { return .zero }
        return CGSize(width: target.minX - origin.minX, height: target.minY - origin.minY)
    }

    var body: some View {
        let gridSpace = space
        let items = ordered
        let ids = items.map(\.id)
        let preview = drag.map { moved(ids, id: $0.id, to: $0.value.location) } ?? ids
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 260), spacing: 12)], spacing: 12) {
            add()
            ForEach(items) { note in
                let active = drag?.id == note.id
                card(note, gesture(for: note.id, ids: ids), active)
                    .shadow(color: .black.opacity(active ? 0.25 : 0), radius: 10, y: 5)
                    .offset(offset(for: note.id, ids: ids, preview: preview))
                    .animation(active || drag == nil ? nil : .easeInOut(duration: 0.16), value: preview)
                    .zIndex(active ? 1 : 0)
                    .onGeometryChange(for: CGRect.self) { $0.frame(in: .named(gridSpace)) } action: { frames[note.id] = $0 }
            }
        }
        .coordinateSpace(name: space)
    }
}

private struct ReaderStickyToolStyle: ButtonStyle {
    var size: CGFloat = 26

    func makeBody(configuration: Configuration) -> some View {
        Tool(label: configuration.label, size: size, pressed: configuration.isPressed)
    }

    private struct Tool: View {
        let label: ButtonStyleConfiguration.Label
        let size: CGFloat
        let pressed: Bool
        @State private var hovering = false

        var body: some View {
            label
                .frame(width: size, height: size)
                .background(.black.opacity(pressed ? 0.20 : hovering ? 0.10 : 0), in: RoundedRectangle(cornerRadius: 5))
                .contentShape(.rect)
                #if os(macOS)
                .onHover { hovering = $0 }
                .pointerStyle(.link)
                #endif
        }
    }
}

private struct ReaderStickyCard: View {
    @Environment(\.readerDesktopSticky) private var desktop
    let editing: ReaderNoteEditing
    let autofocus: Bool
    let drafts: ReaderNoteDrafts
    let reorder: AnyGesture<DragGesture.Value>?
    let dragging: Bool
    let archive: () -> Void
    let remove: () -> Void

    @State private var hovering = false
    @State private var focused = false
    @State private var controller = ReaderStickyTextController()
    @AppStorage private var tint: Int
    @State private var showingColors = false

    init(editing: ReaderNoteEditing, autofocus: Bool, drafts: ReaderNoteDrafts,
         reorder: AnyGesture<DragGesture.Value>? = nil, dragging: Bool = false,
         archive: @escaping () -> Void, remove: @escaping () -> Void) {
        self.editing = editing
        self.autofocus = autofocus
        self.drafts = drafts
        self.reorder = reorder
        self.dragging = dragging
        self.archive = archive
        self.remove = remove
        _tint = AppStorage(wrappedValue: 0, "reader.sticky.color.\(editing.base.noteID)")
    }

    private static let palette: [(String, Color)] = [
        ("黄色", Color(red: 0.84, green: 0.79, blue: 0.61)),
        ("蓝色", Color(red: 0.68, green: 0.76, blue: 0.85)),
        ("粉色", Color(red: 0.89, green: 0.75, blue: 0.76)),
        ("绿色", Color(red: 0.73, green: 0.83, blue: 0.70))
    ]

    var paperColor: Color {
        Self.palette[Self.palette.indices.contains(tint) ? tint : 0].1
    }

    private var text: Binding<String> {
        let header = ReaderLibrary.stickyHeader
        return Binding {
            let source = editing.markdown
            return source.hasPrefix(header) ? String(source.dropFirst(header.count)) : source
        } set: { value in
            let source = editing.markdown
            let previous = source.hasPrefix(header) ? String(source.dropFirst(header.count)) : source
            let oldTitle = ReaderLibrary.stickyTitle(previous)
            if editing.title == oldTitle || editing.title == ReaderStickyTextController.display(oldTitle).string {
                editing.changeTitle(ReaderLibrary.stickyTitle(ReaderStickyTextController.display(value).string))
            }
            editing.changeMarkdown(source.hasPrefix(header) ? header + value : value)
        }
    }

    var moreMenu: some View {
        Menu("更多", systemImage: "ellipsis") {
            Button("Delete", systemImage: "trash", role: .destructive, action: remove)
            Button("Create Note", systemImage: "note.text", action: archive)
        }
    }

    private var tools: some View {
        HStack(spacing: 2) {
            Button("加粗", systemImage: "bold") { controller.format(.bold) }
            Button("项目列表", systemImage: "list.bullet") { controller.format(.bullets) }
            Button("编号列表", systemImage: "list.number") { controller.format(.numbers) }
            Button("颜色", systemImage: "tshirt") { showingColors = true }
                .popover(isPresented: $showingColors) { colorSamples }
            Spacer(minLength: 0)
            if !desktop {
                moreMenu
                #if os(macOS)
                Button("Display on Desktop", systemImage: "arrow.up.right.square") {
                    drafts.stickyWindows.show(ReaderStickyCard(editing: editing, autofocus: true, drafts: drafts,
                                                              archive: archive, remove: remove), restoring: false)
                }
                .help("Display on Desktop")
                #endif
            }
        }
        .labelStyle(.iconOnly)
        .buttonStyle(ReaderStickyToolStyle())
        #if os(macOS)
        .menuStyle(.button)
        .menuIndicator(.hidden)
        #endif
        .foregroundStyle(.black.opacity(0.55))
        .font(.system(size: 14))
        .padding(.horizontal, 10)
        .padding(.top, 6)
        #if os(macOS)
        .opacity(hovering || focused || showingColors || dragging ? 1 : 0)
        #endif
        .background {
            if let reorder {
                Color.clear
                    .contentShape(.rect)
                    .gesture(reorder)
                    #if os(macOS)
                    .pointerStyle(dragging ? .grabActive : .grabIdle)
                    #endif
                    .accessibilityLabel("调整即时贴顺序")
            }
        }
    }

    private var colorSamples: some View {
        HStack(spacing: 8) {
            ForEach(Self.palette.indices, id: \.self) { index in
                let (name, color) = Self.palette[index]
                Button {
                    tint = index
                    showingColors = false
                } label: {
                    Circle()
                        .fill(color)
                        .overlay { Circle().strokeBorder(.black.opacity(0.15)) }
                        .overlay {
                            if index == tint {
                                Image(systemName: "checkmark")
                                    .font(.system(size: 13, weight: .bold))
                                    .foregroundStyle(.black.opacity(0.8))
                            }
                        }
                        .frame(width: 28, height: 28)
                        .contentShape(.rect)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(Text(verbatim: name))
                .accessibilityAddTraits(index == tint ? .isSelected : [])
            }
        }
        .padding(12)
        .presentationCompactAdaptation(.popover)
    }

    var body: some View {
        VStack(spacing: 0) {
            tools
                .frame(height: 32)
            ReaderStickyTextEditor(text: text, controller: controller) { active in
                focused = active
                if !active { editing.flush() }
            }
            .padding(.horizontal, 14)
            if let failure = editing.failure {
                Button(failure) { editing.flush() }.font(.caption).foregroundStyle(.red)
            }
        }
        .padding(.bottom, 6)
        .background(paperColor, in: RoundedRectangle(cornerRadius: desktop ? 0 : 12))
        .overlay {
            if !desktop { RoundedRectangle(cornerRadius: 12).strokeBorder(.white.opacity(0.55)) }
        }
        .shadow(color: .black.opacity(!desktop && (hovering || focused) ? 0.18 : 0), radius: 8, y: 4)
        #if os(macOS)
        .onChange(of: tint) {
            if desktop { drafts.stickyWindows.updateTitleBar(editing.base.noteID, color: paperColor) }
        }
        #endif
        .onHover { hovering = $0 }
        .onAppear {
            if autofocus {
                Task { @MainActor in
                    await Task.yield()
                    controller.focus()
                }
            }
        }
        .onDisappear { editing.flush() }
    }
}

private struct ReaderNoteListSummary: View {
    let revision: ReaderNoteRevision
    @State private var summary: (revision: UUID, content: ReaderMarkdownDocument.ListSummary)?

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            if let summary, summary.revision == revision.id {
                let content = summary.content
                let hasLeading = !content.leading.characters.isEmpty
                if hasLeading {
                    Text(content.leading).lineLimit(content.followingRule?.characters.isEmpty == false ? 1 : 2)
                }
                if let following = content.followingRule {
                    Divider()
                    if !following.characters.isEmpty { Text(following).lineLimit(hasLeading ? 1 : 2) }
                }
            }
        }
        .font(.subheadline)
        .foregroundStyle(.secondary)
        .task(id: revision.id) { [revision] in
            guard summary?.revision != revision.id else { return }
            let content = await ReaderMarkdownDocument.listSummary(for: revision.source)
            guard !Task.isCancelled else { return }
            summary = (revision.id, content)
        }
    }
}

@MainActor
@Observable
final class ReaderNoteDrafts {
    #if os(macOS)
    fileprivate let stickyWindows = ReaderStickyWindows()
    func closeStickyWindows() { stickyWindows.suspend() }

    func restoreStickyWindows(in library: ReaderLibrary, account: UUID,
                              finish: @escaping (UUID, Bool) -> Void) async throws {
        guard !stickyWindows.savedIDs.isEmpty else { return }
        let notes = try await library.personalNotes()
        let inbox = try await library.noteInbox()
        guard !Task.isCancelled, account == ReaderCloudController.shared.libraryRevision else { return }
        let saved = stickyWindows.savedIDs
        for note in notes where saved.contains(note.id) && !stickyWindows.isVisible(note.id) {
            guard !note.current.isPrivate, let item = inbox[note.id],
                  item.origin == .fleeting, !item.processed else { continue }
            let id = note.id
            let editing = editors[id] ?? ReaderNoteEditing(note.current, library: library)
            editors[id] = editing
            let card = ReaderStickyCard(editing: editing, autofocus: false, drafts: self,
                                        archive: { finish(id, false) }, remove: { finish(id, true) })
            stickyWindows.show(card, restoring: true)
        }
    }
    #endif

    func finishSticky(_ id: UUID, in library: ReaderLibrary, trash: Bool) async throws {
        try await flushBeforeAppend(to: id)
        if trash {
            try await library.trashPersonalNote(id)
        } else {
            let revision = try await library.convertStickyToNote(id)
            editors[id]?.open(revision)
        }
        #if os(macOS)
        stickyWindows.removeFromDesktop(id)
        #endif
    }

    fileprivate var editors: [UUID: ReaderNoteEditing] = [:]
    @ObservationIgnored private var viewportCapture:
        (owner: UUID, noteID: UUID, snapshot: () -> ReaderNoteReturnPosition, savedBeforeLeaving: Bool)?
    @ObservationIgnored private var returnPosition: ReaderNoteReturnPosition?

    fileprivate func registerViewportCapture(owner: UUID, noteID: UUID, snapshot: @escaping () -> ReaderNoteReturnPosition) {
        viewportCapture = (owner, noteID, snapshot, false)
    }

    fileprivate func unregisterViewportCapture(owner: UUID) {
        guard let viewportCapture, viewportCapture.owner == owner else { return }
        if !viewportCapture.savedBeforeLeaving { rememberOpenNote() }
        self.viewportCapture = nil
    }

    @discardableResult
    func rememberOpenNote(_ noteID: UUID? = nil) -> ReaderNoteReturnPosition? {
        guard let viewportCapture, noteID == nil || viewportCapture.noteID == noteID else { return nil }
        let editor = editors[viewportCapture.noteID]
        let position = viewportCapture.snapshot().preservingAnchor(from: editor?.rememberedPosition)
        editor?.rememberedPosition = position
        if self.viewportCapture?.owner == viewportCapture.owner { self.viewportCapture?.savedBeforeLeaving = true }
        return position
    }

    func captureOpenNote() {
        returnPosition = rememberOpenNote()
    }

    fileprivate func takeReturnPosition() -> ReaderNoteReturnPosition? {
        defer { returnPosition = nil }
        return returnPosition
    }

    func flushBeforeAppend(to destination: UUID) async throws {
        if let editor = editors[destination] { _ = try await editor.savedVersionForAI() }
    }

    func didSaveNote() { ReaderNoteEditing.didSave() }

    func stopReading(except availableNoteIDs: Set<UUID> = []) {
        for (id, editor) in editors where !availableNoteIDs.contains(id) {
            SpeechSynthesizer.shared.stopReading(for: editor.narration.id)
            editor.narration.error = nil
        }
    }
}

@MainActor
@Observable
fileprivate final class ReaderNoteEditing {
    let library: ReaderLibrary
    let narration = ReaderNoteNarration()
    let undoManager = UndoManager()
    private(set) var base: ReaderNoteRevision
    private(set) var title: String
    private(set) var markdown: String
    var isPreview = true
    var sourceSelection: [NSRange]
    @ObservationIgnored var rememberedPosition: ReaderNoteReturnPosition?
    var linkCompletionError: String?
    private(set) var restoringLinkUndo = false
    private(set) var failure: String?
    private(set) var saving = false
    private var debounce: Task<Void, Never>?
    private var writer: Task<Void, Never>?

    var hasEdits: Bool {
        !title.utf8.elementsEqual(base.title.utf8) || !base.source.elementsEqual(markdown.utf8)
    }

    init(_ revision: ReaderNoteRevision, library: ReaderLibrary) {
        self.library = library
        base = revision
        title = revision.title
        let source = revision.markdown
        markdown = source
        sourceSelection = [NSRange(location: source.utf16.count, length: 0)]
    }

    func changeTitle(_ value: String) {
        title = value
        scheduleSave()
    }

    func changeMarkdown(_ value: String) {
        markdown = value
        scheduleSave()
    }

    private struct MarkdownSnapshot {
        let text: String
        let selection: [NSRange]

        init(text: String, selection: [NSRange]) {
            self.text = text
            let valid = selection.filter { Range($0, in: text) != nil }
            self.selection = valid.isEmpty ? [NSRange(location: text.utf16.count, length: 0)] : valid
        }
    }

    @discardableResult
    func replaceMarkdown(_ value: String, expecting expected: String, selection: [NSRange]? = nil) -> Bool {
        guard !restoringLinkUndo, markdown.utf8.elementsEqual(expected.utf8) else { return false }
        let after = MarkdownSnapshot(text: value, selection: selection ?? sourceSelection)
        if value.utf8.elementsEqual(expected.utf8) {
            if selection != nil { sourceSelection = after.selection }
            return true
        }
        let before = MarkdownSnapshot(text: expected, selection: sourceSelection)
        applyMarkdown(after, expecting: before)
        return true
    }

    private func applyMarkdown(_ snapshot: MarkdownSnapshot, expecting expected: MarkdownSnapshot) {
        guard markdown.utf8.elementsEqual(expected.text.utf8) else { return }
        undoManager.registerUndo(withTarget: self) { editor in
            MainActor.assumeIsolated { editor.applyMarkdown(expected, expecting: snapshot) }
        }
        changeMarkdown(snapshot.text)
        sourceSelection = snapshot.selection
    }

    private struct AppendFailure: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    var aiAnswerBlocks: [ReaderAINoteAnswerBlock] {
        ReaderAINoteAnswerBlock.preserving(base.aiAnswerBlocks ?? [], from: base.source, in: Data(markdown.utf8))
    }

    var excerpts: [ReaderNoteExcerpt] {
        ReaderNoteExcerpt.preserving(base.excerpts ?? [], from: base.source, in: Data(markdown.utf8))
    }

    func appendAIAnswer(_ draft: ReaderAINoteDraft, operation: UUID) async throws {
        try await flushForSync()
        guard !saving, !hasEdits else { throw ReaderNoteError.versionsChanged }
        saving = true
        defer { saving = false }
        let result = try await library.appendAIAnswer(draft, to: base.noteID, baseID: base.id, operation: operation)
        if result.appended {
            base = result.revision
            title = result.revision.title
            markdown = result.revision.markdown
            Self.didSave()
        }
    }

    func recoverAssemblySources(expected: UUID) async throws {
        let revision = try await savedVersionForAI()
        guard revision.id == expected else { throw ReaderNoteError.versionsChanged }
        saving = true
        defer {
            saving = false
            if hasEdits { scheduleSave() }
        }
        base = try await library.recoverAssemblySources(noteID: revision.noteID, baseID: revision.id)
        Self.didSave()
    }

    func appendAttachment(_ source: ReaderImportSource) async throws {
        let revision = try await savedVersionForAI()
        saving = true
        defer { saving = false }
        base = try await library.appendNoteAttachment(source, to: revision)
        title = base.title
        markdown = base.markdown
        Self.didSave()
    }

    func confirmLink(_ binding: ReaderNoteLinkBinding, in expected: String, targetRevision: UUID) async throws -> ReaderNoteRevision {
        let revision = try await savedVersionForAI()
        guard revision.source.elementsEqual(expected.utf8), markdown.utf8.elementsEqual(expected.utf8) else {
            throw ReaderNoteError.versionsChanged
        }
        saving = true
        defer {
            saving = false
            if hasEdits { scheduleSave() }
        }
        base = try await library.confirmPersonalNoteLink(binding, noteID: revision.noteID, baseID: revision.id,
                                                         targetRevision: targetRevision)
        Self.didSave()
        return base
    }

    func completeLink(_ binding: ReaderNoteLinkBinding, replacing expected: String, with replacement: String,
                      targetRevision: UUID) async throws -> (before: ReaderNoteRevision, after: ReaderNoteRevision) {
        let before = try await savedVersionForAI()
        let after = try await replaceCompletedLink(expecting: expected, from: before) { library in
            try await library.confirmPersonalNoteLink(binding, noteID: before.noteID, baseID: before.id,
                                                      targetRevision: targetRevision, replacementSource: Data(replacement.utf8))
        }
        return (before, after)
    }

    func repairLink(_ binding: ReaderNoteLinkBinding, replacing previous: ReaderNoteLinkBinding, in expected: String,
                    targetRevision: UUID) async throws -> ReaderNoteRevision {
        let before = try await savedVersionForAI()
        let selection = sourceSelection
        let after = try await replaceCompletedLink(expecting: expected, from: before) { library in
            try await library.confirmPersonalNoteLink(binding, noteID: before.noteID, baseID: before.id,
                                                      targetRevision: targetRevision, replacingUnavailable: previous)
        }
        registerLinkUndo(from: after, to: before, currentSelection: selection, restoredSelection: selection)
        return after
    }

    private func restoreCompletedLink(from expected: ReaderNoteRevision, to snapshot: ReaderNoteRevision) async throws {
        let current = try await savedVersionForAI()
        guard current.wikiLinkBindings == expected.wikiLinkBindings else { throw ReaderNoteError.versionsChanged }
        _ = try await replaceCompletedLink(expecting: expected.markdown, from: current) { library in
            try await library.restorePersonalNoteLinkEdit(noteID: current.noteID, baseID: current.id, snapshotID: snapshot.id)
        }
    }

    func registerLinkUndo(from current: ReaderNoteRevision, to snapshot: ReaderNoteRevision,
                          currentSelection: [NSRange], restoredSelection: [NSRange]) {
        undoManager.registerUndo(withTarget: self) { editor in
            MainActor.assumeIsolated {
                guard !editor.restoringLinkUndo else { return }
                editor.registerLinkUndo(from: snapshot, to: current,
                                        currentSelection: restoredSelection, restoredSelection: currentSelection)
                editor.restoringLinkUndo = true
                Task {
                    defer { editor.restoringLinkUndo = false }
                    do {
                        try await editor.restoreCompletedLink(from: current, to: snapshot)
                        editor.sourceSelection = restoredSelection
                    } catch { editor.linkCompletionError = error.localizedDescription }
                }
            }
        }
    }

    func linkMention(_ passage: ReaderNoteLinks.Passage, to destination: ReaderNoteWikiLink.Destination) async throws {
        let current = try await savedVersionForAI()
        guard current.id == passage.id.revision else { throw ReaderNoteError.versionsChanged }
        _ = try await replaceCompletedLink(expecting: current.markdown, from: current) { library in
            try await library.linkPersonalNoteMention(passage, to: destination)
        }
    }

    func confirmEmbed(_ target: ReaderNoteEmbedBinding.Target, occurrence: Range<Int>, in source: String) async throws {
        let current = try await savedVersionForAI()
        _ = try await replaceCompletedLink(expecting: source, from: current) { library in
            try await library.confirmNoteEmbed(target, occurrence: occurrence, in: current.id, noteID: current.noteID)
        }
    }

    func confirmNoteSource(_ match: UUID, in search: ReaderNoteSourceSearch) async throws {
        let current = try await savedVersionForAI()
        guard current.id == search.revisionID, current.noteID == search.noteID else {
            throw ReaderNoteError.versionsChanged
        }
        _ = try await replaceCompletedLink(expecting: current.markdown, from: current) { library in
            try await library.confirmNoteSource(match, in: search)
        }
    }

    private func replaceCompletedLink(expecting expected: String, from original: ReaderNoteRevision,
                                      save: (ReaderLibrary) async throws -> ReaderNoteRevision) async throws -> ReaderNoteRevision {
        guard original.source.elementsEqual(expected.utf8), markdown.utf8.elementsEqual(expected.utf8) else {
            throw ReaderNoteError.versionsChanged
        }
        saving = true
        defer {
            saving = false
            if hasEdits { scheduleSave() }
        }
        base = try await save(library)
        Self.didSave()
        guard markdown.utf8.elementsEqual(expected.utf8) else { throw ReaderNoteError.versionsChanged }
        markdown = base.markdown
        return base
    }

    func flushForSync() async throws {
        flush()
        if let writer { await writer.value }
        if let failure { throw AppendFailure(message: failure) }
    }

    func savedVersionForAI() async throws -> ReaderNoteRevision {
        try await flushForSync()
        guard !hasEdits, !saving else { throw ReaderNoteError.versionsChanged }
        return base
    }

    private func scheduleSave() {
        debounce?.cancel()
        debounce = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(600)) }
            catch { return }
            self?.flush()
        }
    }

    func flush(resolving expectedHeads: Set<UUID>? = nil) {
        debounce?.cancel()
        debounce = nil
        guard writer == nil, hasEdits || expectedHeads != nil else { return }
        saving = true
        failure = nil
        writer = Task {
            #if os(iOS)
            var assertion = UIBackgroundTaskIdentifier.invalid
            let endAssertion: @MainActor @Sendable () -> Void = {
                guard assertion != .invalid else { return }
                UIApplication.shared.endBackgroundTask(assertion)
                assertion = .invalid
            }
            assertion = UIApplication.shared.beginBackgroundTask(withName: "Save note", expirationHandler: endAssertion)
            #endif
            defer {
                #if os(iOS)
                endAssertion()
                #endif
                saving = false
                writer = nil
            }
            var resolution = expectedHeads
            repeat {
                let snapshotTitle = title
                let snapshotSource = Data(markdown.utf8)
                do {
                    base = try await library.savePersonalNote(noteID: base.noteID, revisionID: UUID(), baseID: base.id,
                                                              title: snapshotTitle, source: snapshotSource,
                                                              resolving: resolution, editingBase: base)
                    resolution = nil
                    Self.didSave()
                } catch {
                    failure = error.localizedDescription
                    return
                }
            } while hasEdits
        }
    }

    func receive(_ note: ReaderPersonalNote) {
        guard !hasEdits, !saving, !note.versions.contains(where: { $0.id == base.id }) else { return }
        open(note.current)
    }

    func open(_ revision: ReaderNoteRevision) {
        guard !hasEdits, !saving, !restoringLinkUndo else { return }
        if !revision.source.elementsEqual(markdown.utf8) { undoManager.removeAllActions() }
        base = revision
        title = revision.title
        markdown = revision.markdown
        failure = nil
    }

    static func didSave() {
        ReaderCloudController.shared.requestSync()
    }
}

private struct ReaderNoteEditor: View {
    private struct SourceSelection {
        let source: String
        let ranges: [NSRange]
    }

    private enum CitationOpening {
        case source(ReaderSourceCitation)
        case excerpt(UUID, revision: ReaderNoteRevision, original: Bool)
    }

    private struct CitationFailure {
        let message: String
        var retry: CitationOpening? = nil
    }

    private struct CitationTask {
        let id: UUID
        let task: Task<Void, Never>
    }

    @Environment(\.scenePhase) private var scenePhase
    @State private var editorFocused = false
    @State private var dismissedLinkCompletion: NSRange?
    @State private var completingLink = false
    @State private var sourceViewport = ReaderNoteViewport()
    @State private var previewViewport = ReaderNoteViewport()
    @State private var viewportRestoration: ReaderNoteViewport.Restoration?
    @State private var revealedPassage: UUID?
    @State private var viewportOwner = UUID()
    @State private var linkSelection: SourceSelection?
    @State private var linkAddress = ""
    @State private var exporting = false
    private struct ExportReview: Identifiable {
        let id: UUID
        let lines: [String]
        let related: [ReaderLibrary.RelatedDocument]
    }
    @State private var includedDocuments = Set<UUID>()
    @State private var exportReview: ExportReview?
    @State private var exportedNote: ReaderNoteExport?
    @State private var preparingExport = false
    @State private var choosingAttachments = false
    @State private var attaching = false
    @State private var attachmentError: String?
    @State private var attachments: [UUID: ReaderNoteAttachment] = [:]
    @State private var availableAttachments: [UUID: URL] = [:]
    @State private var activeDownloads = Set<UUID>()
    @State private var attachmentPreview: URL?
    @State private var attachmentPreviewSnapshot: ReaderNoteAttachmentPreview?
    @State private var renamingAttachment: ReaderNoteAttachment?
    @State private var attachmentName = ""
    #if os(iOS)
    @State private var choosingPhoto = false
    @State private var photo: PhotosPickerItem?
    #endif
    @Binding var showsInspector: Bool
    let showsInspectorButton: Bool
    let compactToolbar: Bool
    @Environment(\.openReaderSourceCitation) private var openSourceCitation
    @State private var exportError: String?
    @State private var citationFailure: CitationFailure?
    @State private var openingCitation: CitationTask?
    @State private var searchingSource: SourceSearchRequest?
    @State private var sourceSearch: ReaderNoteSourceSearch?
    @State private var recoveryIssue: String?
    @State private var sourceSearchError: String?
    @State private var sourceTextPrompt: SourceTextPrompt?
    @State private var pendingSourceSearch: SourceSearchRequest?

    private struct SourceSearchRequest: Equatable {
        let reference: ReaderNoteSourceSearch.Reference
        var text: String? = nil
    }

    private struct SourceTextPrompt: Identifiable {
        let id = UUID()
        let reference: ReaderNoteSourceSearch.Reference
        let target: ReaderAICitationTarget
    }
    let editing: ReaderNoteEditing
    private var preview: Bool { editing.isPreview }
    let versions: [ReaderNoteRevision]
    let searchFocus: ReaderCitedNote?
    let drafts: ReaderNoteDrafts
    @Binding var returnedPosition: ReaderNoteReturnPosition?
    let openNoteLink: (ReaderNoteWikiLink.Match, String) -> Void
    let previewNoteLink: (ReaderNoteWikiLink.Match, String) -> ReaderNoteLinkPreviewPresentation?
    let openEmbeddedNote: (ReaderNoteWikiLink.Destination) -> Void
    let linkNotes: [ReaderPersonalNote]
    let notebooks: [ReaderNotebook]
    let networkLibrary: ReaderLibrary?
    let noteLinksRevision: UUID
    let openGraph: () -> Void

    private var searchPassage: ReaderCitedNote? {
        guard !editing.hasEdits, searchFocus?.revision.id == editing.base.id else { return nil }
        return searchFocus
    }

    let markdownFolder: URL?
    let gitLibrary: ReaderLibrary?
    let githubBinding: ReaderGitHubBinding?
    let gitSync: UUID
    @State private var recordedGitCommit: String?

    private var gitRevision: String? { recordedGitCommit ?? editing.base.gitCommit }

    private var usesNavigationToolbar: Bool {
        #if os(iOS)
        UIDevice.current.userInterfaceIdiom == .pad
        #else
        false
        #endif
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if !usesNavigationToolbar {
                ViewThatFits(in: .horizontal) {
                    HStack { editModeButton; Spacer(); HStack { editorActions } }
                    VStack(alignment: .leading) { editModeButton; HStack { editorActions } }
                }
                .padding(12)
                .background(.bar)
                Divider()
            }
            if versions.count > 1 { versionPicker }
            assemblySources
            comparisonSources
            excerptSources
            aiSources
            if ReaderKnowledgeView.supported && !editing.base.isPrivate && !editing.hasEdits {
                KnowledgeNoteSourcesView(library: editing.library, revision: editing.base)
                    .id(editing.base.id)
            }
            attachmentRows
            VStack(alignment: .leading, spacing: 12) {
                TextField("Untitled Note", text: Binding(get: { editing.title }, set: editing.changeTitle))
                    .textFieldStyle(.plain)
                    .font(.largeTitle.weight(.semibold))
                    .accessibilityIdentifier("NoteTitle")
                    .disabled(attaching)
                linkSuggestions
                noteContent
            }
            .frame(maxWidth: 760, maxHeight: .infinity, alignment: .topLeading)
            .padding(20)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            Divider()
            HStack {
                if openingCitation != nil {
                    ProgressView("Opening Cited Version").controlSize(.small)
                    Button("Cancel", action: cancelCitationOpening)
                        .accessibilityIdentifier("CancelCitationOpening")
                } else if let failure = editing.failure {
                    Text(failure).foregroundStyle(.red)
                    Button("Retry") { editing.flush() }
                } else {
                    Text(editing.saving || editing.hasEdits ? "Saving Locally…" : "Saved Locally")
                        .foregroundStyle(.secondary)
                }
                if let gitCommit = gitRevision, !editing.hasEdits {
                    Text("Git \(String(gitCommit.prefix(10)))")
                        .foregroundStyle(.secondary)
                        .monospaced()
                        .help(gitCommit)
                        .textSelection(.enabled)
                }
                Spacer()
            }
            .font(.caption)
            .padding(10)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .toolbar {
            #if os(iOS)
            if usesNavigationToolbar {
                ToolbarItemGroup {
                    editModeButton
                    if compactToolbar {
                        Menu("More", systemImage: "ellipsis") { editorActions }
                    } else {
                        editorActions
                    }
                }
            }
            #endif
            if showsInspectorButton {
                #if os(macOS)
                ToolbarItem(placement: .primaryAction) { inspectorButton }
                #else
                ToolbarItem(placement: .topBarPinnedTrailing) { inspectorButton }
                #endif
            }
        }
        .alert("Could Not Edit Linked Note", isPresented: Binding(
            get: { editing.linkCompletionError != nil }, set: { if !$0 { editing.linkCompletionError = nil } }
        )) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(editing.linkCompletionError ?? "")
        }
        .onChange(of: preview) { _, _ in editorFocusChanged(false) }
        .task(id: ReaderCloudController.shared.progressRevision) { await refreshAttachments() }
        .fileImporter(isPresented: $choosingAttachments, allowedContentTypes: [.data], allowsMultipleSelection: true) { result in
            switch result {
            case .success(let urls): addAttachments(urls.map(ReaderImportSource.init))
            case .failure(let error): attachmentError = error.localizedDescription
            }
        }
        .dropDestination(for: URL.self) { urls, _ in
            guard !attaching else { return false }
            let files = urls.filter(\.isFileURL)
            guard !files.isEmpty else { return false }
            addAttachments(files.map(ReaderImportSource.init))
            return true
        }
        #if os(iOS)
        .photosPicker(isPresented: $choosingPhoto, selection: $photo, matching: .images)
        .onChange(of: photo) { _, item in
            guard let item else { return }
            photo = nil
            let account = ReaderCloudController.shared.libraryRevision
            Task {
                do {
                    guard let selection = try await item.loadTransferable(type: ReaderNotePhoto.self) else {
                        throw ReaderNoteAttachmentError.invalidFile
                    }
                    guard account == ReaderCloudController.shared.libraryRevision else { return }
                    addAttachments([ReaderImportSource(selection.url)], keeping: selection.workspace)
                } catch {
                    if account == ReaderCloudController.shared.libraryRevision { attachmentError = error.localizedDescription }
                }
            }
        }
        #endif
        .quickLookPreview($attachmentPreview)
        .onChange(of: attachmentPreview) { _, url in
            if url == nil { attachmentPreviewSnapshot = nil }
        }
        .alert("Attachment Unavailable", isPresented: Binding(
            get: { attachmentError != nil }, set: { if !$0 { attachmentError = nil } })) {
            Button("OK", role: .cancel) {}
        } message: { Text(attachmentError ?? "") }
        .alert("Rename Attachment", isPresented: Binding(
            get: { renamingAttachment != nil }, set: { if !$0 { renamingAttachment = nil } }),
            presenting: renamingAttachment) { attachment in
            TextField("Display Name", text: $attachmentName)
            Button("Save") { renameAttachment(attachment.id, to: attachmentName) }
            Button("Cancel", role: .cancel) {}
        }
        .alert("Insert Link", isPresented: Binding(
            get: { linkSelection != nil }, set: { if !$0 { linkSelection = nil } }),
            presenting: linkSelection) { selection in
            TextField("URL", text: $linkAddress)
            Button("Insert") {
                if let url = linkURL { applyFormat(.link(url), to: selection) }
            }
            .disabled(linkURL == nil)
            Button("Cancel", role: .cancel) {}
        }
        .alert("Could Not Open Citation", isPresented: Binding(
            get: { citationFailure != nil }, set: { if !$0 { citationFailure = nil } }
        )) {
            if let retry = citationFailure?.retry {
                Button("Try Again") { beginCitationOpening(retry) }
            }
            Button("OK", role: .cancel) {}
        } message: {
            Text(citationFailure?.message ?? "")
        }
        .task(id: searchingSource) {
            if let searchingSource { await findSourceInCurrentEdition(searchingSource) }
        }
        .sheet(item: $sourceSearch) { search in
            ReaderNoteSourceSearchView(search: search) { match in
                try await editing.confirmNoteSource(match, in: search)
            }
        }
        .sheet(item: $sourceTextPrompt, onDismiss: {
            if let pendingSourceSearch {
                searchingSource = pendingSourceSearch
                self.pendingSourceSearch = nil
            }
        }) { prompt in
            ReaderNoteSourceTextView(target: prompt.target) { text in
                pendingSourceSearch = .init(reference: prompt.reference, text: text)
                sourceTextPrompt = nil
            }
        }
        .alert("Could Not Search Current Edition", isPresented: Binding(
            get: { sourceSearchError != nil }, set: { if !$0 { sourceSearchError = nil } }
        )) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(sourceSearchError ?? "")
        }
        .task(id: GitLinkRequest(revision: editing.base.id, sync: gitSync, binding: githubBinding?.credentialID)) {
            let revision = editing.base
            recordedGitCommit = nil
            guard let gitLibrary else { return }
            let links = try? await gitLibrary.gitHubCommits(for: revision.noteID)
            guard !Task.isCancelled, revision.id == editing.base.id else { return }
            let digest = ReaderNoteGitCommit.digest(revision.source)
            recordedGitCommit = links?.filter { link in
                link.markdownDigest == digest && (githubBinding.map { binding in binding.key == link.repository } ?? true)
            }.map(\.commit).sorted().last
        }
        .sheet(item: $exportReview) { review in
            VStack(alignment: .leading, spacing: 12) {
                Text("导出前核对出处").font(.title2.bold())
                Text("Markdown 会保留正文和出处说明。请先核对待确认或不可访问的内容。")
                List {
                    ForEach(review.lines.indices, id: \.self) { i in
                        Text(verbatim: review.lines[i]).textSelection(.enabled)
                    }
                    if !review.related.isEmpty {
                        Section("附带关联笔记正文（不含二级附件）") {
                            ForEach(review.related) { item in
                                Toggle(item.title, isOn: Binding(get: { includedDocuments.contains(item.id) }, set: {
                                    if $0 { includedDocuments.insert(item.id) } else { includedDocuments.remove(item.id) }
                                }))
                            }
                        }
                    }
                }
                HStack {
                    Button("返回笔记") { exportReview = nil }
                    Spacer()
                    Button("导出成果包与出处清单") {
                        exportReview = nil
                        exportNote(approved: review, includeCitations: true)
                    }
                    Button("继续导出") {
                        exportReview = nil
                        exportNote(approved: review)
                    }.buttonStyle(.borderedProminent)
                }
            }.padding()
            #if os(macOS)
            .frame(minWidth: 480, minHeight: 360)
            #endif
        }
        .fileExporter(isPresented: $exporting, document: exportedNote.map(ReaderPersonalMarkdownFile.init),
                      contentTypes: [exportedNote?.directory == nil ? ReaderPersonalMarkdownFile.contentType : .folder],
                      defaultFilename: editing.title.isEmpty
                        ? String(appLocalized: "Untitled Note") : editing.title, onCompletion: { result in
            if case .failure(let error) = result { exportError = error.localizedDescription }
            exportedNote = nil
        }, onCancellation: { exportedNote = nil })
        .alert("Could Not Export Note", isPresented: Binding(
            get: { exportError != nil }, set: { if !$0 { exportError = nil } }
        )) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(exportError ?? "")
        }
        .onChange(of: searchFocus?.id, initial: true) { _, id in
            if id != nil {
                viewportRestoration = nil
                editing.isPreview = true
            }
        }
        .onChange(of: scenePhase) { _, phase in
            if phase != .active { editing.flush() }
        }
        .onAppear {
            if let position = takeReturnedPosition() ?? (searchFocus == nil ? editing.rememberedPosition : nil) {
                restoreEditorPosition(position)
            }
            if SpeechSynthesizer.shared.isReading(for: editing.narration.id) || editing.narration.error != nil {
                editing.isPreview = true
            }
            registerViewportCapture()
        }
        .onChange(of: returnedPosition?.id) { _, _ in
            if let position = takeReturnedPosition() { restoreEditorPosition(position) }
        }
        .onDisappear {
            drafts.unregisterViewportCapture(owner: viewportOwner)
            cancelCitationOpening()
            editing.flush()
        }
    }

    private func takeReturnedPosition() -> ReaderNoteReturnPosition? {
        guard let position = returnedPosition, position.noteID == editing.base.noteID else { return nil }
        returnedPosition = nil
        return searchFocus == nil ? position : nil
    }

    private func restoreEditorPosition(_ position: ReaderNoteReturnPosition) {
        let restored = position.restore(in: editing.markdown)
        editing.isPreview = position.preview
        editing.sourceSelection = restored.selection
        viewportRestoration = restored.viewport
    }

    private func registerViewportCapture() {
        let editing = editing
        let pending = $viewportRestoration
        let sourceView = sourceViewport
        let previewView = previewViewport
        drafts.registerViewportCapture(owner: viewportOwner, noteID: editing.base.noteID) {
            let isPreview = editing.isPreview
            let viewport = isPreview ? previewView : sourceView
            viewport.commitMarkedText?()
            let markdown = editing.markdown
            let anchor = viewport.currentAnchor(in: Data(markdown.utf8), pending: pending.wrappedValue)
            return ReaderNoteReturnPosition(noteID: editing.base.noteID, preview: isPreview,
                                            source: markdown, selection: editing.sourceSelection, anchor: anchor)
        }
    }

    private func addAttachments(_ sources: [ReaderImportSource], keeping workspace: ReaderBackupWorkspace? = nil) {
        guard !attaching, !sources.isEmpty else { return }
        let account = ReaderCloudController.shared.libraryRevision
        attaching = true
        Task {
            defer {
                withExtendedLifetime(workspace) {}
                attaching = false
            }
            do {
                for source in sources {
                    guard account == ReaderCloudController.shared.libraryRevision else { return }
                    try await editing.appendAttachment(source)
                }
                await refreshAttachments()
            } catch {
                if account == ReaderCloudController.shared.libraryRevision { attachmentError = error.localizedDescription }
            }
        }
    }

    private func refreshAttachments() async {
        let account = ReaderCloudController.shared.libraryRevision
        do {
            let references = ReaderNoteAttachmentReference.read(editing.markdown)
            let found = try await editing.library.noteAttachments(editing.base.noteID, including: references)
            var available: [UUID: URL] = [:]
            for attachment in found {
                try Task.checkCancellation()
                available[attachment.id] = try? await editing.library.file(for: attachment, verify: false)
            }
            guard !Task.isCancelled, account == ReaderCloudController.shared.libraryRevision else { return }
            attachments = Dictionary(uniqueKeysWithValues: found.map { ($0.id, $0) })
            availableAttachments = available
        } catch {
            if !Task.isCancelled, account == ReaderCloudController.shared.libraryRevision {
                attachmentError = error.localizedDescription
            }
        }
    }

    @ViewBuilder
    private var attachmentRows: some View {
        let references = ReaderNoteAttachmentReference.read(editing.markdown)
        if !references.isEmpty {
            DisclosureGroup("Attachments") {
                ForEach(references.reduce(into: [ReaderNoteAttachmentReference]()) { distinct, reference in
                    if !distinct.contains(where: { $0.id == reference.id }) { distinct.append(reference) }
                }) { reference in
                    if let attachment = attachments[reference.id], reference.matches(attachment) {
                        HStack {
                            Button { openAttachment(attachment) } label: {
                                Label(attachment.name, systemImage: attachment.isImage ? "photo" : "doc")
                            }
                            .disabled(activeDownloads.contains(reference.id))
                            Spacer()
                            Text(attachment.file.bytes, format: .byteCount(style: .file)).font(.caption).foregroundStyle(.secondary)
                            if activeDownloads.contains(reference.id) {
                                ProgressView().controlSize(.small)
                            } else if availableAttachments[reference.id] == nil {
                                Button("Download Attachment", systemImage: "arrow.down.circle") { openAttachment(attachment, preview: false) }
                                    .labelStyle(.iconOnly)
                            }
                            Button("Rename Attachment", systemImage: "pencil") {
                                attachmentName = attachment.name
                                renamingAttachment = attachment
                            }
                            .labelStyle(.iconOnly)
                        }
                        .buttonStyle(.borderless)
                    } else {
                        Label(reference.filename, systemImage: "clock")
                            .foregroundStyle(.secondary).accessibilityHint("Waiting for attachment information")
                    }
                }
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 8)
        }
    }

    private func openAttachment(_ attachment: ReaderNoteAttachment, preview: Bool = true) {
        guard activeDownloads.insert(attachment.id).inserted else { return }
        let cloud = ReaderCloudController.shared
        let account = cloud.libraryRevision
        Task {
            defer { activeDownloads.remove(attachment.id) }
            do {
                let url = try await cloud.file(for: attachment, library: editing.library)
                guard account == cloud.libraryRevision else { return }
                availableAttachments[attachment.id] = url
                if preview {
                    let snapshot = try await editing.library.prepareNoteAttachmentPreview(attachment)
                    guard account == cloud.libraryRevision else { return }
                    attachmentPreviewSnapshot = snapshot
                    attachmentPreview = snapshot.url
                }
            } catch {
                if account == cloud.libraryRevision { attachmentError = error.localizedDescription }
            }
        }
    }

    private func renameAttachment(_ id: UUID, to name: String) {
        Task {
            do {
                try await editing.library.renameNoteAttachment(id, to: name)
                ReaderNoteEditing.didSave()
                await refreshAttachments()
            } catch {
                attachmentError = error.localizedDescription
            }
        }
    }

    private func exportNote(approved: ExportReview? = nil, includeCitations: Bool = false) {
        guard !preparingExport else { return }
        let cloud = ReaderCloudController.shared
        let account = cloud.libraryRevision
        let library = editing.library
        preparingExport = true
        Task {
            defer { preparingExport = false }
            do {
                let revision = try await editing.savedVersionForAI()
                guard cloud.libraryRevision == account else { return }
                let documents = try await library.relatedDocuments(revision)
                let scope = try await library.researchLocation().scope
                let knowledge = try await library.knowledgeNoteSources(scope: scope, note: revision.noteID, markdown: revision.markdown)
                if !knowledge.isEmpty || revision.assemblySources != nil || revision.hasUnmappedAssembly || revision.excerpts != nil ||
                    revision.comparisonSources != nil || !documents.isEmpty {
                    let lines = try await library.assemblyChecklist(revision)
                    guard cloud.libraryRevision == account else { return }
                    guard approved?.id == revision.id, approved?.lines == lines, approved?.related == documents else {
                        includedDocuments = []
                        exportReview = ExportReview(id: revision.id, lines: lines, related: documents)
                        return
                    }
                }
                let chosen = documents.filter { includedDocuments.contains($0.id) }
                let package = try await library.prepareNoteExport(revision, includeCitations: includeCitations,
                                                                  related: approved == nil ? [] : chosen) { attachment in
                    guard await cloud.libraryRevision == account else { throw ReaderFailure.cloudAccountChanged }
                    _ = try await cloud.file(for: attachment, library: library)
                }
                guard cloud.libraryRevision == account else { return }
                exportedNote = package
                exporting = true
            } catch {
                if cloud.libraryRevision == account { exportError = error.localizedDescription }
            }
        }
    }

    @ViewBuilder
    private var assemblySources: some View {
        let base = editing.base
        if base.assemblySources != nil || base.hasUnmappedAssembly {
            DisclosureGroup("组稿出处核对") {
                ScrollView {
                    VStack(alignment: .leading, spacing: 6) {
                        if base.hasUnmappedAssembly || base.assemblySources?.contains(where: { $0.passage(in: base.source) == nil }) == true {
                            Text("部分出处待核对。仅恢复与历史修订唯一匹配的引文，正文保持不变。").foregroundStyle(.orange)
                            Button("从历史修订恢复出处") {
                                let editor = editing
                                let account = ReaderCloudController.shared.libraryRevision
                                recoveryIssue = nil
                                Task {
                                    guard account == ReaderCloudController.shared.libraryRevision else { return }
                                    do { try await editor.recoverAssemblySources(expected: base.id) }
                                    catch {
                                        guard account == ReaderCloudController.shared.libraryRevision,
                                              editing.base.id == base.id else { return }
                                        recoveryIssue = error.localizedDescription
                                    }
                                }
                            }.disabled(editing.saving || editing.hasEdits || versions.count > 1)
                            if let recoveryIssue { Text(verbatim: recoveryIssue).foregroundStyle(.secondary) }
                        }
                        ForEach(base.assemblySources ?? []) { source in
                            assemblyRow(source, base: base)
                        }
                    }.frame(maxWidth: .infinity, alignment: .leading)
                }.frame(maxHeight: 150)
            }.padding(.horizontal, 20).padding(.vertical, 8)
        }
    }

    @ViewBuilder
    private func assemblyRow(_ source: ReaderAssembly.Source, base: ReaderNoteRevision) -> some View {
        let valid = source.passage(in: base.source) != nil && !editing.hasEdits
        HStack {
            Text(verbatim: source.label).lineLimit(2)
            Spacer()
            if !valid {
                Text("待核对").foregroundStyle(.orange)
            } else if case .note(let anchor) = source.citation.target.anchor,
                      let note = linkNotes.first(where: { $0.id == anchor.noteID && !$0.current.isPrivate }) {
                Button("取材原文") { openAnswerCitation(source.citation) }.disabled(openSourceCitation == nil)
                if note.current.id != anchor.revisionID {
                    Button("查看新版本") {
                        openEmbeddedNote(.init(id: .init(revision: note.current.id, sourceBytes: nil),
                                               noteID: note.id, title: note.displayTitle, notebook: "", line: nil))
                    }
                }
            } else {
                Text("不可访问").foregroundStyle(.secondary)
            }
        }.buttonStyle(.borderless)
    }

    @ViewBuilder
    private var comparisonSources: some View {
        if let sources = editing.base.comparisonSources, !sources.isEmpty {
            DisclosureGroup("主题对照原文（\(sources.count)）") {
                ScrollView {
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(sources) { reference in
                            let valid = reference.matches(editing.markdown)
                            Button {
                                openAnswerCitation(reference.citation)
                            } label: {
                                Label((valid ? "" : "待核对 · ") + reference.label, systemImage: "text.magnifyingglass")
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            }
                            .buttonStyle(.borderless)
                            .disabled(!valid || openSourceCitation == nil)
                        }
                    }
                }.frame(maxHeight: 150)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 8)
        }
    }

    @ViewBuilder
    private var excerptSources: some View {
        let excerpts = editing.excerpts
        if !excerpts.isEmpty {
            DisclosureGroup("Book Excerpts") {
                ForEach(excerpts) { excerpt in
                    let reference = ReaderNoteSourceSearch.Reference.excerpt(excerpt.id)
                    HStack {
                        Button { openExcerpt(excerpt.id) } label: {
                            let label = excerpt.replacement?.target.label ?? excerpt.draft.target.label
                            Label("\(excerpt.draft.bookTitle) · \(label)", systemImage: "book")
                        }
                        .disabled(openSourceCitation == nil)
                        .buttonStyle(.borderless)
                        Spacer(minLength: 8)
                        if searchingSource?.reference == reference { ProgressView().controlSize(.small) }
                        Menu {
                            Button("Find in Current Edition", systemImage: "magnifyingglass") {
                                searchingSource = .init(reference: reference)
                            }
                            .disabled(searchingSource != nil)
                            if excerpt.replacement != nil {
                                Button("Open Original Source", systemImage: "book") { openExcerpt(excerpt.id, original: true) }
                                    .disabled(openSourceCitation == nil)
                            }
                        } label: {
                            Label("Excerpt Source Actions", systemImage: "ellipsis.circle").labelStyle(.iconOnly)
                        }
                        .accessibilityIdentifier("ExcerptSourceActions")
                        .menuIndicator(.hidden)
                    }
                }
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 8)
        }
    }

    private func openExcerpt(_ id: UUID, original: Bool = false) {
        beginCitationOpening(.excerpt(id, revision: editing.base, original: original))
    }

    private func findSourceInCurrentEdition(_ request: SourceSearchRequest) async {
        let controller = ReaderCloudController.shared
        let library = editing.library
        let account = controller.libraryRevision
        do {
            let revision = try await editing.savedVersionForAI()
            let result = try await library.findNoteSourceInCurrentEdition(request.reference, in: revision,
                                                                          suppliedText: request.text) { requested in
                try await controller.download(requested, library: library, account: account)
            }
            try Task.checkCancellation()
            guard account == controller.libraryRevision else { throw ReaderFailure.cloudAccountChanged }
            sourceSearch = result
        } catch ReaderNoteSourceSearch.Failure.originalTextUnavailable {
            if !Task.isCancelled, account == controller.libraryRevision, case .answer(let key) = request.reference,
               let reference = editing.base.aiReference(key) {
                sourceTextPrompt = .init(reference: request.reference, target: reference.target)
            }
        } catch {
            if !Task.isCancelled { sourceSearchError = error.localizedDescription }
        }
        if !Task.isCancelled { searchingSource = nil }
    }

    @ViewBuilder
    private var aiSources: some View {
        let blocks = editing.aiAnswerBlocks
        if !blocks.isEmpty {
            DisclosureGroup("AI Answers and Sources") {
                ForEach(blocks) { block in
                    Label("AI Answer", systemImage: "sparkles")
                    ForEach(uniqueSources(in: block)) { reference in
                        let key = ReaderAINoteSourceBinding.Key(operation: block.operation, number: reference.number)
                        let citation = editing.base.aiCitation(key) ?? reference.citation
                        HStack {
                            Button { openAnswerCitation(citation) } label: {
                                Label("S\(reference.number) · \(citation.target.label)", systemImage: "text.quote")
                            }
                            .disabled(openSourceCitation == nil)
                            .buttonStyle(.borderless)
                            if reference.source.bookScope != nil {
                                Spacer(minLength: 8)
                                if searchingSource?.reference == .answer(key) { ProgressView().controlSize(.small) }
                                Menu {
                                    Button("Find in Current Edition", systemImage: "magnifyingglass") {
                                        searchingSource = .init(reference: .answer(key))
                                    }
                                    .disabled(searchingSource != nil)
                                    if citation != reference.citation {
                                        Button("Open Original Source", systemImage: "book") { openAnswerCitation(reference.citation) }
                                            .disabled(openSourceCitation == nil)
                                    }
                                } label: {
                                    Label("AI Answer Source Actions", systemImage: "ellipsis.circle").labelStyle(.iconOnly)
                                }
                                .accessibilityIdentifier("AIAnswerSourceActions")
                                .menuIndicator(.hidden)
                            }
                        }
                    }
                }
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 8)
        }
    }

    private func openAnswerCitation(_ citation: ReaderSourceCitation) {
        beginCitationOpening(.source(citation))
    }

    @discardableResult
    private func beginCitationOpening(_ request: CitationOpening) -> Bool {
        guard openingCitation == nil, !Task.isCancelled, let openSourceCitation else { return false }
        let id = UUID()
        let task = Task {
            defer { if openingCitation?.id == id { openingCitation = nil } }
            do {
                let citation: ReaderSourceCitation
                switch request {
                case .source(let reference): citation = reference
                case .excerpt(let excerpt, let revision, let original):
                    citation = try await editing.library.excerptCitation(excerpt, in: revision, original: original)
                }
                try Task.checkCancellation()
                try await openSourceCitation(citation)
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled, openingCitation?.id == id else { return }
                let retry: CitationOpening? = switch error {
                case ReaderAINoteCitationError.fileUnavailable, ReaderAINoteCitationError.editionUnavailable,
                     ReaderAINoteCitationError.noteUnavailable, ReaderAINoteCitationError.sourceUnavailable: request
                default: nil
                }
                citationFailure = .init(message: error.localizedDescription, retry: retry)
            }
        }
        openingCitation = CitationTask(id: id, task: task)
        return true
    }

    private func cancelCitationOpening() {
        openingCitation?.task.cancel()
        openingCitation = nil
    }

    private func uniqueSources(in block: ReaderAINoteAnswerBlock) -> [ReaderAINoteReference] {
        var numbers: Set<Int> = []
        return block.references.filter { numbers.insert($0.number).inserted }
    }

    private var editModeButton: some View {
        Button {
            switchPreview(!preview)
        } label: {
            if preview {
                Label("Markdown", systemImage: "chevron.left.forwardslash.chevron.right")
            } else {
                Label("Live Preview", systemImage: "doc.richtext")
            }
        }
        .accessibilityLabel(preview ? Text("Switch to Markdown") : Text("Switch to Live Preview"))
        .accessibilityIdentifier("NoteEditMode")
    }

    private var canEditBody: Bool { !attaching && !completingLink && !editing.restoringLinkUndo }

    private func switchPreview(_ enabled: Bool) {
        guard enabled != preview else { return }
        let outgoing = preview ? previewViewport : sourceViewport
        outgoing.commitMarkedText?()
        let source = Data(editing.markdown.utf8)
        let anchor = outgoing.currentAnchor(in: source, pending: viewportRestoration)
        outgoing.cancelPending()
        viewportRestoration = anchor.map {
            ReaderNoteViewport.Restoration(source: source, anchor: $0)
        }
        editorFocusChanged(false)
        editing.isPreview = enabled
    }

    private struct GitLinkRequest: Hashable {
        let revision: UUID
        let sync: UUID
        let binding: UUID?
    }

    private var inspectorButton: some View {
        Button("Note Details and AI", systemImage: "sidebar.trailing") { showsInspector.toggle() }
            .labelStyle(.iconOnly)
            .accessibilityValue(showsInspector ? "Shown" : "Hidden")
    }

    @ViewBuilder
    private var editorActions: some View {
        if !preview {
            formatMenu
            Button("Undo", systemImage: "arrow.uturn.backward") { editing.undoManager.undo() }
                .labelStyle(.iconOnly)
                .disabled(!canEditBody)
            Button("Redo", systemImage: "arrow.uturn.forward") { editing.undoManager.redo() }
                .labelStyle(.iconOnly)
                .disabled(!canEditBody)
        }
        Button { editing.flush() } label: { Label("Save", systemImage: "checkmark") }
            .disabled(!editing.hasEdits || editing.saving)
            .keyboardShortcut("s", modifiers: .command)
        if !editing.base.isPrivate {
            Button(action: { exportNote() }) { Label("Export Note", systemImage: "square.and.arrow.up") }
                .labelStyle(.iconOnly)
                .disabled(attaching || preparingExport)
        }
        if !preview {
            Menu("Add Attachment", systemImage: "paperclip") {
                Button("Choose Files…", systemImage: "folder") { choosingAttachments = true }
                #if os(iOS)
                Button("Choose Photo…", systemImage: "photo") { choosingPhoto = true }
                #endif
            }
            .labelStyle(.iconOnly)
            .disabled(attaching)
        }
        if let markdownFolder {
            Menu("Markdown File", systemImage: "doc.text") {
                Button("Copy Markdown Filename", systemImage: "document.on.document") {
                    Clipboard.shared.setString(ReaderMarkdownWorkspace.filename(for: editing.base.noteID))
                }
                #if os(macOS)
                Button("Show Markdown in Finder", systemImage: "folder") {
                    let file = markdownFolder.appending(path: ReaderMarkdownWorkspace.filename(for: editing.base.noteID))
                    NSWorkspace.shared.activateFileViewerSelecting([file])
                }
                #endif
                if let gitCommit = gitRevision {
                    Button("Copy Git Revision") { Clipboard.shared.setString(gitCommit) }
                }
            }
            .labelStyle(.iconOnly)
        }
        Button("Local Note Graph", systemImage: "point.3.connected.trianglepath.dotted", action: openGraph)
            .labelStyle(.iconOnly)
            .accessibilityIdentifier("OpenLocalNoteGraph")
    }

    private var formatMenu: some View {
        Menu("Markdown Formatting", systemImage: "textformat") {
            Button("Bold", systemImage: "bold") { applyFormat(.bold, to: currentSelection) }
            Button("Italic", systemImage: "italic") { applyFormat(.italic, to: currentSelection) }
            Button("Insert Link", systemImage: "link") {
                linkAddress = ""
                linkSelection = currentSelection
            }
            Divider()
            Button("Bulleted List", systemImage: "list.bullet") { applyFormat(.bullets, to: currentSelection) }
            Button("Numbered List", systemImage: "list.number") { applyFormat(.numbers, to: currentSelection) }
            Button("Checklist", systemImage: "checklist") { applyFormat(.checklist, to: currentSelection) }
        }
        .labelStyle(.iconOnly)
        .disabled(attaching)
    }

    private var currentSelection: SourceSelection {
        let source = editing.markdown
        let offsets = editing.sourceSelection.filter { Range($0, in: source) != nil }
        return SourceSelection(source: source, ranges: offsets.isEmpty
                               ? [NSRange(location: source.utf16.count, length: 0)] : offsets)
    }

    private var sourceSelection: Binding<[NSRange]> {
        Binding(get: { editing.sourceSelection }, set: { editing.sourceSelection = $0 })
    }

    private var linkURL: URL? {
        let value = linkAddress.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: value), ExternalLink.isWebURL(url) else { return nil }
        return url
    }

    private func applyFormat(_ format: MarkdownFormatting, to selection: SourceSelection) {
        guard canEditBody, selection.source.utf8.elementsEqual(editing.markdown.utf8),
              let result = format.apply(to: selection.source, selections: selection.ranges) else { return }
        editing.replaceMarkdown(result.source, expecting: selection.source, selection: result.selections)
    }

    private var linkCompletion: ReaderNoteLinkCompletion? {
        guard editorFocused, canEditBody,
              let completion = ReaderNoteLinkCompletion(in: editing.markdown, selection: editing.sourceSelection),
              completion.range != dismissedLinkCompletion else { return nil }
        return completion
    }

    @ViewBuilder
    private var linkSuggestions: some View {
        if let completion = linkCompletion {
            let choices = completion.choices(origin: editing.base, notes: linkNotes, notebooks: notebooks)
            let snapshot = editing.markdown
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text("Link to Note").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                    Spacer()
                    Button("Dismiss Link Suggestions", systemImage: "xmark") { dismissedLinkCompletion = completion.range }
                        .labelStyle(.iconOnly)
                        .keyboardShortcut(.cancelAction)
                }
                if choices.isEmpty {
                    Text("No matching notes or passages").font(.callout).foregroundStyle(.secondary)
                } else {
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 2) {
                            ForEach(choices) { choice in
                                Button {
                                    acceptLink(choice, completion: completion, in: snapshot)
                                } label: {
                                    HStack {
                                        Text(choice.label).lineLimit(1)
                                        Spacer()
                                        if let line = choice.destination.line {
                                            Text("\(choice.destination.title) · \(choice.destination.notebook) · Line \(line)")
                                                .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                                        } else {
                                            Text(choice.destination.notebook)
                                                .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                                        }
                                    }
                                    .padding(.vertical, 4)
                                    .contentShape(Rectangle())
                                }
                                .accessibilityIdentifier("NoteLinkCompletionChoice")
                            }
                        }
                    }
                    .frame(height: min(CGFloat(choices.count) * 32, 144))
                }
            }
            .buttonStyle(.plain)
            .padding(10)
            .background(.regularMaterial, in: .rect(cornerRadius: 10))
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("NoteLinkSuggestions")
        }
    }

    private func editorFocusChanged(_ focused: Bool) {
        editorFocused = focused
        if !focused { dismissedLinkCompletion = nil }
    }

    private func acceptLink(_ choice: ReaderNoteLinkCompletion.Choice, completion: ReaderNoteLinkCompletion, in snapshot: String) {
        guard canEditBody, editing.markdown.utf8.elementsEqual(snapshot.utf8),
              ReaderNoteLinkCompletion(in: snapshot, selection: editing.sourceSelection)?.range == completion.range,
              let range = Range(completion.range, in: snapshot),
              let target = linkNotes.first(where: { $0.id == choice.destination.noteID })?.current,
              target.isPrivate == editing.base.isPrivate else { return }
        let beforeSelection = editing.sourceSelection
        let offset = snapshot.utf8.distance(from: snapshot.utf8.startIndex, to: range.lowerBound)
        var reference = choice.reference
        var proposed = snapshot.replacingCharacters(in: range, with: reference)
        var bytes = offset..<(offset + reference.utf8.count)
        guard var binding = ReaderNoteLinkBinding(source: bytes, destination: choice.destination, revision: target) else { return }
        if !ReaderNoteLinkBinding.validLinkRanges(in: Data(proposed.utf8)).contains(bytes) {
            let block = binding.targetBlock.map { "^" + $0.id.uuidString } ?? ""
            reference = "[[" + target.noteID.uuidString + block + "]]"
            proposed = snapshot.replacingCharacters(in: range, with: reference)
            bytes = offset..<(offset + reference.utf8.count)
            binding.noteBytes = bytes
        }
        let afterSelection = [NSRange(location: completion.range.location + reference.utf16.count, length: 0)]
        completingLink = true
        Task {
            defer { completingLink = false }
            do {
                let edit = try await editing.completeLink(binding, replacing: snapshot, with: proposed, targetRevision: target.id)
                editing.sourceSelection = afterSelection
                editing.registerLinkUndo(from: edit.after, to: edit.before,
                                         currentSelection: afterSelection, restoredSelection: beforeSelection)
            } catch { editing.linkCompletionError = error.localizedDescription }
        }
    }

    @ViewBuilder
    private var noteContent: some View {
        if preview {
            notePreview
        } else {
            ReaderRawMarkdownEditor(text: Binding(get: { editing.markdown }, set: { value in
                editing.replaceMarkdown(value, expecting: editing.markdown)
            }),
                                    identifier: "MarkdownSource", selection: sourceSelection, undo: editing.undoManager,
                                    editable: canEditBody,
                                    accessibilityName: String(appLocalized: "Markdown Source"),
                                    viewport: sourceViewport, viewportRestoration: viewportRestoration,
                                    focusChanged: { if !preview { editorFocusChanged($0) } },
                                    commitEdit: { value, previous, selection in
                editing.replaceMarkdown(value, expecting: previous, selection: selection)
            })
        }
    }

    private var notePreview: some View {
        let embeds = networkLibrary.map { library in
            ReaderNoteEmbedEnvironment(library: library, revision: editing.base, refresh: noteLinksRevision,
                                       openNote: openEmbeddedNote, openPDF: openAnswerCitation,
                                       confirm: { target, embed, origin, source in
                guard let occurrence = embed.match.sourceBytes(in: source) else { throw ReaderNoteError.versionsChanged }
                if origin.noteID == editing.base.noteID {
                    try await editing.confirmEmbed(target, occurrence: occurrence, in: source)
                } else {
                    _ = try await library.confirmNoteEmbed(target, occurrence: occurrence, in: origin.id, noteID: origin.noteID)
                    ReaderNoteEditing.didSave()
                }
            })
        }
        let passage = searchPassage
        return ReaderMarkdownPreview(markdown: editing.markdown, narration: editing.narration,
                                     passage: passage, passageReady: { revealedPassage = passage?.id },
                                     shouldRevealPassage: passage?.id != revealedPassage,
                                     noteImages: availableAttachments,
                                     openNoteLink: openNoteLink, previewNoteLink: previewNoteLink, embeds: embeds,
                                     aiCitationRevision: editing.base, openAICitation: { link, source in
            guard editing.markdown.utf8.elementsEqual(source.utf8),
                  editing.base.aiCitation(link.source) == link.citation else { return }
            openAnswerCitation(link.citation)
        }, noteViewport: previewViewport, viewportRestoration: viewportRestoration,
                                     sourceSelection: sourceSelection, publishesReadingCommands: true)
        // The passage can become stale on the first edit. Only a new navigation request should remount the editor.
        .id(searchFocus?.id)
    }

    private var versionPicker: some View {
        HStack {
            Menu("Multiple Versions") {
                ForEach(Array(versions.enumerated()), id: \.element.id) { index, version in
                    Button {
                        editing.open(version)
                    } label: {
                        let symbol = version.id == editing.base.id ? "checkmark" : "doc.text"
                        if let count = version.aiAnswerBlocks?.count, count > 0 {
                            Label("Version \(index + 1) · AI answers: \(count)", systemImage: symbol)
                        } else {
                            Label("Version \(index + 1)", systemImage: symbol)
                        }
                    }
                }
            }
            .disabled(editing.hasEdits || editing.saving)
            Button("Use This Version") {
                editing.flush(resolving: Set(versions.map(\.id)))
            }
            .disabled(editing.saving || !versions.contains(where: { $0.id == editing.base.id }))
        }
        .padding([.horizontal, .bottom], 12)
    }
}

private struct ReaderPersonalMarkdownFile: FileDocument {
    static let contentType = UTType(filenameExtension: "md", conformingTo: .plainText) ?? .plainText
    static var readableContentTypes: [UTType] { [contentType, .folder] }
    let note: ReaderNoteExport

    init(_ note: ReaderNoteExport) { self.note = note }

    init(configuration: ReadConfiguration) throws {
        guard let source = configuration.file.regularFileContents else { throw CocoaError(.fileReadCorruptFile) }
        note = .init(source: source, workspace: nil)
    }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        if let directory = note.directory { return try FileWrapper(url: directory, options: []) }
        return FileWrapper(regularFileWithContents: note.source)
    }
}

#if os(iOS)
private struct ReaderNotePhoto: Transferable {
    let workspace: ReaderBackupWorkspace
    let url: URL

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(importedContentType: .image) { received in
            let workspace = try ReaderBackupWorkspace()
            let url = workspace.directory.appending(path: received.file.lastPathComponent)
            try FileManager.default.copyItem(at: received.file, to: url)
            return Self(workspace: workspace, url: url)
        }
    }
}
#endif
