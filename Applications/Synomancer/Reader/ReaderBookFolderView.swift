import SwiftUI
import UniformTypeIdentifiers

struct ReaderBookFolderInspection {
    struct Request: Equatable {
        enum Action: Equatable { case open, register }

        let id = UUID()
        let entryID: String
        let action: Action
    }

    let entry: ReaderBookFolder.Entry
    let path: String
    var bookID: String?
}

struct ReaderBookFolderView: View {
    let library: ReaderLibrary
    let location: String?
    let scope: ReaderBookFolder.ListingScope
    let title: String?
    let categories: [ReaderBookFolder.Location]
    let thumbnails: Bool
    let snapshot: ReaderLibrarySnapshot
    let query: String
    let formatFilter: String
    let opensIndependently: Bool
    let showsInspector: Bool
    @Binding var inspection: ReaderBookFolderInspection?
    let inspectionRequest: ReaderBookFolderInspection.Request?
    let openSettings: () -> Void
    let openDirect: (ReaderDirectBook) -> Void
    let open: (ReaderBook) -> Void

    private struct MoveRequest {
        let entry: ReaderBookFolder.Entry
        let category: ReaderBookFolder.Location
    }

    private enum RegistrationChoice {
        case cancel, newBook, revision(ReaderBook)
    }

    private struct RegistrationPrompt: Identifiable {
        let id = UUID()
        let filename: String
        let title: String
        let duplicate: ReaderBook?
        let revisionTargets: [ReaderBook]
    }

    @State private var stopping: ReaderBookFolder.MoveIssue?
    @State private var moveRequest: MoveRequest?
    @State private var inboxDestination: ReaderBookFolder.Location?
    @State private var listingRevision = UUID()
    @State private var refreshTrigger = UUID()
    @State private var loading = true
    @State private var listing: ReaderBookFolder.Listing?
    @Environment(\.scenePhase) private var scenePhase
    @State private var readOnlyShelf = false
    @State private var renewingShelf = false
    @State private var selection = Set<String>()
    @State private var work: Task<Void, Never>?
    @State private var opening: String?
    @State private var error: String?
    @State private var registrationPrompt: RegistrationPrompt?
    @State private var registrationChoice = RegistrationChoice.cancel
    @State private var registrationResponse: CheckedContinuation<RegistrationChoice, Never>?

    private var entries: [ReaderBookFolder.Entry] {
        let filter = scope
        guard let listing else { return [] }
        if filter == .all, query.isEmpty, formatFilter.isEmpty { return listing.entries }
        return listing.entries.filter {
            filter.includes($0) && (query.isEmpty || $0.relativePath.localizedStandardContains(query)) &&
                (formatFilter.isEmpty || $0.format.rawValue == formatFilter)
        }
    }

    var body: some View {
        Group {
            if let listing {
                let heading = title ?? (scope == .inbox ? "Inbox" : listing.displayName)
                VStack(spacing: 0) {
                    HStack {
                        Label(heading, systemImage: "folder")
                            .font(.headline)
                            .lineLimit(1)
                        Spacer()
                        Button("Refresh Books", systemImage: "arrow.clockwise") { run { try await refresh() } }
                            .labelStyle(.iconOnly)
                            .help("Refresh Books")
                        if !ReaderLibrary.usesFixedIPadWorkDirectory || readOnlyShelf {
                            Menu("Book Folder", systemImage: "ellipsis.circle") {
                                if !ReaderLibrary.usesFixedIPadWorkDirectory {
                                    Button("在设置中选择工作目录…", action: openSettings)
                                }
                                if readOnlyShelf {
                                    Button("核验并重新授权旧书架…", systemImage: "folder") { renewingShelf = true }
                                }
                            }
                            .labelStyle(.iconOnly)
                        }
                    }
                    .padding()
                    .disabled(work != nil)
                    if listing.writable {
                        HStack {
                            Spacer()
                            Button("登记所选（\(selection.count)）") {
                                register(entries.filter { selection.contains($0.id) && !$0.registered }, in: listing)
                            }
                                .disabled(selection.isEmpty)
                        }
                        .padding(.horizontal).disabled(work != nil)
                        if !opensIndependently {
                            Text(!categories.contains(where: { !$0.id.isEmpty }) ? "打开待登记书籍即可登记。"
                                 : "打开待登记书籍即可登记。用已登记书籍旁的文件夹按钮移动到其他分类或 Inbox。")
                                .font(.caption).foregroundStyle(.secondary).padding(.horizontal).padding(.bottom, 8)
                        }
                    }
                    if listing.unresolved > 0 {
                        Text("有 \(listing.unresolved) 个临时文件无法确认归属或仍被占用，已保留。").foregroundStyle(.orange)
                    }
                    if let issue = listing.moveIssues.first {
                        HStack {
                            Label("有 \(listing.moveIssues.count) 项移动未完成。检查文件和目录授权后刷新。\(issue.message)",
                                  systemImage: "exclamationmark.triangle")
                                .font(.caption).foregroundStyle(.orange)
                            Button("停止恢复…") { stopping = issue }.disabled(work != nil)
                        }
                        .padding(.horizontal)
                    }
                    let visible = entries
                    if visible.isEmpty {
                        ContentUnavailableView(query.isEmpty && formatFilter.isEmpty ? "No Books in This Folder" : "No Matching Books",
                                               systemImage: "books.vertical")
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    } else if thumbnails {
                        ReaderShelfGrid {
                            ForEach(visible) { entry in
                                InspectedEntry(library: library, entry: entry, revision: listingRevision) { current, cover in
                                    folderCard(current, cover: cover, in: listing)
                                }
                                .id(CoverSource(library: ObjectIdentifier(library), root: listing.root,
                                                inbox: listing.siblingInbox, entry: entry))
                            }
                        }
                        .disabled(work != nil)
                    } else {
                        List(visible) { entry in
                            InspectedEntry(library: library, entry: entry, revision: listingRevision) { current, _ in
                                folderRow(current, in: listing)
                            }
                            .disabled(work != nil)
                        }
                    }
                }
            } else if loading {
                ProgressView()
            } else {
                ContentUnavailableView {
                    Label("Book Folder", systemImage: "folder")
                } description: {
                    if location == nil && ReaderLibrary.usesFixedIPadWorkDirectory {
                        Text("暂时无法读取「文件 → 在我的 iPad 上 → Synomancer」。")
                    } else if location == nil {
                        Text("请在设置中选择工作目录。")
                    } else if location == "" {
                        Text("请在设置中检查书库的存储位置。")
                    } else {
                        Text("分类目录暂不可用。请检查文件提供方或切换到主目录。")
                    }
                } actions: {
                    if location == nil || location == "" {
                        if !ReaderLibrary.usesFixedIPadWorkDirectory {
                            Button("在设置中选择工作目录…", action: openSettings).disabled(work != nil)
                        }
                        if readOnlyShelf {
                            Button("核验并重新授权旧书架…") { renewingShelf = true }.disabled(work != nil)
                        }
                    }
                }
            }
        }
        .sheet(isPresented: $renewingShelf, onDismiss: { run { try await refresh() } }) {
            ReaderShelfRenewalView(library: library, account: ReaderCloudController.shared.libraryRevision)
        }
        .confirmationDialog("停止恢复这项移动？", isPresented: Binding(
            get: { stopping != nil }, set: { if !$0 { stopping = nil } }
        ), titleVisibility: .visible, presenting: stopping) { issue in
            Button("停止恢复", role: .destructive) {
                run {
                    try await library.stopMoveRecovery(issue.operation)
                    try await refresh()
                }
            }
            Button("取消", role: .cancel) {}
        } message: { issue in
            Text("\(issue.message)\n将保留现有文件和当前书目关联，只清除此项移动的恢复记录。")
        }
        .confirmationDialog("移动到其他存储位置？", isPresented: Binding(
            get: { moveRequest != nil }, set: { if !$0 { moveRequest = nil } }
        ), titleVisibility: .visible, presenting: moveRequest) { request in
            Button("移动到「\(request.category.displayName)」") {
                run {
                    opening = request.entry.id
                    defer { opening = nil }
                    try await library.moveInboxBook(request.entry, to: request.category)
                    NotificationCenter.default.post(name: .readerLibraryChanged, object: nil)
                    try await refresh()
                }
            }
            Button("取消", role: .cancel) {}
        } message: { request in
            Text("将「\(request.entry.filename)」移至 \(request.category.destination?.userVisiblePath ?? "")。核验成功后移除原位置的文件，保留阅读进度和批注。同名异版会自动改名。")
        }
        .onChange(of: query) {
            selection.removeAll()
            clearHiddenInspection()
        }
        .onChange(of: formatFilter) {
            selection.removeAll()
            clearHiddenInspection()
        }
        .onChange(of: inspectionRequest) {
            guard showsInspector, let inspectionRequest, inspection?.entry.id == inspectionRequest.entryID,
                  let listing, let entry = entries.first(where: { $0.id == inspectionRequest.entryID }) else { return }
            switch inspectionRequest.action {
            case .open: openEntry(entry, in: listing)
            case .register: register([entry], in: listing)
            }
        }
        .task(id: inspection?.entry.id) {
            guard let selected = inspection, selected.bookID == nil else { return }
            let owner = try? await library.linkedOwner(for: selected.entry, inHomeFolder: location == nil)
            guard !Task.isCancelled, inspection?.entry.id == selected.entry.id, let owner else { return }
            inspection?.bookID = owner.id
        }
        .task(id: refreshTrigger) {
            guard work == nil else { return }
            if listing != nil {
                do { try await Task.sleep(for: .milliseconds(100)) } catch { return }
            }
            if listing == nil, let location {
                let cached = try? await library.cachedBookFolderListing(location: location, scope: scope)
                guard !Task.isCancelled, work == nil else { return }
                listing = cached
            }
            guard work == nil else { return }
            do { try await refresh(automatic: true) }
            catch is CancellationError {}
            catch { if !Task.isCancelled { self.error = error.localizedDescription } }
        }
        .onChange(of: scenePhase) {
            if scenePhase == .active { refreshTrigger = UUID() }
        }
        .onReceive(NotificationCenter.default.publisher(for: ReaderBookFolder.changed)) { _ in
            if scenePhase == .active && selection.isEmpty && moveRequest == nil { refreshTrigger = UUID() }
        }
        .onReceive(NotificationCenter.default.publisher(for: .readerLibraryChanged)) { event in
            guard !(event.object is ReaderShelfChange) else { return }
            if work == nil { refreshTrigger = UUID() }
        }
        .onDisappear {
            work?.cancel()
            registrationPrompt = nil
            finishRegistrationPrompt()
        }
        .sheet(item: $registrationPrompt, onDismiss: finishRegistrationPrompt) { prompt in
            RegistrationSheet(prompt: prompt, dismiss: dismissRegistrationPrompt)
        }
        .alert("Book Folder", isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(error ?? "")
        }
    }

    private struct CoverSource: Hashable {
        let library: ObjectIdentifier
        let root: URL?
        let inbox: URL?
        let entry: ReaderBookFolder.Entry
    }

    // SwiftUI starts these tasks only for visible rows and the grid's prefetch window.
    private struct InspectedEntry<Content: View>: View {
        let library: ReaderLibrary
        let entry: ReaderBookFolder.Entry
        let revision: UUID
        let content: (ReaderBookFolder.Entry, ReaderBookFolder.Entry) -> Content
        @State private var inspected: (revision: UUID, entry: ReaderBookFolder.Entry)?

        var body: some View {
            let current = inspected.flatMap { $0.revision == revision ? $0.entry : nil }
            // A directory refresh must invalidate the action target immediately.
            // Only the cover may retain the last inspection of the same source.
            content(current ?? entry, inspected?.entry ?? entry)
                .task(id: revision) {
                    guard entry.needsInspection, current == nil else { return }
                    let updated = try? await library.inspectBookFolderEntry(entry)
                    guard !Task.isCancelled else { return }
                    inspected = updated.map { (revision, $0) }
                }
        }
    }

    private func folderCard(_ entry: ReaderBookFolder.Entry, cover: ReaderBookFolder.Entry,
                            in listing: ReaderBookFolder.Listing) -> some View {
        let book = cover.fingerprint.flatMap { snapshot.book(id: $0) }
        return VStack(alignment: .leading, spacing: 7) {
            Button { choose(entry, in: listing) } label: {
                VStack(alignment: .leading, spacing: 7) {
                    ReaderShelfCover(entry: cover, listing: listing, library: library, book: book,
                                     revision: listingRevision)
                        .equatable()
                    Text(entry.title).lineLimit(2).font(.headline)
                    if !entry.parent.isEmpty {
                        Text(verbatim: listing.displayParent(for: entry)).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    }
                }
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(entry.title)
            .accessibilityAddTraits(isInspected(entry) ? .isSelected : [])
            HStack(spacing: 5) {
                selectionButton(entry, in: listing)
                entryStatus(entry, in: listing)
                Spacer(minLength: 0)
                entryMenu(entry, in: listing)
            }
            .font(.caption)
        }
        .padding(5)
        .background(isInspected(entry) || selection.contains(entry.id) ? Color.accentColor.opacity(0.13) : Color.clear,
                    in: .rect(cornerRadius: 8))
        .help(entry.relativePath)
    }



    private func folderRow(_ entry: ReaderBookFolder.Entry, in listing: ReaderBookFolder.Listing) -> some View {
        HStack {
            selectionButton(entry, in: listing)
            Button { choose(entry, in: listing) } label: {
                HStack(spacing: 12) {
                    Image(systemName: entry.format == .pdf ? "doc.richtext" : "book.closed")
                        .foregroundStyle(.secondary)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(entry.title).font(.headline).lineLimit(2)
                        Text(verbatim: listing.displayPath(for: entry))
                            .font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                    }
                    Spacer()
                    entryStatus(entry, in: listing)
                }
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .accessibilityAddTraits(isInspected(entry) ? .isSelected : [])
            entryMenu(entry, in: listing)
        }
        .listRowBackground(isInspected(entry) ? Color.accentColor.opacity(0.13) : Color.clear)
    }

    @ViewBuilder
    private func entryStatus(_ entry: ReaderBookFolder.Entry, in listing: ReaderBookFolder.Listing) -> some View {
        if entry.requiresDownload {
            Label(opensIndependently ? "待下载" : "下载后登记",
                  systemImage: "icloud.and.arrow.down").font(.caption)
        } else if listing.writable && !entry.needsInspection {
            Text(entry.registered ? "已登记" : "待登记").font(.caption)
        }
        if opening == entry.id {
            ProgressView().controlSize(.small).accessibilityLabel("Opening book")
        } else {
            Text(entry.format.rawValue.uppercased()).font(.caption).foregroundStyle(.secondary)
        }
    }

    @ViewBuilder
    private func selectionButton(_ entry: ReaderBookFolder.Entry, in listing: ReaderBookFolder.Listing) -> some View {
        if listing.writable && !entry.registered && !entry.needsInspection {
            Button {
                if !selection.insert(entry.id).inserted { selection.remove(entry.id) }
            } label: {
                Image(systemName: selection.contains(entry.id) ? "checkmark.circle.fill" : "circle")
            }
            .accessibilityLabel("选择待登记书籍")
            .buttonStyle(.plain)
        }
    }

    @ViewBuilder
    private func entryMenu(_ entry: ReaderBookFolder.Entry, in listing: ReaderBookFolder.Listing) -> some View {
        let destinations = categories.filter { !$0.id.isEmpty }
        let available = entry.inInbox ? [inboxDestination].compactMap { $0 } + destinations : destinations
        let targets = listing.writable && entry.registered && entry.expectedFingerprint == entry.fingerprint ? available.filter {
            $0.writable && (entry.location != $0.id || (entry.location.isEmpty && !entry.inInbox))
        } : []
        if opensIndependently {
            Menu("Book Actions", systemImage: "ellipsis") {
                Button("登记", systemImage: "books.vertical") { register([entry], in: listing) }
                if !targets.isEmpty {
                    Menu("移动到其他存储位置", systemImage: "folder.badge.plus") {
                        moveActions(entry, to: targets)
                    }
                }
            }
            .labelStyle(.iconOnly)
            .menuIndicator(.hidden)
            .fixedSize()
        } else if !targets.isEmpty {
            Menu("移动到其他存储位置", systemImage: "folder.badge.plus") { moveActions(entry, to: targets) }
                .labelStyle(.iconOnly)
                .fixedSize()
                .help("移动到其他存储位置")
        }
    }

    private func moveActions(_ entry: ReaderBookFolder.Entry, to targets: [ReaderBookFolder.Location]) -> some View {
        ForEach(targets) { category in
            Button(category.displayName) { moveRequest = MoveRequest(entry: entry, category: category) }
                .disabled(category.url == nil)
        }
    }

    private func isInspected(_ entry: ReaderBookFolder.Entry) -> Bool {
        showsInspector && inspection?.entry.id == entry.id
    }

    private func choose(_ entry: ReaderBookFolder.Entry, in listing: ReaderBookFolder.Listing) {
        if !showsInspector || isInspected(entry) {
            openEntry(entry, in: listing)
        } else {
            inspection = .init(entry: entry, path: listing.displayPath(for: entry), bookID: entry.fingerprint)
        }
    }

    private func openEntry(_ entry: ReaderBookFolder.Entry, in listing: ReaderBookFolder.Listing) {
        run {
            opening = entry.id
            defer { opening = nil }
            if opensIndependently {
                let file: ReaderDirectBook
                if location == nil {
                    guard let root = listing.root else { throw ReaderBookFolder.Failure.unavailable }
                    file = try await library.openLocalBookWorkspaceEntry(entry, from: root)
                } else {
                    file = try await library.openBookFolderFile(entry)
                }
                try Task.checkCancellation()
                openDirect(file)
            } else {
                let book: ReaderBook?
                if let owner = try await library.linkedOwner(for: entry) {
                    book = owner
                } else if entry.registered {
                    book = try await library.openBookFolderEntry(entry, expected: entry.fingerprint)
                } else {
                    book = try await registerEntry(entry, in: listing)
                }
                try Task.checkCancellation()
                if let book { open(book) }
            }
            try await refresh()
        }
    }

    private func register(_ chosen: [ReaderBookFolder.Entry], in listing: ReaderBookFolder.Listing) {
        run {
            var failures = [String]()
            for entry in chosen {
                try Task.checkCancellation()
                do {
                    if let book = try await registerEntry(entry, in: listing), inspection?.entry.id == entry.id {
                        inspection?.bookID = book.id
                    }
                }
                catch is CancellationError { throw CancellationError() }
                catch { failures.append(entry.filename + " · " + error.localizedDescription) }
            }
            NotificationCenter.default.post(name: .readerLibraryChanged, object: nil)
            ReaderCloudController.shared.requestSync()
            try await refresh()
            if !failures.isEmpty { error = failures.joined(separator: "\n") }
        }
    }

    private func registerEntry(_ entry: ReaderBookFolder.Entry, in listing: ReaderBookFolder.Listing) async throws -> ReaderBook? {
        let home = location == nil ? listing.root : nil
        guard location != nil || home != nil else { throw ReaderBookFolder.Failure.unavailable }
        let preview = try await library.previewBookRegistration(entry, home: home)
        let choice: RegistrationChoice
        if preview.duplicate != nil || !preview.matches.isEmpty {
            choice = await askRegistration(entry, preview: preview, duplicate: preview.duplicate)
        } else {
            choice = .newBook
        }
        try Task.checkCancellation()
        let revision: ReaderBook?
        switch choice {
        case .cancel: return nil
        case .newBook: revision = nil
        case .revision(let book): revision = book
        }
        switch try await library.registerFolderBook(entry, home: home, locally: opensIndependently,
                                                   preview: preview, revisionOf: revision) {
        case .registered(let book): return book
        case .duplicate(let book):
            _ = await askRegistration(entry, preview: preview, duplicate: book)
            return nil
        }
    }

    private func askRegistration(_ entry: ReaderBookFolder.Entry, preview: ReaderLibrary.BookRegistration,
                                 duplicate: ReaderBook?) async -> RegistrationChoice {
        guard !Task.isCancelled else { return .cancel }
        let targets = preview.matches.filter { preview.supportsRevision(of: $0) }
        return await withCheckedContinuation { reply in
            registrationResponse = reply
            registrationChoice = .cancel
            registrationPrompt = .init(filename: entry.filename, title: preview.title, duplicate: duplicate,
                                       revisionTargets: targets)
        }
    }

    private func dismissRegistrationPrompt(_ choice: RegistrationChoice) {
        registrationChoice = choice
        registrationPrompt = nil
    }

    private func finishRegistrationPrompt() {
        let response = registrationResponse
        registrationResponse = nil
        response?.resume(returning: registrationChoice)
    }

    private struct RegistrationSheet: View {
        let prompt: RegistrationPrompt
        let dismiss: (RegistrationChoice) -> Void
        @State private var selectedID: String?

        private var target: ReaderBook? {
            if prompt.revisionTargets.count == 1 { return prompt.revisionTargets.first }
            return prompt.revisionTargets.first { $0.id == selectedID }
        }

        var body: some View {
            VStack(alignment: .leading, spacing: 12) {
                ViewThatFits(in: .vertical) {
                    message.fixedSize(horizontal: false, vertical: true)
                    ScrollView { message }
                        .scrollBounceBehavior(.basedOnSize)
                }
                if prompt.duplicate != nil {
                    Button("OK") { dismiss(.cancel) }
                        .keyboardShortcut(.defaultAction)
                        .frame(maxWidth: .infinity, alignment: .trailing)
                } else {
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 12) {
                            Button("Cancel", role: .cancel) { dismiss(.cancel) }.keyboardShortcut(.cancelAction)
                            Spacer(minLength: 0)
                            importButtons
                        }
                        .fixedSize(horizontal: true, vertical: false)
                        VStack(alignment: .trailing, spacing: 8) {
                            importButtons
                            Button("Cancel", role: .cancel) { dismiss(.cancel) }.keyboardShortcut(.cancelAction)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .trailing)
                }
            }
            .frame(idealWidth: prompt.duplicate == nil ? 400 : 340, maxWidth: 460, alignment: .leading)
            .padding(20)
            .interactiveDismissDisabled()
            .presentationSizing(.fitted)
        }

        private var message: some View {
            VStack(alignment: .leading, spacing: 8) {
                if let book = prompt.duplicate {
                    Text(book.removedAt == nil ? "书库中已存在该书籍" : "书库废纸篓中已存在该书籍").font(.headline)
                    Text("「\(prompt.filename)」与《\(book.title)》的内容相同。")
                } else {
                    Text("书库中已有同名书籍").font(.headline)
                    Text("《\(prompt.title)》与书库中的书籍同名，内容不同。")
                    if prompt.revisionTargets.isEmpty {
                        Text("同名书籍的格式不支持导入这份修订。")
                            .foregroundStyle(.secondary)
                    } else if prompt.revisionTargets.count == 1, let target {
                        VStack(alignment: .leading, spacing: 3) {
                            Text("修订归入").font(.caption).foregroundStyle(.secondary)
                            Text(bookLabel(target))
                        }
                    } else {
                        Picker("修订归入", selection: $selectedID) {
                            Text("选择原书").tag(String?.none)
                            ForEach(prompt.revisionTargets) { book in
                                Text(bookLabel(book)).tag(Optional(book.id))
                            }
                        }
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }

        @ViewBuilder
        private var importButtons: some View {
            Button("导入新书") { dismiss(.newBook) }
            if !prompt.revisionTargets.isEmpty {
                Button("作为修订版导入") {
                    if let target { dismiss(.revision(target)) }
                }.disabled(target == nil)
            }
        }

        private func bookLabel(_ book: ReaderBook) -> String {
            [book.title, book.author, book.format.rawValue.uppercased(), book.addedAt.formatted()]
                .filter { !$0.isEmpty }.joined(separator: " · ")
        }
    }

    private func refresh(automatic: Bool = false) async throws {
        defer { if !Task.isCancelled { loading = false } }
        let updated: ReaderBookFolder.Listing?
        do {
            readOnlyShelf = location == "" ? try await library.hasReadOnlyShelf() : false
            inboxDestination = location == "" || location == ReaderBookFolder.localInbox
                ? try? await library.homeBookImportLocation() : nil
            if let location { updated = try await library.bookFolderListing(location: location, browsing: scope) }
            else { updated = try await library.localBookWorkspaceListing() }
        }
        catch {
            guard !Task.isCancelled, !automatic || work == nil else { throw CancellationError() }
            listing = nil
            inspection = nil
            throw error
        }
        try Task.checkCancellation()
        if automatic && (work != nil || !selection.isEmpty || moveRequest != nil) { return }
        if loading, listing != nil, listing?.entries == updated?.entries,
           listing?.root == updated?.root, listing?.siblingInbox == updated?.siblingInbox,
           listing?.writable == updated?.writable {
            listing = updated
            return
        }
        selection.removeAll()
        listingRevision = UUID()
        listing = updated
        clearHiddenInspection()
    }

    private func clearHiddenInspection() {
        if let inspection, !entries.contains(where: { $0.id == inspection.entry.id }) { self.inspection = nil }
    }

    private func run(_ action: @escaping @MainActor () async throws -> Void) {
        guard work == nil else { return }
        refreshTrigger = UUID()
        work = Task {
            defer { work = nil }
            do { try await action() }
            catch is CancellationError {}
            catch { if !Task.isCancelled { self.error = error.localizedDescription } }
        }
    }
}

struct ReaderShelfRenewalView: View {
    let library: ReaderLibrary
    let account: UUID
    @Environment(\.dismiss) private var dismiss
    @State private var review: ReaderLibrary.ShelfReview?
    @State private var choosing = false
    @State private var work: Task<Void, Never>?
    @State private var issue: String?
    private let cloud = ReaderCloudController.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("核验旧书架").font(.title2.bold())
            Text("请选择原书架根目录。按原相对路径逐本核对内容，保留书目、批注和阅读进度。")
                .font(.callout).foregroundStyle(.secondary)
            Button("选择原书架目录…") { choosing = true }.disabled(work != nil)
            if let review {
                Text(verbatim: review.root.userVisiblePath).font(.caption).textSelection(.enabled)
                Text("已核验 \(review.verified) / \(review.entries.count) 本原件").font(.headline)
                List(review.entries) { item in
                    HStack {
                        VStack(alignment: .leading) {
                            Text(verbatim: item.title).lineLimit(2)
                            Text(verbatim: item.path).font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Text(verbatim: item.state.rawValue)
                            .foregroundStyle(item.state == .verified ? Color.green : Color.orange)
                    }
                }.frame(minHeight: 130)
                if !review.canConfirm {
                    Text("无法确认这是原书架。请检查目录或先下载至少一本原件，再重新选择。").foregroundStyle(.orange)
                } else if review.verified < review.entries.count {
                    Text("未通过的书仍保留原路径。请在书籍详情的「核验与定位文件…」中找回原件。")
                        .font(.callout).foregroundStyle(.secondary)
                }
            } else {
                Spacer()
            }
            if let issue { Text(verbatim: issue).font(.callout).foregroundStyle(.orange) }
            HStack {
                if work != nil { ProgressView().controlSize(.small); Text("正在核验…") }
                Spacer()
                Button("取消") { work?.cancel(); dismiss() }.keyboardShortcut(.cancelAction)
                if let review {
                    Button("确认只读授权") {
                        run {
                            try await library.renewShelf(review)
                            guard account == cloud.libraryRevision else { return }
                            NotificationCenter.default.post(name: .readerLibraryChanged, object: nil)
                            dismiss()
                        }
                    }.disabled(work != nil || !review.canConfirm).buttonStyle(.borderedProminent)
                }
            }
        }
        .padding()
        #if os(macOS)
        .frame(minWidth: 520, idealWidth: 580, minHeight: 420, idealHeight: 510)
        #endif
        .fileImporter(isPresented: $choosing, allowedContentTypes: [.folder]) { result in
            do {
                let access = ReaderImportSource(try result.get())
                review = nil
                run {
                    defer { withExtendedLifetime(access) {} }
                    let preview = try await library.previewShelfRenewal(access.url, writable: false)
                    try Task.checkCancellation()
                    guard account == cloud.libraryRevision else { return }
                    review = preview
                }
            } catch { issue = error.localizedDescription }
        }
        .onChange(of: cloud.libraryRevision) { work?.cancel(); dismiss() }
        .onDisappear { work?.cancel() }
    }

    private func run(_ action: @escaping @MainActor () async throws -> Void) {
        guard work == nil, account == cloud.libraryRevision else { return }
        issue = nil
        work = Task {
            defer { work = nil }
            do { try await action() }
            catch is CancellationError {}
            catch { review = nil; issue = error.localizedDescription }
        }
    }
}

struct ReaderImportPreview: View {
    let plan: ReaderBookFolder.Plan
    let opening: Bool
    let confirm: ([UUID: String], Set<UUID>) -> Void
    @State private var moving = Set<UUID>()
    @Environment(\.dismiss) private var dismiss
    @State private var batch = "default"
    @State private var overrides = [UUID: String]()

    private func destination(_ item: ReaderBookFolder.Plan.Item) -> ReaderBookFolder.Location? {
        if item.inboxEntry != nil { return plan.locations.first { $0.id == ReaderBookFolder.home } }
        let id = category(for: item)
        if let entry = item.existing {
            if !moving.contains(item.id) { return plan.locations.first { $0.id == entry.location } }
            if id == ReaderBookFolder.Plan.localOnly { return nil }
            if id == entry.location && (!id.isEmpty || entry.inInbox) { return nil }
        } else if let place = item.inPlace { return place }
        return plan.locations.first { $0.id == id }
    }

    private func category(for item: ReaderBookFolder.Plan.Item) -> String {
        if item.inboxEntry != nil { return ReaderBookFolder.home }
        return overrides[item.id] ?? (batch == "default" ? item.defaultCategory : batch)
    }

    @ViewBuilder private var choices: some View {
        if !plan.locations.contains(where: { $0.id.isEmpty }) { Text("请选择目录").tag("") }
        ForEach(plan.locations) { location in
            Text(verbatim: location.displayName + (location.url == nil ? String(appLocalized: "（不可用）") : "")).tag(location.id)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("确认收书").font(.title2.bold())
            if plan.items.count > 1, plan.items.contains(where: { $0.inboxEntry == nil }) {
                Picker("默认分类", selection: $batch) {
                    Text("按来源选择").tag("default")
                    choices
                }
            }
            if plan.items.contains(where: { $0.inboxEntry == nil }) {
                Text("默认保留来源文件。重复书籍复用已登记的原件，同名异版自动改名。")
                    .font(.caption).foregroundStyle(.secondary)
            }
            List(plan.items) { item in
                VStack(alignment: .leading, spacing: 6) {
                    Text(verbatim: item.source.url.lastPathComponent).font(.headline)
                    if item.inboxEntry == nil, let actual = item.registeredURL {
                        Text("已登记原件").foregroundStyle(.secondary)
                        Text(verbatim: actual.userVisiblePath).font(.caption).textSelection(.enabled)
                        Toggle("移动已登记原件，核验成功后移除旧文件", isOn: Binding(
                            get: { moving.contains(item.id) },
                            set: { if $0 { moving.insert(item.id) } else { moving.remove(item.id) } }
                        ))
                    }
                    if item.inboxEntry != nil {
                        if let path = destination(item)?.destination?.userVisiblePath {
                            Text("核验后移到主目录。重复书籍复用已登记的原件。")
                                .font(.caption).foregroundStyle(.secondary)
                            Text(verbatim: path).font(.caption).textSelection(.enabled)
                        } else {
                            Text("请在设置中选择工作目录。").foregroundStyle(.orange)
                        }
                    } else if item.existing != nil && !moving.contains(item.id) {
                        Text("复用原件，保留当前位置").foregroundStyle(.secondary)
                    } else if item.inPlace != nil && item.existing == nil {
                        Text("原地登记").foregroundStyle(.secondary)
                        Text(verbatim: item.source.url.userVisiblePath).font(.caption).textSelection(.enabled)
                    } else {
                        Picker("存储位置", selection: Binding(get: { overrides[item.id] ?? (plan.items.count > 1 ? "default" : item.defaultCategory) },
                                                           set: { overrides[item.id] = $0 == "default" ? nil : $0 })) {
                            if plan.items.count > 1 { Text("跟随默认分类").tag("default") }
                            choices
                        }
                        if destination(item)?.id == ReaderBookFolder.Plan.localOnly {
                            Text("书籍和批注只保存在这台 Mac。").font(.caption).foregroundStyle(.secondary)
                        } else if let path = destination(item)?.destination?.userVisiblePath {
                            Text(verbatim: path).font(.caption).textSelection(.enabled)
                        } else {
                            Text("请选择与原位置不同的可用目录，或在设置中恢复授权。").foregroundStyle(.orange)
                        }
                    }
                }.padding(.vertical, 5)
            }
            HStack {
                Spacer()
                Button("取消", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button(opening ? "收入并打开" : "确认导入") {
                    confirm(Dictionary(uniqueKeysWithValues: plan.items.map { ($0.id, category(for: $0)) }), moving)
                }
                .keyboardShortcut(.defaultAction)
                .disabled(plan.items.contains { destination($0)?.url == nil })
            }
        }
        .padding()
        #if os(macOS)
        .frame(minWidth: 490, idealWidth: 580, minHeight: 350, idealHeight: 460)
        #endif
    }
}
