import SwiftUI

struct ReaderNoteConnectionSettings: View {
    let account: UUID
    private let cloud = ReaderCloudController.shared
    @State private var library: ReaderLibrary?
    @State private var githubBinding: ReaderGitHubBinding?
    @State private var showingGitHubSettings = false
    @State private var githubIssue: String?

    var body: some View {
        Section("GitHub Notes") {
            if let githubBinding {
                Text(verbatim: githubBinding.name)
            }
            Button("GitHub Settings…") { showingGitHubSettings = true }
                .disabled(library == nil || githubIssue != nil)
            if let githubIssue { Text(verbatim: githubIssue).foregroundStyle(.secondary) }
        }
        .sheet(isPresented: $showingGitHubSettings) {
            if let library, account == cloud.libraryRevision {
                ReaderGitHubNotesSettings(library: library, existing: githubBinding) { binding in
                    githubBinding = binding
                    NotificationCenter.default.post(name: .readerNoteConnectionsChanged, object: nil)
                }
            }
        }
        .task { await load() }
    }

    private func load() async {
        do {
            let library = try await ReaderLibrary.shared.currentLibrary()
            let binding = try await library.githubNotesBinding()
            guard !Task.isCancelled, account == cloud.libraryRevision else { return }
            githubBinding = binding
            githubIssue = nil
            self.library = library
        } catch {
            guard !Task.isCancelled, account == cloud.libraryRevision else { return }
            githubIssue = error.localizedDescription
        }
    }
}

extension Notification.Name {
    static let readerNoteConnectionsChanged = Self("Synomancer.readerNoteConnectionsChanged")
}
