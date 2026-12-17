import SwiftUI
import UniformTypeIdentifiers

struct ReaderBookFolderView: View {
    let library: ReaderLibrary
    let query: String
    let formatFilter: String
    let open: (ReaderBook) -> Void

    private struct MoveRequest {
        let entry: ReaderBookFolder.Entry
        let category: ReaderBookFolder.Location
    }

    @State private var location = ""
    @State private var categories = [ReaderBookFolder.Location]()
    @State private var stopping: ReaderBookFolder.MoveIssue?
    @State private var moveRequest: MoveRequest?
    @State private var listing: ReaderBookFolder.Listing?
    @Environment(\.scenePhase) private var scenePhase
    @State private var unavailable = false
    @State private var readOnlyShelf = false
    @State private var renewingShelf = false
    @State private var choosingFolder = false
    @State private var writable = false
    @State private var explainInbox = false
    @State private var inboxOnly = false
    @State private var selection = Set<String>()
    @State private var work: Task<Void, Never>?
    @State private var opening: String?
    @State private var error: String?

    private var entries: [ReaderBookFolder.Entry] {
        (listing?.entries ?? []).filter {
            (!inboxOnly || $0.inInbox) && (query.isEmpty || $0.relativePath.localizedStandardContains(query)) &&
                (formatFilter.isEmpty || $0.format.rawValue == formatFilter)
        }
    }

    var body: some View {
        Group {
            if let listing {
                VStack(spacing: 0) {
                    HStack {
                        if categories.contains(where: { !$0.id.isEmpty }) || !location.isEmpty { locationMenu }
                        Label(listing.name, systemImage: "folder")
                            .font(.headline)
                            .lineLimit(1)
                        Spacer()
                        Button("Refresh Books", systemImage: "arrow.clockwise") { run { try await refresh() } }
                            .labelStyle(.iconOnly)
                            .help("Refresh Books")
                        Menu("Book Folder", systemImage: "ellipsis.circle") {
                            if readOnlyShelf {
                                Button("核验并重新授权书架…", systemImage: "folder") { renewingShelf = true }
                            } else {
                                Button("设置收书目录…", systemImage: "tray.and.arrow.down") { explainInbox = true }
                                Button("选择只读目录…", systemImage: "folder") { writable = false; choosingFolder = true }
                            }
                            Button("Disconnect Folder", systemImage: "link.badge.minus") {
                                run {
                                    try await library.unlinkBookFolder()
                                    NotificationCenter.default.post(name: .readerLibraryChanged, object: nil)
                                    try await refresh()
                                }
                            }
                        }
                        .disabled(!location.isEmpty)
                        .labelStyle(.iconOnly)
                    }
                    .padding()
                    .disabled(work != nil)
                    if listing.writable {
                        HStack {
                            if location.isEmpty { Toggle("只看 Inbox", isOn: $inboxOnly) }
                            Spacer()
                            Button("登记所选（\(selection.count)）") { registerSelected() }
                                .disabled(selection.isEmpty)
                        }
                        .padding(.horizontal).disabled(work != nil)
                        Text(!categories.contains(where: { !$0.id.isEmpty }) ? "打开待登记书籍即可登记。在书库设置中添加分类目录后，可移动已登记的书。"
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
                    if entries.isEmpty {
                        ContentUnavailableView(query.isEmpty && formatFilter.isEmpty ? "No Books in This Folder" : "No Matching Books",
                                               systemImage: "books.vertical")
                    } else {
                        List(entries) { entry in
                            HStack {
                                if listing.writable && !entry.registered {
                                    Button {
                                        if !selection.insert(entry.id).inserted { selection.remove(entry.id) }
                                    } label: {
                                        Image(systemName: selection.contains(entry.id) ? "checkmark.circle.fill" : "circle")
                                    }
                                    .accessibilityLabel("选择待登记书籍")
                                    .buttonStyle(.plain)
                                }
                                Button {
                                    run {
                                        opening = entry.id
                                        defer { opening = nil }
                                        let book = try await library.openBookFolderEntry(entry)
                                        try Task.checkCancellation()
                                        open(book)
                                        try await refresh()
                                    }
                                } label: {
                                    HStack(spacing: 12) {
                                        Image(systemName: entry.format == .pdf ? "doc.richtext" : "book.closed")
                                            .foregroundStyle(.secondary)
                                        VStack(alignment: .leading, spacing: 3) {
                                            Text(entry.title).lineLimit(2)
                                            if let root = listing.root {
                                                Text(verbatim: root.appending(path: entry.relativePath).path)
                                                    .font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                                            } else if !entry.parent.isEmpty {
                                                Text(entry.parent).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                                            }
                                        }
                                        Spacer()
                                        if entry.requiresDownload {
                                            Label("下载后登记", systemImage: "icloud.and.arrow.down").font(.caption)
                                        } else if listing.writable {
                                            Text(entry.registered ? "已登记" : "待登记").font(.caption)
                                        }
                                        if opening == entry.id {
                                            ProgressView().controlSize(.small).accessibilityLabel("Opening book")
                                        } else {
                                            Text(entry.format.rawValue.uppercased()).font(.caption).foregroundStyle(.secondary)
                                        }
                                    }
                                    .contentShape(.rect)
                                }
                                .buttonStyle(.plain)
                                let targets = categories.filter { entry.location != $0.id || (entry.location.isEmpty && !entry.inInbox) }
                                if listing.writable && entry.registered && !targets.isEmpty {
                                    Menu("移动到其他存储位置", systemImage: "folder.badge.plus") {
                                        ForEach(targets) { category in
                                            Button(category.name) {
                                                moveRequest = MoveRequest(entry: entry, category: category)
                                            }.disabled(category.url == nil)
                                        }
                                    }
                                    .labelStyle(.iconOnly)
                                    .fixedSize()
                                    .help("移动到其他存储位置")
                                }
                            }
                            .disabled(work != nil)
                        }
                    }
                }
            } else {
                ContentUnavailableView {
                    Label("Book Folder", systemImage: "folder")
                } description: {
                    Text(location.isEmpty
                         ? "选择可写主目录后，新书将收进 Inbox。只想原地阅读可选只读目录。分类目录不会另建 Inbox。"
                         : "分类目录暂不可用。请检查文件提供方或切换到主目录。")
                } actions: {
                    if categories.contains(where: { !$0.id.isEmpty }) || !location.isEmpty { locationMenu }
                    if location.isEmpty && readOnlyShelf {
                        Button("核验并重新授权书架…") { renewingShelf = true }.disabled(work != nil)
                    } else if location.isEmpty {
                        Button("设置收书目录…") { explainInbox = true }.disabled(work != nil)
                        Button("选择只读目录…") { writable = false; choosingFolder = true }.disabled(work != nil)
                    }
                    if unavailable && location.isEmpty {
                        Button("断开不可用目录") {
                            run {
                                try await library.unlinkBookFolder()
                                NotificationCenter.default.post(name: .readerLibraryChanged, object: nil)
                                try await refresh()
                            }
                        }.disabled(work != nil)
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
            Button("移动到「\(request.category.name)」") {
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
            Text("将「\(request.entry.filename)」移至 \(request.category.destination?.path ?? "")。核验成功后移除原位置的文件，保留阅读进度和批注。同名异版会自动改名。")
        }
        .confirmationDialog("设置收书目录", isPresented: $explainInbox, titleVisibility: .visible) {
            Button("选择可写目录…") { writable = true; choosingFolder = true }
        } message: {
            Text("将创建 Inbox。以后从外部导入书库的文件会复制到这里，保留原件。目录内的书直接登记。更换目录将断开原书架的文件关联。")
        }
        .fileImporter(isPresented: $choosingFolder, allowedContentTypes: [.folder]) { result in
            do {
                let access = ReaderImportSource(try result.get())
                run {
                    defer { withExtendedLifetime(access) {} }
                    try await library.linkBookFolder(access.url, writable: writable)
                    NotificationCenter.default.post(name: .readerLibraryChanged, object: nil)
                    inboxOnly = writable
                    try await refresh()
                }
            } catch {
                self.error = error.localizedDescription
            }
        }
        .onChange(of: query) { selection.removeAll() }
        .onChange(of: formatFilter) { selection.removeAll() }
        .onAppear { run { try await refresh() } }
        .onChange(of: scenePhase) {
            if scenePhase == .active && listing?.writable == true { run { try await refresh() } }
        }
        .onReceive(NotificationCenter.default.publisher(for: ReaderBookFolder.changed)) { _ in
            if scenePhase == .active && selection.isEmpty && moveRequest == nil { run { try await refresh() } }
        }
        .onReceive(NotificationCenter.default.publisher(for: .readerLibraryChanged)) { _ in
            run { try await refresh() }
        }
        .onDisappear { work?.cancel() }
        .alert("Book Folder", isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(error ?? "")
        }
    }

    private var locationMenu: some View {
        Menu("切换目录") {
            Button("主目录") { switchFolder("") }
            ForEach(categories.filter { !$0.id.isEmpty }) { category in
                Button(category.name) { switchFolder(category.id) }
            }
        }.disabled(work != nil)
    }

    private func switchFolder(_ id: String) {
        run {
            location = id
            selection.removeAll()
            inboxOnly = false
            listing = nil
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

    private func refresh() async throws {
        let updated: ReaderBookFolder.Listing?
        readOnlyShelf = try await library.hasReadOnlyShelf()
        categories = try await library.importLocations()
        do { updated = try await library.bookFolderListing(location: location) }
        catch {
            if !Task.isCancelled { listing = nil; unavailable = true }
            throw error
        }
        try Task.checkCancellation()
        unavailable = false
        selection.removeAll()
        if updated?.writable != true { inboxOnly = false }
        listing = updated
    }

    private func run(_ action: @escaping @MainActor () async throws -> Void) {
        guard work == nil else { return }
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
    @State private var writable = false
    @State private var choosing = false
    @State private var work: Task<Void, Never>?
    @State private var issue: String?
    private let cloud = ReaderCloudController.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("核验旧书架").font(.title2.bold())
            Text("请选择原书架根目录。按原相对路径逐本核对内容，保留书目、批注和阅读进度。")
                .font(.callout).foregroundStyle(.secondary)
            Toggle("允许写入并启用 Inbox", isOn: $writable)
                .disabled(work != nil)
                .onChange(of: writable) { review = nil; issue = nil }
            Button("选择原书架目录…") { choosing = true }.disabled(work != nil)
            if let review {
                Text(verbatim: review.root.path).font(.caption).textSelection(.enabled)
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
                    Button(review.writable ? "确认并启用 Inbox" : "确认只读授权") {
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
                    let preview = try await library.previewShelfRenewal(access.url, writable: writable)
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
            Text(verbatim: location.name + (location.url == nil ? "（不可用）" : "")).tag(location.id)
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
                        Text(verbatim: actual.path).font(.caption).textSelection(.enabled)
                        Toggle("移动已登记原件，核验成功后移除旧文件", isOn: Binding(
                            get: { moving.contains(item.id) },
                            set: { if $0 { moving.insert(item.id) } else { moving.remove(item.id) } }
                        ))
                    }
                    if item.existing != nil && !moving.contains(item.id) {
                        Text("复用原件，保留当前位置").foregroundStyle(.secondary)
                    } else if item.inPlace != nil && item.existing == nil {
                        Text("原地登记").foregroundStyle(.secondary)
                        Text(verbatim: item.source.url.path).font(.caption).textSelection(.enabled)
                    } else {
                        Picker("存储位置", selection: Binding(get: { overrides[item.id] ?? (plan.items.count > 1 ? "default" : batch) },
                                                           set: { overrides[item.id] = $0 == "default" ? nil : $0 })) {
                            if plan.items.count > 1 { Text("跟随默认分类").tag("default") }
                            choices
                        }
                        if let path = destination(item)?.destination?.path {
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
