import SwiftUI
import UniformTypeIdentifiers

struct ReaderCloudSettingsView: View {
    private let cloud = ReaderCloudController.shared
    @State private var progress: ReaderCloudProgress?
    @State private var loadError: String?
    @State private var loadedLibraryRevision: UUID?
    @State private var location: String?
    @State private var categories = [ReaderBookFolder.Location]()
    @State private var categoryName = ""
    @State private var choosingCategory = false
    @State private var removingCategory: ReaderBookFolder.Location?
    @State private var choosingFolder = false
    @State private var showMigration = false
    @State private var folderIssue: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("存储位置").font(.headline)
            Text(verbatim: location ?? "未设置收书目录").font(.caption).textSelection(.enabled)
            Text("选择可写的本机目录后，可以添加分类目录。收书时默认复制到 Inbox，保留原件。更换主目录会断开原书架的文件关联。")
                .font(.caption).foregroundStyle(.secondary)
            Button("设置收书目录…") { choosingFolder = true }
                .fileImporter(isPresented: $choosingFolder, allowedContentTypes: [.folder]) { result in
                    do {
                        let access = ReaderImportSource(try result.get())
                        let revision = cloud.libraryRevision
                        Task {
                            defer { withExtendedLifetime(access) {} }
                            guard revision == cloud.libraryRevision else { return }
                            do {
                                try await ReaderLibrary.shared.linkBookFolder(access.url, writable: true)
                                try await refreshLocation(revision)
                                NotificationCenter.default.post(name: .readerLibraryChanged, object: nil)
                            } catch { folderIssue = error.localizedDescription }
                        }
                    } catch { folderIssue = error.localizedDescription }
                }
            categorySettings
            Button("迁移旧书库…") { showMigration = true }
                .sheet(isPresented: $showMigration) {
                    ReaderMigrationView(account: cloud.libraryRevision)
                }
            if let folderIssue { Text(verbatim: folderIssue).font(.caption).foregroundStyle(.orange) }
            Divider()
            Toggle("Sync Library with iCloud", isOn: Binding(get: { cloud.enabled }, set: cloud.setEnabled))
            Text("Access this library on your Mac and iPad when both use the same Apple Account.")
                .font(.caption).foregroundStyle(.secondary)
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
        }
        .task(id: cloud.libraryRevision) {
            location = nil
            categories = []
            showMigration = false
            categoryName = ""
            removingCategory = nil
            choosingCategory = false
            do { try await refreshLocation(cloud.libraryRevision) }
            catch { folderIssue = error.localizedDescription }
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
    }

    private var categorySettings: some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(categories) { category in
                HStack {
                    VStack(alignment: .leading) {
                        Text(verbatim: category.name)
                        Text(verbatim: category.url?.path ?? "授权不可用").font(.caption)
                            .foregroundStyle(.secondary).textSelection(.enabled)
                    }
                    Spacer()
                    Button("断开", role: .destructive) { removingCategory = category }
                }
            }
            if location?.hasSuffix("/Inbox") == true {
                HStack {
                    TextField("分类名称", text: $categoryName)
                    Button("选择分类目录…") { choosingCategory = true }
                        .disabled(categoryName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
                .fileImporter(isPresented: $choosingCategory, allowedContentTypes: [.folder]) { result in
                    guard case .success(let url) = result else {
                        if case .failure(let error) = result { folderIssue = error.localizedDescription }
                        return
                    }
                    let access = ReaderImportSource(url)
                    let revision = cloud.libraryRevision
                    let name = categoryName
                    Task {
                        defer { withExtendedLifetime(access) {} }
                        guard revision == cloud.libraryRevision else { return }
                        do {
                            try await ReaderLibrary.shared.addBookCategory(name, folder: url)
                            try await refreshLocation(revision)
                            categoryName = ""
                            NotificationCenter.default.post(name: .readerLibraryChanged, object: nil)
                        } catch { folderIssue = error.localizedDescription }
                    }
                }
            }
        }
        .confirmationDialog("断开分类目录？", isPresented: Binding(get: { removingCategory != nil },
                            set: { if !$0 { removingCategory = nil } }), presenting: removingCategory) { category in
            Button("断开", role: .destructive) {
                let revision = cloud.libraryRevision
                Task {
                    guard revision == cloud.libraryRevision, let id = UUID(uuidString: category.id) else { return }
                    do {
                        try await ReaderLibrary.shared.removeBookCategory(id)
                        try await refreshLocation(revision)
                        NotificationCenter.default.post(name: .readerLibraryChanged, object: nil)
                    } catch { folderIssue = error.localizedDescription }
                }
            }
        } message: { category in
            Text("将移除「\(category.name)」的本机文件关联，保留书目、进度和原文件。")
        }
    }

    private func refreshLocation(_ revision: UUID) async throws {
        let locations = try await ReaderLibrary.shared.importLocations()
        guard revision == cloud.libraryRevision else { throw ReaderFailure.cloudAccountChanged }
        categories = locations.filter { !$0.id.isEmpty }
        let path = try await ReaderLibrary.shared.bookFolderLocation()
        guard revision == cloud.libraryRevision else { throw ReaderFailure.cloudAccountChanged }
        location = path
        folderIssue = nil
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
                Text("继续上次迁移 · \(destination(item)?.name ?? "请恢复授权")").font(.callout)
            } else {
                Picker("目标", selection: Binding(get: { targets[item.id] ?? "" }, set: { id in
                    targets[item.id] = id
                    if destination(item)?.url == nil { selected.remove(item.id) }
                })) {
                    if !locations.contains(where: { $0.id.isEmpty }) { Text("请选择目录").tag("") }
                    ForEach(locations) { location in
                        Text(verbatim: location.name + (location.url == nil ? "（不可用）" : "")).tag(location.id)
                    }
                }
            }
            if let folder = destination(item)?.destination {
                Text(verbatim: folder.path).font(.caption).textSelection(.enabled)
            }
            DisclosureGroup("查看来源和修订") {
                VStack(alignment: .leading, spacing: 4) {
                    Text(verbatim: item.cloudFiles.contains(item.book.id) ? "原件 · 等待从 iCloud 下载" : item.original.path)
                    if !item.revisions.isEmpty, let root = destination(item)?.url {
                        Text(verbatim: "修订目标 · " + root.appending(path: ReaderBookFolder.revisionFolder).path)
                    }
                    ForEach(item.revisions.keys.sorted(), id: \.self) { id in
                        Text(verbatim: "修订 · " + id)
                        Text(verbatim: item.cloudFiles.contains(id) ? "等待从 iCloud 下载" : (item.revisionPaths[id]?.path ?? ""))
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
        progress = "已迁移 \(count) 本，未完成 \(batch.count - count) 本"
        if Task.isCancelled {
            books.removeAll { completed.contains($0.id) }
        } else {
            await load()
        }
    }
}
