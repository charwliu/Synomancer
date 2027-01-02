import SwiftUI
import UniformTypeIdentifiers

struct ReaderCloudSettingsView: View {
    private let cloud = ReaderCloudController.shared
    @State private var progress: ReaderCloudProgress?
    @State private var loadError: String?
    @State private var loadedLibraryRevision: UUID?
    var showsWorkDirectory = true
    @State private var workDirectory: URL?
    @State private var usesICloudBookDirectory = false
    @State private var oldBookLocation: URL?
    @State private var updatingDirectory = false
    @State private var choosingFolder = false
    @State private var choosingBookSource = false
    @State private var requestedDrivePath: String?
    @State private var renewingBookSourceID: String?
    @State private var bookSources = [ReaderBookFolder.Location]()
    @State private var removingBookSource: ReaderBookFolder.Location?
    @State private var showMigration = false
    @State private var showDirectHistory = false
    @State private var showsSyncRecords = false
    @State private var readOnlyShelf = false
    @State private var renewingShelf = false
    @State private var folderIssue: String?
    @AppStorage(ReaderPDFPresetSync.preference) private var syncPDFPresets = false
    @State private var pdfPresetSyncError: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if showsWorkDirectory {
                workDirectorySettings
                bookSourceSettings
                Button("归并直接打开记录…") { showDirectHistory = true }
                    .sheet(isPresented: $showDirectHistory) {
                        ReaderDirectHistoryView(account: cloud.libraryRevision)
                    }
                Button("迁移旧书库…") { showMigration = true }
                    .sheet(isPresented: $showMigration) {
                        ReaderMigrationView(account: cloud.libraryRevision)
                    }
                Divider()
            }
            ReaderLANSettings()
            Divider()
            Toggle("Sync Library with iCloud", isOn: Binding(get: { cloud.enabled }, set: cloud.setEnabled))
            Text("Synomancer syncs books and reading progress across devices signed in to the same Apple Account. The sync library uses Synomancer’s folder in iCloud Drive automatically.")
                .font(.caption).foregroundStyle(.secondary)
            if cloud.enabled, let issue = cloud.bookStorageError {
                Text(verbatim: issue).font(.caption).foregroundStyle(.orange)
            }
            if loadedLibraryRevision == cloud.libraryRevision, let progress {
                LabeledContent("Pending Records", value: progress.pendingRecords.formatted())
                LabeledContent("Pending File Transfers", value: progress.pendingFiles.formatted())
                LabeledContent("Last Successful Sync") {
                    if let date = progress.lastSuccess {
                        Text(date, format: .dateTime.year().month().day().hour().minute())
                    } else {
                        Text("Never Synced")
                    }
                }
                if cloud.enabled && progress.cleanupPending {
                    Label("Cloud file cleanup is pending", systemImage: "icloud")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            if let issue = cloud.status ?? (loadedLibraryRevision == cloud.libraryRevision ? loadError : nil) {
                Text(issue).font(.caption).foregroundStyle(.secondary)
            }
            if cloud.enabled {
                Button("Sync Now", action: cloud.syncNow).disabled(cloud.isSyncing)
            }
            Button("查看同步记录…") { showsSyncRecords = true }
            if showsWorkDirectory {
                Divider()
                Toggle("Sync Signatures and Stamps with iCloud Keychain", isOn: $syncPDFPresets)
                    .onChange(of: syncPDFPresets) { _, enabled in
                        pdfPresetSyncError = nil
                        guard enabled else { return }
                        do {
                            _ = try ReaderPDFSignaturePreset.load()
                            try ReaderPDFPresetSync.refreshStamps()
                        } catch { pdfPresetSyncError = error.localizedDescription }
                    }
                Text("Uses iCloud Keychain to sync saved signatures and custom stamps between devices signed in to the same Apple Account.")
                    .font(.caption).foregroundStyle(.secondary)
                if let pdfPresetSyncError {
                    Text(verbatim: pdfPresetSyncError).font(.caption).foregroundStyle(.orange)
                }
            }
        }
        #if os(iOS)
        // The settings Form hosts this entire stack in a single row.
        .buttonStyle(.borderless)
        #endif
        .task(id: cloud.libraryRevision) {
            guard showsWorkDirectory else { return }
            workDirectory = nil
            usesICloudBookDirectory = false
            oldBookLocation = nil
            bookSources = []
            requestedDrivePath = nil
            choosingBookSource = false
            renewingBookSourceID = nil
            removingBookSource = nil
            showMigration = false
            showDirectHistory = false
            renewingShelf = false
            readOnlyShelf = false
            await refreshLocation(cloud.libraryRevision)
            if cloud.enabled { cloud.requestSync() }
        }
        .onChange(of: cloud.bookStorageRevision) {
            guard showsWorkDirectory else { return }
            let revision = cloud.libraryRevision
            Task { await refreshLocation(revision) }
        }
        .task(id: cloud.progressRevision) {
            let revision = cloud.libraryRevision
            do {
                let value = try await ReaderLibrary.shared.cloudProgress()
                guard !Task.isCancelled, revision == cloud.libraryRevision else { return }
                progress = value
                loadError = nil
            } catch {
                guard !Task.isCancelled, revision == cloud.libraryRevision else { return }
                progress = nil
                loadError = error.localizedDescription
            }
            loadedLibraryRevision = revision
        }
        .sheet(isPresented: $showsSyncRecords) {
            ReaderCloudRecordsView(account: cloud.libraryRevision)
        }
    }

    private var bookSourceSettings: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Book Sources").font(.headline)
            Text("Browse books in iCloud Drive or another folder. Select a source as a destination when importing books.")
                .font(.caption).foregroundStyle(.secondary)
            ForEach(bookSources) { source in
                LabeledContent {
                    if !source.writable {
                        Button("Authorize Writing…") {
                            requestedDrivePath = nil
                            renewingBookSourceID = source.id
                            choosingBookSource = true
                        }
                    }
                    Button("Disconnect") { removingBookSource = source }
                } label: {
                    Text(verbatim: source.displayName)
                    if let url = source.url {
                        Text(verbatim: url.userVisiblePath).textSelection(.enabled)
                    }
                }
            }
            if cloud.enabled {
                if let issue = cloud.sourceSyncIssue {
                    Text(verbatim: issue).font(.caption).foregroundStyle(.orange)
                }
                ForEach(cloud.pendingBookSources, id: \.self) { path in
                    VStack(alignment: .leading) {
                        let components = path.split(separator: "/").map { String($0).userVisibleFolderName(at: nil) }
                        Text(verbatim: ([String(appLocalized: "iCloud Drive")] + components).joined(separator: "/"))
                        Button("在此设备上选择并授权同一目录…") {
                            renewingBookSourceID = nil
                            requestedDrivePath = path
                            choosingBookSource = true
                        }
                    }
                }
            }
            Button("Add Book Source…") {
                requestedDrivePath = nil
                renewingBookSourceID = nil
                choosingBookSource = true
            }
        }
        .disabled(updatingDirectory)
        .fileImporter(isPresented: $choosingBookSource, allowedContentTypes: [.folder]) { result in
            let revision = cloud.libraryRevision
            let sourceID = renewingBookSourceID
            do {
                let access = ReaderImportSource(try result.get())
                if let requestedDrivePath, ReaderBookFolder.drivePath(access.url) != requestedDrivePath {
                    folderIssue = String(appLocalized: "Choose the folder already linked to this book source.")
                    return
                }
                Task {
                    await updateBookSources(revision) {
                        try await ReaderLibrary.shared.authorizeBookSource(access.url, renewing: sourceID)
                    }
                    withExtendedLifetime(access) {}
                }
            } catch { folderIssue = error.localizedDescription }
        }
        .confirmationDialog("Disconnect Book Source?", isPresented: Binding(
            get: { removingBookSource != nil }, set: { if !$0 { removingBookSource = nil } }
        ), presenting: removingBookSource) { source in
            Button("Disconnect", role: .destructive) {
                guard let id = UUID(uuidString: source.id) else { return }
                let revision = cloud.libraryRevision
                Task { await updateBookSources(revision) { try await ReaderLibrary.shared.removeBookCategory(id) } }
            }
        } message: { _ in
            Text("Original files and reading records are kept. Reconnect the folder to read its books again.")
        }
    }

    private func updateBookSources(_ revision: UUID, _ update: () async throws -> Void) async {
        guard revision == cloud.libraryRevision, !updatingDirectory else { return }
        updatingDirectory = true
        defer { updatingDirectory = false }
        do {
            try await update()
            guard revision == cloud.libraryRevision else { return }
            cloud.requestSync()
            await refreshLocation(revision)
            NotificationCenter.default.post(name: .readerLibraryChanged, object: nil)
        } catch {
            if revision == cloud.libraryRevision { folderIssue = error.localizedDescription }
        }
    }

    private var workDirectorySettings: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("工作目录").font(.headline)
            if ReaderLibrary.usesFixedIPadWorkDirectory {
                Text("文件 → 在我的 iPad 上 → Synomancer")
                    .font(.caption).textSelection(.enabled)
                LabeledContent("主目录", value: ReaderBookFolder.homeBooks).font(.caption)
            } else if let workDirectory {
                Text(verbatim: workDirectory.userVisiblePath)
                    .font(.caption).textSelection(.enabled)
                LabeledContent("主目录", value: workDirectory.appending(path: ReaderBookFolder.homeBooks).userVisiblePath)
                    .font(.caption).textSelection(.enabled)
                #if os(macOS)
                Button("Show in Finder") {
                    NSWorkspace.shared.activateFileViewerSelecting([workDirectory])
                }
                #endif
            } else if let oldBookLocation {
                LabeledContent("原书库目录", value: oldBookLocation.userVisiblePath + (readOnlyShelf ? "（只读）" : ""))
                    .font(.caption).textSelection(.enabled)
            }
            if ReaderLibrary.usesFixedIPadWorkDirectory {
                Text("待收书籍在「我的文件 → Inbox」。本机工作目录存放 Books、Notes 和 Translations。")
                    .font(.caption).foregroundStyle(.secondary)
            } else {
                Text("本机工作目录存放 Books、Notes 和 Translations。")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if usesICloudBookDirectory {
                Text("Synomancer In Cloud uses iCloud Drive → Synomancer → Books.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if !ReaderLibrary.usesFixedIPadWorkDirectory {
                Button(workDirectory == nil ? "选择工作目录…" : "更换工作目录…") { choosingFolder = true }
                    .disabled(updatingDirectory)
            }
            if readOnlyShelf {
                Button("核验并重新授权旧书架…") { renewingShelf = true }
                    .disabled(updatingDirectory)
            }
            if updatingDirectory { ProgressView().controlSize(.small) }
            if let folderIssue { Text(verbatim: folderIssue).font(.caption).foregroundStyle(.orange) }
        }
        .sheet(isPresented: $renewingShelf, onDismiss: {
            Task { await refreshLocation(cloud.libraryRevision) }
        }) {
            ReaderShelfRenewalView(library: .shared, account: cloud.libraryRevision)
        }
        .fileImporter(isPresented: $choosingFolder, allowedContentTypes: [.folder]) { result in
            switch result {
            case .success(let url):
                let access = ReaderImportSource(url)
                let revision = cloud.libraryRevision
                Task { await updateDirectory(access, revision: revision) }
            case .failure(let error): folderIssue = error.localizedDescription
            }
        }
    }

    private func updateDirectory(_ access: ReaderImportSource, revision: UUID) async {
        guard revision == cloud.libraryRevision, !updatingDirectory else { return }
        updatingDirectory = true
        defer { updatingDirectory = false }
        do {
            try await ReaderLibrary.shared.setWorkDirectory(access.url)
            guard revision == cloud.libraryRevision else { return }
            await refreshLocation(revision)
            NotificationCenter.default.post(name: .readerLibraryChanged, object: nil)
            NotificationCenter.default.post(name: .readerNoteConnectionsChanged, object: nil)
            NotificationCenter.default.post(name: .readerWorkDirectoryChanged, object: nil)
            let result = try await ReaderLibrary.shared.reconcileMarkdownWorkspace()
            guard revision == cloud.libraryRevision else { return }
            folderIssue = result.issue
            if result.addedRevisions { cloud.requestSync() }
        } catch {
            guard revision == cloud.libraryRevision else { return }
            folderIssue = error.localizedDescription
        }
    }

    private func refreshLocation(_ revision: UUID) async {
        do {
            if let directory = try ReaderLibrary.fixedIPadWorkDirectory() {
                if try await ReaderLibrary.shared.prepareWorkDirectory(at: directory), revision == cloud.libraryRevision {
                    NotificationCenter.default.post(name: .readerLibraryChanged, object: nil)
                    NotificationCenter.default.post(name: .readerNoteConnectionsChanged, object: nil)
                    NotificationCenter.default.post(name: .readerWorkDirectoryChanged, object: nil)
                }
            }
            let directory = try await ReaderLibrary.shared.workDirectory()
            let managed = try await ReaderLibrary.shared.iCloudBookDirectory() != nil
            let old = directory == nil && !managed ? try? await ReaderLibrary.shared.bookFolderLocation() : nil
            let legacy = try await ReaderLibrary.shared.hasReadOnlyShelf()
            let sources = try await ReaderLibrary.shared.bookFolderLocations().filter(\.isExternalSource)
            guard !Task.isCancelled, revision == cloud.libraryRevision else { return }
            workDirectory = directory
            usesICloudBookDirectory = managed
            oldBookLocation = old
            readOnlyShelf = legacy
            bookSources = sources
            folderIssue = nil
        } catch {
            guard !Task.isCancelled, revision == cloud.libraryRevision else { return }
            folderIssue = error.localizedDescription
        }
    }
}

private struct ReaderCloudRecordsView: View {
    let account: UUID
    private let cloud = ReaderCloudController.shared
    private let pageSize = 60
    @Environment(\.dismiss) private var dismiss
    @State private var stage = ReaderCloudRecordStage.upload
    @State private var search = ""
    @State private var page = 0
    @State private var records: [ReaderCloudRecordSummary] = []
    @State private var error: String?
    @State private var loadedQuery: Query?

    private struct Query: Equatable {
        let stage: ReaderCloudRecordStage
        let search: String
        let page: Int
        let progressRevision: UUID
    }

    var body: some View {
        let query = Query(stage: stage, search: search.trimmingCharacters(in: .whitespacesAndNewlines),
                          page: page, progressRevision: cloud.progressRevision)
        NavigationStack {
            List {
                Picker("同步状态", selection: $stage) {
                    ForEach(ReaderCloudRecordStage.allCases, id: \.self) { stage in
                        Text(stageTitle(stage)).tag(stage)
                    }
                }
                if !cloud.recordIssues.isEmpty {
                    DisclosureGroup("本次会话的同步错误") {
                        ForEach(cloud.recordIssues) { issue in
                            VStack(alignment: .leading, spacing: 4) {
                                Text(issue.stage == .upload ? "上传记录" : "接收记录").font(.headline)
                                Text(issue.date, format: .dateTime.month().day().hour().minute().second())
                                    .font(.caption).foregroundStyle(.secondary)
                                Text(verbatim: issue.message).foregroundStyle(.red)
                                identifier("记录 ID", issue.recordName)
                                if let version = issue.version { identifier("记录版本", version) }
                            }
                        }
                    }
                }
                Section(stageTitle(stage)) {
                    if loadedQuery != query {
                        ProgressView()
                    } else if let error {
                        Text(verbatim: error).foregroundStyle(.red)
                    } else if records.isEmpty {
                        Text("没有匹配的同步记录").foregroundStyle(.secondary)
                    } else {
                        ForEach(records.prefix(pageSize)) { record in
                            DisclosureGroup {
                                identifier("记录 ID", record.id.recordID)
                                identifier("记录版本", record.id.version)
                                if let cloudVersion = record.cloudVersion, stage != .known {
                                    identifier("已知云端版本", cloudVersion)
                                }
                                if let bytes = record.bytes {
                                    LabeledContent("记录大小", value: bytes.formatted(.byteCount(style: .file)))
                                } else if stage != .known {
                                    Text("删除记录").foregroundStyle(.secondary)
                                }
                                if let issue = record.validationError {
                                    Text(verbatim: issue).foregroundStyle(.red)
                                }
                            } label: {
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(verbatim: record.revisionTitle ?? record.bookTitle ?? record.id.recordID)
                                        .lineLimit(1)
                                    if let bookTitle = record.bookTitle, record.revisionTitle != nil {
                                        Text(verbatim: bookTitle).font(.caption).foregroundStyle(.secondary)
                                    }
                                    Text(verbatim: record.id.kind.rawValue).font(.caption).foregroundStyle(.secondary)
                                    if record.validationError != nil {
                                        Text("本地校验失败").font(.caption).foregroundStyle(.red)
                                    }
                                }
                            }
                        }
                    }
                    if loadedQuery == query, error == nil, page > 0 || records.count > pageSize {
                        HStack {
                            Button("上一页") { page -= 1 }.disabled(page == 0)
                            Spacer()
                            Button("下一页") { page += 1 }.disabled(records.count <= pageSize)
                        }
                        .buttonStyle(.borderless)
                    }
                }
            }
            .searchable(text: $search, prompt: "搜索书名、类型或记录 ID")
            .navigationTitle("iCloud 同步记录")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("关闭") { dismiss() } }
            }
        }
        .onChange(of: search) { page = 0 }
        .onChange(of: stage) { page = 0 }
        .onChange(of: cloud.libraryRevision) { dismiss() }
        .task(id: query) { await load(query) }
        #if os(macOS)
        .frame(minWidth: 580, minHeight: 420)
        #endif
    }

    private func stageTitle(_ stage: ReaderCloudRecordStage) -> LocalizedStringKey {
        switch stage {
        case .upload: "待上传"
        case .incoming: "待合并"
        case .known: "已知云端记录"
        }
    }

    private func identifier(_ label: LocalizedStringKey, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(label).font(.caption).foregroundStyle(.secondary)
            Text(verbatim: value).font(.caption.monospaced()).textSelection(.enabled)
        }
    }

    private func load(_ query: Query) async {
        do {
            let result = try await ReaderLibrary.shared.cloudRecordSummaries(stage: query.stage, search: query.search,
                offset: query.page * pageSize, limit: pageSize + 1)
            guard !Task.isCancelled, account == cloud.libraryRevision else { return }
            records = result
            error = nil
        } catch {
            guard !Task.isCancelled, account == cloud.libraryRevision else { return }
            records = []
            self.error = error.localizedDescription
        }
        loadedQuery = query
    }
}

extension Notification.Name {
    static let readerWorkDirectoryChanged = Self("Synomancer.readerWorkDirectoryChanged")
}

private struct ReaderDirectHistoryView: View {
    let account: UUID
    private let library = ReaderLibrary.shared
    private let cloud = ReaderCloudController.shared
    @Environment(\.dismiss) private var dismiss
    @State private var entries = [ReaderLibrary.DirectHistory]()
    @State private var needsDirectory = false
    @State private var selected: ReaderLibrary.DirectHistory?
    @State private var choosing = false
    @State private var plan: ReaderLibrary.DirectMerge?
    @State private var work: Task<Void, Never>?
    @State private var message: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("归并直接打开记录").font(.title2.bold())
            Text("选择原件核验内容。确认后将阅读记录、批注和修订加入当前书库，保留原文件与旧记录。")
                .font(.callout).foregroundStyle(.secondary)
            if needsDirectory {
                Text(ReaderLibrary.usesFixedIPadWorkDirectory ? "书库目录暂不可用，请稍后重试。"
                     : "首次入库前请在「设置 → 书库」选择工作目录。").foregroundStyle(.secondary)
            }
            List(entries) { item in
                HStack {
                    VStack(alignment: .leading) {
                        Text(verbatim: item.book.title).lineLimit(2)
                        Text("\(item.book.format.rawValue.uppercased()) · \(item.book.id.prefix(12)) · 记录 \(item.directory.lastPathComponent.prefix(6))")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button("选择原件…") {
                        selected = item
                        plan = nil
                        message = nil
                        choosing = true
                    }.buttonStyle(.bordered)
                }
            }
            .disabled(work != nil)
            .overlay {
                if entries.isEmpty && work == nil && message == nil {
                    Text("没有直接打开记录").foregroundStyle(.secondary)
                }
            }
            if let plan {
                let catalog = plan.preview.restoredCatalog
                Text(verbatim: plan.source.url.lastPathComponent).font(.headline)
                Text(plan.existingBook ? "保留书库原件和当前版本" : (plan.inPlace == nil ? "首次入库，复制原件" : "首次入库，原地使用"))
                Text("历史修订 \(catalog.revisions.count + catalog.editions.count) 份，书签与批注 \(marks(catalog)) 条")
                if !plan.existingBook {
                    let original = plan.inPlace != nil ? plan.source.url : plan.destination?.destination
                    Text("原件位置  \(original?.userVisiblePath ?? String(appLocalized: "本机书库"))").font(.caption).textSelection(.enabled)
                }
                if !catalog.revisions.isEmpty || !catalog.editions.isEmpty {
                    let directory = plan.destination?.url?.appending(path: ReaderBookFolder.revisionFolder)
                    Text("新增修订位置  \(directory?.userVisiblePath ?? String(appLocalized: "本机书库"))").font(.caption).textSelection(.enabled)
                }
                if plan.completed { Text("这批记录已归并。").foregroundStyle(.secondary) }
            }
            if let message { Text(verbatim: message).font(.callout) }
            HStack {
                if work != nil { ProgressView().controlSize(.small) }
                Spacer()
                Button("关闭") { work?.cancel(); dismiss() }.keyboardShortcut(.cancelAction)
                if let plan, !plan.completed {
                    Button("确认归并") {
                        run {
                            try await library.mergeDirectHistory(plan)
                            guard cloud.libraryRevision == account else { return }
                            self.plan = nil
                            message = String(appLocalized: "已归并到当前书库。")
                            NotificationCenter.default.post(name: .readerLibraryChanged, object: nil)
                            cloud.requestSync()
                        }
                    }.disabled(work != nil).buttonStyle(.borderedProminent)
                }
            }
        }
        .padding()
        #if os(macOS)
        .frame(minWidth: 510, idealWidth: 580, minHeight: 460, idealHeight: 560)
        #endif
        .task { run {
            needsDirectory = try await library.importLocations().isEmpty
            entries = try await library.directHistories()
        } }
        .fileImporter(isPresented: $choosing, allowedContentTypes: [.data]) { result in
            guard let selected else { return }
            do {
                let source = ReaderImportSource(try result.get())
                run { plan = try await library.previewDirectMerge(selected, source: source) }
            } catch { message = error.localizedDescription }
        }
        .onDisappear { work?.cancel() }
        .onChange(of: cloud.libraryRevision) { work?.cancel(); dismiss() }
    }

    private func marks(_ catalog: ReaderBackupCatalog) -> Int {
        catalog.records.filter { [.bookmark, .pdfMark, .textMark].contains($0.kind) }.count
    }

    private func run(_ action: @escaping @MainActor () async throws -> Void) {
        guard work == nil, account == cloud.libraryRevision else { return }
        message = nil
        work = Task {
            defer { work = nil }
            do { try await action() }
            catch is CancellationError {}
            catch { plan = nil; message = error.localizedDescription }
        }
    }
}

private struct ReaderMigrationView: View {
    let account: UUID
    private let cloud = ReaderCloudController.shared
    @Environment(\.dismiss) private var dismiss
    @State private var books = [ReaderBookFolder.LegacyBook]()
    @State private var locations = [ReaderBookFolder.Location]()
    @State private var selected = Set<String>()
    @State private var targets = [String: String]()
    @State private var failures = [String: String]()
    @State private var loading = true
    @State private var confirming = false
    @State private var issue: String?
    @State private var progress = ""
    @State private var work: Task<Void, Never>?

    private func destination(_ item: ReaderBookFolder.LegacyBook) -> ReaderBookFolder.Location? {
        let category = item.previous?.category ?? targets[item.id] ?? ""
        return locations.first { $0.id == category }
    }

    private var chosen: [ReaderBookFolder.LegacyBook] {
        books.filter { selected.contains($0.id) && $0.issue == nil && destination($0)?.url != nil }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("迁移旧书库").font(.title2.bold())
            Text("只处理当前书库中尚未关联目录的书。保留原书目、进度、批注和沙盒副本。缺少的文件会先尝试从 iCloud 下载。")
                .font(.callout).foregroundStyle(.secondary)
            if let issue { Text(verbatim: issue).foregroundStyle(.orange) }
            if loading {
                ProgressView("正在检查书库…").frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if books.isEmpty {
                ContentUnavailableView(issue == nil ? "没有待迁移的书籍" : "无法读取旧书库", systemImage: "books.vertical")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                if !locations.contains(where: { $0.id.isEmpty && $0.url != nil }) {
                    Text("请在存储位置设置可写收书目录，或为每本书选择可用分类。").foregroundStyle(.orange)
                }
                HStack {
                    Button("全选可迁移项") {
                        selected = Set(books.filter { $0.issue == nil && destination($0)?.url != nil }.map(\.id))
                    }
                    Button("取消全选") { selected.removeAll() }
                    Spacer()
                    Text("待迁移 \(books.count) 本")
                }.disabled(work != nil)
                List(books) { item in row(item) }.disabled(work != nil)
            }
            if !progress.isEmpty { Text(verbatim: progress).font(.caption).foregroundStyle(.secondary) }
            HStack {
                if work != nil {
                    ProgressView().controlSize(.small)
                    Button("停止迁移") { work?.cancel() }
                } else {
                    Button("刷新") { Task { await load() } }.disabled(loading)
                }
                Spacer()
                Button("关闭") { dismiss() }.disabled(work != nil).keyboardShortcut(.cancelAction)
                Button("迁移所选（\(chosen.count)）") { confirming = true }
                    .disabled(chosen.isEmpty || loading || work != nil)
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding()
        #if os(macOS)
        .frame(minWidth: 540, idealWidth: 650, minHeight: 400, idealHeight: 540)
        #endif
        .interactiveDismissDisabled(work != nil)
        .confirmationDialog("迁移所选的 \(chosen.count) 本书？", isPresented: $confirming, titleVisibility: .visible) {
            Button("开始迁移") {
                let batch = chosen
                work = Task { await migrate(batch) }
            }
        } message: {
            Text("将逐本复制原件和历史修订。全部文件核验通过后，该书才会切换存储位置。")
        }
        .task { await load() }
        .onChange(of: cloud.libraryRevision) { work?.cancel(); dismiss() }
        .onDisappear { work?.cancel() }
    }

    private func row(_ item: ReaderBookFolder.LegacyBook) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Toggle(isOn: Binding(get: { selected.contains(item.id) }, set: { value in
                if value { selected.insert(item.id) } else { selected.remove(item.id) }
            })) {
                Text(verbatim: item.book.title).font(.headline)
            }
            .toggleStyle(.automatic)
            .disabled(item.issue != nil || destination(item)?.url == nil)
            Text("\(item.book.format.rawValue.uppercased()) · 原件及 \(item.revisions.count) 个历史修订 · 沿用现有书目")
                .font(.caption)
            if item.missing > 0 {
                Text("需下载 \(item.missing) 个文件").font(.caption).foregroundStyle(.orange)
            }
            if let previous = item.previous, !previous.completed {
                Text("继续上次迁移 · \(destination(item)?.displayName ?? String(appLocalized: "请恢复授权"))").font(.callout)
            } else {
                Picker("目标", selection: Binding(get: { targets[item.id] ?? "" }, set: { id in
                    targets[item.id] = id
                    if destination(item)?.url == nil { selected.remove(item.id) }
                })) {
                    if !locations.contains(where: { $0.id.isEmpty }) { Text("请选择目录").tag("") }
                    ForEach(locations) { location in
                        Text(verbatim: location.displayName + (location.url == nil ? String(appLocalized: "（不可用）") : "")).tag(location.id)
                    }
                }
            }
            if let folder = destination(item)?.destination {
                Text(verbatim: folder.userVisiblePath).font(.caption).textSelection(.enabled)
            }
            DisclosureGroup("查看来源和修订") {
                VStack(alignment: .leading, spacing: 4) {
                    Text(verbatim: item.cloudFiles.contains(item.book.id) ? String(appLocalized: "原件 · 等待从 iCloud 下载") : item.original.userVisiblePath)
                    if !item.revisions.isEmpty, let root = destination(item)?.url {
                        Text("修订目标 · \(root.appending(path: ReaderBookFolder.revisionFolder).userVisiblePath)")
                    }
                    ForEach(item.revisions.keys.sorted(), id: \.self) { id in
                        Text("修订 · \(id)")
                        Text(verbatim: item.cloudFiles.contains(id) ? String(appLocalized: "等待从 iCloud 下载") : (item.revisionPaths[id]?.userVisiblePath ?? ""))
                            .foregroundStyle(.secondary)
                    }
                }.font(.caption).textSelection(.enabled)
            }
            if let reason = item.issue ?? failures[item.id] {
                Text(verbatim: reason).font(.caption).foregroundStyle(.orange)
            }
        }.padding(.vertical, 6)
    }

    private func load() async {
        loading = true
        defer { loading = false }
        do {
            let destinations = try await ReaderLibrary.shared.importLocations()
            let items = try await ReaderLibrary.shared.legacyBooks()
            guard !Task.isCancelled, account == cloud.libraryRevision else { return }
            locations = destinations
            books = items
            selected.formIntersection(items.map(\.id))
            issue = nil
        } catch {
            books = []
            issue = error.localizedDescription
        }
    }

    private func migrate(_ batch: [ReaderBookFolder.LegacyBook]) async {
        defer { work = nil }
        var completed = Set<String>()
        for (index, item) in batch.enumerated() {
            guard !Task.isCancelled, account == cloud.libraryRevision, let target = destination(item) else { break }
            progress = "\(index + 1) / \(batch.count) · \(item.book.title)"
            do {
                try await ReaderLibrary.shared.migrateLegacyBook(item, to: target) { [account] file in
                    try await ReaderCloudController.shared.download(file, library: .shared, account: account)
                }
                completed.insert(item.id)
                failures[item.id] = nil
                selected.remove(item.id)
            } catch is CancellationError { break }
            catch { failures[item.id] = error.localizedDescription }
        }
        guard account == cloud.libraryRevision else { return }
        let count = completed.count
        if count > 0 { NotificationCenter.default.post(name: .readerLibraryChanged, object: nil) }
        progress = String(appLocalized: "已迁移 \(count) 本，未完成 \(batch.count - count) 本")
        if Task.isCancelled {
            books.removeAll { completed.contains($0.id) }
        } else {
            await load()
        }
    }
}

enum ReaderBookRecordTab {
    case journal, groups, revisions, script, editions

    func available(for format: ReaderFormat) -> Self {
        switch self {
        case .journal, .groups: self
        case .revisions, .script: format == .pdf ? self : .journal
        case .editions: format == .azw3 ? self : .journal
        }
    }
}

struct ReaderFileAvailabilityView: View {
    typealias Report = ReaderBookFolder.Availability
    let scope: ReaderBookGeneration
    let account: UUID
    var inline = false
    var recordTab: Binding<ReaderBookRecordTab>? = nil
    let format: ReaderFormat
    var pdfReplaced: ((ReaderLibrary.PDFOriginalReplacement) -> Void)? = nil
    var openReplacement: ((ReaderBook) -> Void)? = nil
    let openOriginal: (ReaderDirectBook) -> Void
    private let cloud = ReaderCloudController.shared
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var phase
    @State private var report: Report?
    @State private var versionRefresh = UUID()
    @State private var alternatives = [ReaderLibrary.OfflineEdition]()
    @State private var changedBook: ReaderLibrary.ChangedBookPreview?
    @State private var registeredTitle: String?
    @State private var category = ""
    @State private var revision = false
    @State private var selecting = false
    @State private var selectingDirectory = false
    @State private var locateDirectory: URL?
    #if os(iOS)
    @State private var locateAccess: ReaderImportSource?
    #endif
    @State private var work: Task<Void, Never>?
    @State private var issue: String?

    @State private var showInitialProgress = false

    private func recordPicker(_ selection: Binding<ReaderBookRecordTab>, compact: Bool) -> some View {
        Picker("书籍记录", selection: selection) {
            Text(compact ? "阅读" : "阅读记录").tag(ReaderBookRecordTab.journal)
            Text(compact ? "分组" : "PARA 分组").tag(ReaderBookRecordTab.groups)
            if format == .azw3 {
                Text(compact ? "版本" : "Reading Editions").tag(ReaderBookRecordTab.editions)
            }
            if format == .pdf {
                Text(compact ? "修订" : "修订记录").tag(ReaderBookRecordTab.revisions)
                Text(compact ? "脚本" : "PDF 脚本").tag(ReaderBookRecordTab.script)
            }
        }
        .pickerStyle(.segmented)
        .labelsHidden()
    }

    private var needsRecheck: Bool {
        report?.ready == false || issue != nil
    }

    private var showsSummary: Bool {
        inline && report?.ready == true && issue == nil
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            if showsSummary, let report {
                fileSummary(report.original, revision: false)
            } else if !inline || needsRecheck {
                Group {
                    if report?.original.state == .changed {
                        Text("原书文件已更新")
                    } else {
                        Text("核验与定位文件")
                    }
                }
                .font(inline ? .headline : .title2.bold())
            }
            if let report, !showsSummary {
                if inline {
                    fileDetails(report)
                } else {
                    Text(verbatim: report.book.title).font(.headline)
                    ScrollView { fileDetails(report) }
                }
            }
            if let registeredTitle {
                Label("已登记新书《\(registeredTitle)》", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
            }
            if let issue { Text(verbatim: issue).foregroundStyle(.orange).font(.callout) }
            if !inline || needsRecheck || (work != nil && (report != nil || showInitialProgress)) {
                HStack {
                    if work != nil {
                        ProgressView().controlSize(.small)
                        Text("待核验…")
                    } else {
                        if needsRecheck {
                            Button("Verify Again") { run { try await refresh() } }
                        }
                        Button("查找授权目录") { run { try await refresh(search: true) } }
                    }
                    if !inline {
                        Spacer()
                        Button("关闭") { dismiss() }.keyboardShortcut(.cancelAction)
                    }
                }
            }
            if let recordTab {
                Divider()
                let selection = Binding(get: { recordTab.wrappedValue.available(for: format) },
                                        set: { recordTab.wrappedValue = $0 })
                ViewThatFits(in: .horizontal) {
                    recordPicker(selection, compact: false).fixedSize(horizontal: true, vertical: false)
                    recordPicker(selection, compact: true)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                if selection.wrappedValue == .revisions, let report, report.book.format == .pdf {
                    ReaderPDFVersionsView(report: report, account: account, refreshID: versionRefresh,
                                          opened: openOriginal, selectRevision: { selectPDFRevision($0, report: report) },
                                          replaced: pdfReplaced)
                        .disabled(work != nil)
                }
            }
        }
        .padding(inline ? Edge.Set() : .all)
        #if os(macOS)
        .frame(minWidth: inline ? nil : 500, idealWidth: inline ? nil : 580,
               minHeight: inline ? nil : 390, idealHeight: inline ? nil : 500)
        #endif
        .task(id: work != nil && report == nil) {
            showInitialProgress = false
            guard inline, work != nil, report == nil else { return }
            do { try await Task.sleep(for: .milliseconds(200)) } catch { return }
            showInitialProgress = true
        }
        .onAppear { run { try await refresh(previewUpdate: true, reuseVerified: true) } }
        .onChange(of: phase) { if phase == .active && !selecting { run { try await refresh(reuseVerified: true) } } }
        .onReceive(NotificationCenter.default.publisher(for: ReaderBookFolder.changed)) { _ in
            guard inline, phase == .active, !selecting, changedBook == nil else { return }
            run { try await refresh(previewUpdate: true, reuseVerified: true) }
        }
        .onChange(of: cloud.libraryRevision) { if !inline { dismiss() } }
        .onDisappear { work?.cancel() }
        .fileImporter(isPresented: $selecting, allowedContentTypes: selectingDirectory ? [.folder] : ReaderFormat.allCases.map(\.contentType)) { result in
            guard let report else { return }
            do {
                let source = ReaderImportSource(try result.get())
                run {
                    if selectingDirectory {
                        try await ReaderLibrary.shared.locateOriginal(in: source, for: report)
                    } else {
                        try await ReaderLibrary.shared.locateFile(source, for: report, revision: revision, category: category)
                    }
                    try await refresh()
                    NotificationCenter.default.post(name: .readerLibraryChanged, object: nil)
                }
            } catch { issue = error.localizedDescription }
        }
        .fileDialogDefaultDirectory(locateDirectory)
        #if os(iOS)
        .onChange(of: selecting) { if !selecting { locateAccess = nil } }
        #endif
    }

    private func fileDetails(_ report: Report) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            fileRow(report.original, revision: false, report: report)
            if let version = report.revision {
                Divider()
                fileRow(version, revision: true, report: report)
            }
            if report.ready {
                Label("原件与所选版本已核验，可离线阅读", systemImage: "checkmark.circle.fill")
                    .foregroundStyle(.green)
            } else if report.original.state == .verified && report.revision != nil {
                Text("目标修订不可用。单独打开原版不会改变书库的版本选择和续读位置。")
                    .font(.callout).foregroundStyle(.secondary)
                Button("单独打开原版") {
                    run {
                        let original = try await ReaderLibrary.shared.openVerifiedOriginal(report)
                        guard account == cloud.libraryRevision, !Task.isCancelled else { return }
                        if !inline { dismiss() }
                        openOriginal(original)
                    }
                }
            }
            Divider()
            ForEach(alternatives) { item in
                Button("单独打开 \(item.format.rawValue.uppercased()) 修订 · \(item.date.formatted()) · \(item.id.prefix(8))") {
                    run {
                        let direct = try await ReaderLibrary.shared.openOfflineEdition(item, report: report)
                        guard account == cloud.libraryRevision, !Task.isCancelled else { return }
                        if !inline { dismiss() }
                        openOriginal(direct)
                    }
                }
                .help("不会更改所选修订或原续读位置")
            }
            if report.locations.isEmpty {
                Text("请先在设置 → 书库 → 存储位置授权目录。")
            } else {
                let destinations = report.locations.filter(\.writable)
                if !destinations.isEmpty {
                    Picker("目录外文件复制到", selection: $category) {
                        if !destinations.contains(where: { $0.id.isEmpty }) { Text("请选择分类").tag("") }
                        ForEach(destinations) { location in
                            Text(verbatim: location.displayName).tag(location.id)
                        }
                    }
                    if let target = destinations.first(where: { $0.id == category }), let root = target.url {
                        Text("原件 · \(target.destination?.userVisiblePath ?? "")")
                        if report.revision != nil {
                            Text("修订 · \(root.appending(path: ReaderBookFolder.revisionFolder).userVisiblePath)")
                        }
                    }
                }
                Text("已授权目录中的文件原地关联。目录外的文件会保留来源，核验通过后复制到可写目录。")
                    .foregroundStyle(.secondary)
            }
        }
        .font(.callout).frame(maxWidth: .infinity, alignment: .leading)
        .disabled(work != nil)
    }

    private var actionLayout: AnyLayout {
        inline ? AnyLayout(VStackLayout(alignment: .leading, spacing: 8)) : AnyLayout(HStackLayout())
    }

    private func showsLocateIcon(_ file: Report.File, revision: Bool) -> Bool {
        #if os(macOS)
        !revision && (file.state == .missing || file.state == .ambiguous)
        #else
        false
        #endif
    }

    private static func existingDirectory(for file: URL?, within root: URL? = nil) -> URL? {
        guard let file, file.isFileURL else { return nil }
        var directory = file.deletingLastPathComponent()
        while directory.path != "/" {
            if let root, !directory.pathComponents.starts(with: root.pathComponents) { break }
            if (try? directory.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true,
               FileManager.default.isReadableFile(atPath: directory.path) {
                return directory
            }
            let parent = directory.deletingLastPathComponent()
            guard parent != directory else { break }
            directory = parent
        }
        return nil
    }

    #if os(iOS)
    private func savedReference(_ file: Report.File) -> ReaderBookFolder.Reference? {
        file.bindingKey.flatMap { try? ReaderBookFolder.Reference(key: $0) }
    }

    private func originalPath(_ file: Report.File) -> String? {
        if let url = file.url { return url.userVisiblePath }
        // A disconnected folder can still have a saved relative path. Display only.
        guard let ref = savedReference(file) else { return report?.book.pdfImportName }
        guard !ref.location.isEmpty, let folder = report?.locations.first(where: { $0.id == ref.location }) else { return ref.path }
        return folder.displayName + "/" + ref.path
    }

    private func prepareFilesPicker(_ file: Report.File?) {
        locateDirectory = nil
        locateAccess = nil
        guard let file, let ref = savedReference(file),
              let folder = report?.locations.first(where: { $0.id == ref.location }),
              let root = ref.path.hasPrefix("Inbox/") ? folder.siblingInbox ?? folder.url : folder.url else { return }
        locateAccess = ReaderImportSource(root)
        locateDirectory = Self.existingDirectory(for: file.url, within: root)
    }
    #endif

    private func locateButton(revision: Bool) -> some View {
        Button(revision ? "定位修订…" : "定位原件…", systemImage: "folder.fill") {
            self.revision = revision
            selectingDirectory = false
            #if os(macOS)
            locateDirectory = Self.existingDirectory(for: revision ? report?.revision?.url : report?.original.url)
            #else
            prepareFilesPicker(revision ? report?.revision : report?.original)
            #endif
            selecting = true
        }
        .disabled(report?.locations.isEmpty != false)
    }

    @ViewBuilder
    private var locateOriginalIcon: some View {
        if work == nil {
            locateButton(revision: false)
                .labelStyle(.iconOnly)
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
                .help("定位原件…")
        }
    }

    private func selectPDFRevision(_ id: String?, report: Report) {
        run {
            let library = ReaderLibrary.shared
            if id == nil { _ = try await library.file(for: report.book) }
            try Task.checkCancellation()
            guard account == cloud.libraryRevision else { throw ReaderFailure.cloudAccountChanged }
            try await library.choosePDFRevision(id, for: scope.bookID, expected: report.book.pdfRevisionID,
                                                expectedGeneration: scope.number)
            NotificationCenter.default.post(name: .readerLibraryChanged, object: nil)
            NotificationCenter.default.post(name: .readerPDFEditsChanged, object: scope.bookID)
            cloud.requestSync()
            try await refresh(reuseVerified: true)
        }
    }

    private func fileSummary(_ file: Report.File, revision: Bool) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(revision ? "所选修订" : "原件").font(.headline)
                if inline, !revision, let report, report.book.format == .pdf {
                    if report.book.pdfRevisionID == nil {
                        Text("当前版本").font(.caption).foregroundStyle(.secondary)
                    } else if file.state == .verified {
                        Button("设为当前版本") { selectPDFRevision(nil, report: report) }
                            .buttonStyle(.borderless)
                    }
                    if file.state == .verified && (report.ready || report.revision == nil) {
                        Button("单独打开") {
                            run {
                                let original = try await ReaderLibrary.shared.openVerifiedOriginal(report)
                                guard account == cloud.libraryRevision, !Task.isCancelled else { return }
                                openOriginal(original)
                            }
                        }
                        .buttonStyle(.borderless)
                    }
                }
                Spacer()
                Text(verbatim: !revision && file.state == .missing ? String(appLocalized: "找不到原件") : file.state.displayName)
                    .foregroundStyle(file.state == .verified ? Color.green : Color.orange)
                if file.url == nil, showsLocateIcon(file, revision: revision) {
                    locateOriginalIcon
                }
            }
            #if os(iOS)
            if !revision, file.state != .verified, let path = originalPath(file) {
                Text(verbatim: path)
                    .font(.caption)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            } else if let url = file.url {
                ReaderBookFilePath(url: url, state: file.state)
            }
            #else
            if let url = file.url {
                HStack(alignment: .lastTextBaseline, spacing: 4) {
                    ReaderBookFilePath(url: url, state: file.state)
                    if showsLocateIcon(file, revision: revision) { locateOriginalIcon }
                }
            }
            #endif
        }
    }

    private func fileRow(_ file: Report.File, revision: Bool, report: Report) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            fileSummary(file, revision: revision)
            actionLayout {
                #if os(iOS)
                if !revision, file.state != .verified, file.state != .pending, report.originalFilename != nil {
                    Button("选择所在文件夹…", systemImage: "folder") {
                        selectingDirectory = true
                        prepareFilesPicker(file)
                        selecting = true
                    }
                    .disabled(report.locations.isEmpty)
                    Text("在已授权的书库目录中选择文件夹，按原文件名核验，不复制文件。")
                        .font(.caption).foregroundStyle(.secondary)
                }
                #endif
                if file.state != .pending, !showsLocateIcon(file, revision: revision) {
                    locateButton(revision: revision)
                        #if os(macOS)
                        .labelStyle(.titleOnly)
                        #endif
                }
                if file.state == .changed, file.bindingKey != nil, file.url != nil {
                    Button("预览变化文件…") {
                        run {
                            changedBook = nil
                            let preview = try await ReaderLibrary.shared.previewChangedBook(report, revision: revision)
                            guard !Task.isCancelled, account == cloud.libraryRevision else { return }
                            changedBook = preview
                        }
                    }
                }
                if file.state == .download {
                    let copy = file.cloudAsset && file.url == nil && report.locations.contains { $0.id == category && $0.writable }
                    Button(copy ? "下载到所选目录并核验" : "下载并核验") {
                        run {
                            if file.bindingKey != nil {
                                try await ReaderLibrary.shared.downloadLinkedFile(report, revision: revision)
                                try await refresh()
                                NotificationCenter.default.post(name: .readerLibraryChanged, object: nil)
                                return
                            }
                            let fileURL: URL
                            if revision, let id = report.book.pdfRevisionID,
                               let pdf = try await ReaderLibrary.shared.pdfRevision(id, for: scope.bookID) {
                                fileURL = try await cloud.file(for: pdf, library: .shared, account: account)
                            } else if revision, let id = report.book.epubRevisionID,
                                      let epub = try await ReaderLibrary.shared.derivedEPUB(id, for: scope) {
                                fileURL = try await cloud.file(for: epub, library: .shared, account: account)
                            } else if !revision {
                                fileURL = try await cloud.file(for: report.book, library: .shared, account: account)
                            } else { throw ReaderFailure.cloudFileNotReady }
                            if copy {
                                try await ReaderLibrary.shared.locateFile(ReaderImportSource(fileURL), for: report,
                                                                         revision: revision, category: category)
                            }
                            try await refresh()
                            NotificationCenter.default.post(name: .readerLibraryChanged, object: nil)
                        }
                    }
                }
            }
            if let changedBook, changedBook.revision == revision {
                replacementPreview(changedBook)
            }
        }
    }

    private func replacementPreview(_ preview: ReaderLibrary.ChangedBookPreview) -> some View {
        let book = preview.candidate
        return VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top, spacing: 12) {
                if let data = book.coverPreview {
                    #if os(macOS)
                    if let image = NSImage(data: data) {
                        Image(nsImage: image).resizable().scaledToFit().frame(width: 64, height: 88)
                    }
                    #else
                    if let image = UIImage(data: data) {
                        Image(uiImage: image).resizable().scaledToFit().frame(width: 64, height: 88)
                    }
                    #endif
                }
                VStack(alignment: .leading, spacing: 4) {
                    Text(verbatim: book.title).font(.headline)
                    if !book.author.isEmpty { Text(verbatim: book.author) }
                    HStack {
                        Text(verbatim: book.format.rawValue.uppercased())
                        Text(verbatim: ByteCountFormatter.string(fromByteCount: book.bytes, countStyle: .file))
                        if let pages = preview.pages { Text("\(pages) 页") }
                        if book.requiresPassword { Image(systemName: "lock.fill").accessibilityLabel("需要密码") }
                    }
                    Text(verbatim: "SHA-256  " + book.id).font(.caption.monospaced()).textSelection(.enabled)
                }
            }
            if let transfer = preview.transfer {
                Text("替换后沿用当前路径、分类、阅读进度、书签、高亮和笔记。旧记录移入最近删除，不会覆盖磁盘文件。")
                if book.format == .pdf {
                    Text("PDF 按页码迁移批注。如页面顺序或尺寸改变，请登记为新书。").foregroundStyle(.orange)
                }
                if transfer.unresolved > 0 {
                    Text("有 \(transfer.unresolved) 项无法确认位置。原记录保留，替换后可能需要手动定位。").foregroundStyle(.orange)
                }
            }
            Text(preview.revision ? "新书会复制到该分类目录或 Inbox，保留修订文件。" :
                "登记为新书将使用当前路径，不迁移阅读记录。原书需重新定位原件。").foregroundStyle(.secondary)
            actionLayout {
                Button("取消") { changedBook = nil }
                Button("登记为新书") { register(preview, replacing: false) }
                if preview.transfer != nil {
                    Button("替换原书") { register(preview, replacing: true) }
                        .buttonStyle(.borderedProminent)
                }
            }
        }
        .padding(12).background(.quaternary, in: RoundedRectangle(cornerRadius: 10))
    }

    private func register(_ preview: ReaderLibrary.ChangedBookPreview, replacing: Bool) {
        run {
            let saved = try await ReaderLibrary.shared.registerChangedBook(preview, replacingOriginal: replacing)
            guard account == cloud.libraryRevision else { return }
            NotificationCenter.default.post(name: .readerLibraryChanged, object: nil)
            cloud.requestSync()
            changedBook = nil
            if replacing {
                if !inline { dismiss() }
                if !Task.isCancelled { openReplacement?(saved) }
            } else {
                registeredTitle = saved.title
                try await refresh()
            }
        }
    }

    private func refresh(search: Bool = false, previewUpdate: Bool = false, reuseVerified: Bool = false) async throws {
        changedBook = nil
        let latest = try await ReaderLibrary.shared.fileAvailability(
            scope, search: search, reuseVerified: reuseVerified, searchMissingOriginal: inline
        )
        let editions = latest.ready || (inline && latest.book.format == .pdf) ? [] : try await ReaderLibrary.shared.offlineEditions(latest)
        try Task.checkCancellation()
        guard account == cloud.libraryRevision else { throw ReaderFailure.cloudAccountChanged }
        alternatives = editions
        report = latest
        if inline && latest.book.format == .pdf { versionRefresh = UUID() }
        if previewUpdate, latest.original.state == .changed, latest.original.bindingKey != nil {
            let preview = try await ReaderLibrary.shared.previewChangedBook(latest, revision: false)
            try Task.checkCancellation()
            guard account == cloud.libraryRevision else { return }
            changedBook = preview
        }
        if search { NotificationCenter.default.post(name: .readerLibraryChanged, object: nil) }
    }

    private func run(_ action: @escaping @MainActor () async throws -> Void) {
        guard work == nil, account == cloud.libraryRevision else { return }
        registeredTitle = nil
        issue = nil
        work = Task {
            defer { work = nil }
            do { try await action() }
            catch is CancellationError {}
            catch {
                let message = error.localizedDescription
                do { try await refresh() } catch { report = nil }
                issue = message
            }
        }
    }
}
