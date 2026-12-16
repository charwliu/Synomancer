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
