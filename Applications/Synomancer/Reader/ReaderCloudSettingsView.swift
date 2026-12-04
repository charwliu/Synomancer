import SwiftUI

struct ReaderCloudSettingsView: View {
    private let cloud = ReaderCloudController.shared
    @State private var progress: ReaderCloudProgress?
    @State private var loadError: String?
    @State private var loadedLibraryRevision: UUID?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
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
}
