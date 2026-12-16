import SwiftUI
import UniformTypeIdentifiers

struct ReaderCloudSettingsView: View {
    private let cloud = ReaderCloudController.shared
    @State private var progress: ReaderCloudProgress?
    @State private var loadError: String?
    @State private var loadedLibraryRevision: UUID?
    @State private var location: String?
    @State private var choosingFolder = false
    @State private var folderIssue: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("存储位置").font(.headline)
            Text(verbatim: location ?? "未设置收书目录").font(.caption).textSelection(.enabled)
            Text("选择可写的本机目录后，外部导入会复制到 Inbox 并保留原件。目录内的书原地登记。更换目录会断开原书架的文件关联。")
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

    private func refreshLocation(_ revision: UUID) async throws {
        let path = try await ReaderLibrary.shared.bookFolderLocation()
        guard revision == cloud.libraryRevision else { throw ReaderFailure.cloudAccountChanged }
        location = path
        folderIssue = nil
    }
}
