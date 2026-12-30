import SwiftUI
import UniformTypeIdentifiers

struct ReaderBookFolderView: View {
    let library: ReaderLibrary
    let location: String?
    let scope: ReaderBookFolder.ListingScope
    let categories: [ReaderBookFolder.Location]
    let thumbnails: Bool
    let snapshot: ReaderLibrarySnapshot
    let query: String
    let formatFilter: String
    let openSettings: () -> Void
    let openDirect: (ReaderDirectBook) -> Void
    let open: (ReaderBook) -> Void

    private struct MoveRequest {
        let entry: ReaderBookFolder.Entry
        let category: ReaderBookFolder.Location
    }

    @State private var stopping: ReaderBookFolder.MoveIssue?
    @State private var moveRequest: MoveRequest?
    @State private var listingRevision = UUID()
    @State private var refreshTrigger = UUID()
    @State private var loading = true
    @State private var listing: ReaderBookFolder.Listing?
    @Environment(\.scenePhase) private var scenePhase
    @State private var readOnlyShelf = false
    @State private var renewingShelf = false
    @State private var inboxOnly = false
    @State private var selection = Set<String>()
    @State private var work: Task<Void, Never>?
    @State private var opening: String?
    @State private var error: String?

    private var entries: [ReaderBookFolder.Entry] {
        let filter = inboxOnly ? ReaderBookFolder.ListingScope.inbox : scope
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
                VStack(spacing: 0) {
                    HStack {
                        Label(scope == .inbox ? String(appLocalized: "收件箱") : listing.displayName, systemImage: "folder")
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
                            if location == "", scope == .all { Toggle("只看 Inbox", isOn: $inboxOnly) }
                            Spacer()
                            Button("登记所选（\(selection.count)）") { registerSelected() }
                                .disabled(selection.isEmpty)
                        }
                        .padding(.horizontal).disabled(work != nil)
                        Text(!categories.contains(where: { !$0.id.isEmpty }) ? "打开待登记书籍即可登记。"
                             : "打开待登记书籍即可登记。用已登记书籍旁的文件夹按钮移动到其他分类或 Inbox。")
                            .font(.caption).foregroundStyle(.secondary).padding(.horizontal).padding(.bottom, 8)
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
        .onChange(of: query) { selection.removeAll() }
        .onChange(of: formatFilter) { selection.removeAll() }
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
        .onDisappear { work?.cancel() }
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
            Button { openEntry(entry, in: listing) } label: {
                ReaderShelfCover(entry: cover, listing: listing, library: library, book: book,
                                 revision: listingRevision)
                    .equatable()
                    .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(entry.title)
            Text(entry.title).lineLimit(2).font(.headline)
            if !entry.parent.isEmpty {
                Text(verbatim: listing.displayParent(for: entry)).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            HStack(spacing: 5) {
                selectionButton(entry, in: listing)
                entryStatus(entry, in: listing)
                Spacer(minLength: 0)
                moveMenu(entry, in: listing)
            }
            .font(.caption)
        }
        .padding(5)
        .background(selection.contains(entry.id) ? Color.accentColor.opacity(0.13) : Color.clear,
                    in: .rect(cornerRadius: 8))
        .help(entry.relativePath)
    }



    private func folderRow(_ entry: ReaderBookFolder.Entry, in listing: ReaderBookFolder.Listing) -> some View {
        HStack {
            selectionButton(entry, in: listing)
            Button { openEntry(entry, in: listing) } label: {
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
            moveMenu(entry, in: listing)
        }
    }

    @ViewBuilder
    private func entryStatus(_ entry: ReaderBookFolder.Entry, in listing: ReaderBookFolder.Listing) -> some View {
        if entry.requiresDownload {
            Label(location == nil ? "待下载" : "下载后登记",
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
    private func moveMenu(_ entry: ReaderBookFolder.Entry, in listing: ReaderBookFolder.Listing) -> some View {
        if listing.writable && entry.registered {
            let targets = categories.filter {
                $0.writable && (entry.location != $0.id || (entry.location.isEmpty && !entry.inInbox))
            }
            if !targets.isEmpty {
                Menu("移动到其他存储位置", systemImage: "folder.badge.plus") {
                    ForEach(targets) { category in
                        Button(category.displayName) {
                            moveRequest = MoveRequest(entry: entry, category: category)
                        }.disabled(category.url == nil)
                    }
                }
                .labelStyle(.iconOnly)
                .fixedSize()
                .help("移动到其他存储位置")
            }
        }
    }

    private func openEntry(_ entry: ReaderBookFolder.Entry, in listing: ReaderBookFolder.Listing) {
        run {
            opening = entry.id
            defer { opening = nil }
            if location == nil, let root = listing.root {
                if entry.format == .pdf || entry.format == .epub {
                    guard let book = try await library.openHomeBook(entry, root: root) else { throw ReaderFailure.missingBook }
                    try Task.checkCancellation()
                    open(book)
                } else {
                    let book = try await library.openLocalBookWorkspaceEntry(entry, from: root)
                    try Task.checkCancellation()
                    openDirect(book)
                }
            } else {
                let book: ReaderBook
                if let owner = try await library.linkedOwner(for: entry) {
                    book = owner
                } else {
                    book = try await library.openBookFolderEntry(entry)
                }
                try Task.checkCancellation()
                open(book)
            }
            try await refresh()
        }
    }

    private func registerSelected() {
        let chosen = entries.filter { selection.contains($0.id) && !$0.registered }
        run {
            var failures = [String]()
            for entry in chosen {
                try Task.checkCancellation()
                do { _ = try await library.openBookFolderEntry(entry) }
                catch is CancellationError { throw CancellationError() }
                catch { failures.append(entry.filename + " · " + error.localizedDescription) }
            }
            NotificationCenter.default.post(name: .readerLibraryChanged, object: nil)
            ReaderCloudController.shared.requestSync()
            try await refresh()
            if !failures.isEmpty { error = failures.joined(separator: "\n") }
        }
    }

    private func refresh(automatic: Bool = false) async throws {
        defer { if !Task.isCancelled { loading = false } }
        let updated: ReaderBookFolder.Listing?
        do {
            readOnlyShelf = location == "" ? try await library.hasReadOnlyShelf() : false
            if let location { updated = try await library.bookFolderListing(location: location, browsing: scope) }
            else { updated = try await library.localBookWorkspaceListing() }
        }
        catch {
            guard !Task.isCancelled, !automatic || work == nil else { throw CancellationError() }
            listing = nil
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
        if updated?.writable != true { inboxOnly = false }
        listingRevision = UUID()
        listing = updated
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
    @State private var batch = ""
    @State private var overrides = [UUID: String]()

    private func destination(_ item: ReaderBookFolder.Plan.Item) -> ReaderBookFolder.Location? {
        let id = overrides[item.id] ?? batch
        if let entry = item.existing {
            if !moving.contains(item.id) { return plan.locations.first { $0.id == entry.location } }
            if id == entry.location && (!id.isEmpty || entry.inInbox) { return nil }
        } else if let place = item.inPlace { return place }
        return plan.locations.first { $0.id == id }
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
            if plan.items.count > 1 {
                Picker("默认分类", selection: $batch) { choices }
            }
            Text("默认保留来源文件。重复书籍复用已登记的原件，同名异版自动改名。")
                .font(.caption).foregroundStyle(.secondary)
            List(plan.items) { item in
                VStack(alignment: .leading, spacing: 6) {
                    Text(verbatim: item.source.url.lastPathComponent).font(.headline)
                    if let actual = item.registeredURL {
                        Text("已登记原件").foregroundStyle(.secondary)
                        Text(verbatim: actual.userVisiblePath).font(.caption).textSelection(.enabled)
                        Toggle("移动已登记原件，核验成功后移除旧文件", isOn: Binding(
                            get: { moving.contains(item.id) },
                            set: { if $0 { moving.insert(item.id) } else { moving.remove(item.id) } }
                        ))
                    }
                    if item.existing != nil && !moving.contains(item.id) {
                        Text("复用原件，保留当前位置").foregroundStyle(.secondary)
                    } else if item.inPlace != nil && item.existing == nil {
                        Text("原地登记").foregroundStyle(.secondary)
                        Text(verbatim: item.source.url.userVisiblePath).font(.caption).textSelection(.enabled)
                    } else {
                        Picker("存储位置", selection: Binding(get: { overrides[item.id] ?? (plan.items.count > 1 ? "default" : batch) },
                                                           set: { overrides[item.id] = $0 == "default" ? nil : $0 })) {
                            if plan.items.count > 1 { Text("跟随默认分类").tag("default") }
                            choices
                        }
                        if let path = destination(item)?.destination?.userVisiblePath {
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
                    confirm(Dictionary(uniqueKeysWithValues: plan.items.map { ($0.id, overrides[$0.id] ?? batch) }), moving)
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
