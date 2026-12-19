import SwiftUI
import UniformTypeIdentifiers

struct ReaderNoteConnectionSettings: View {
    let account: UUID
    private let cloud = ReaderCloudController.shared
    @State private var library: ReaderLibrary?
    @State private var markdownFolder: URL?
    @State private var githubBinding: ReaderGitHubBinding?
    @State private var choosingFolder = false
    @State private var showingGitHubSettings = false
    @State private var updatingFolder = false
    @State private var folderIssue: String?
    @State private var githubIssue: String?

    var body: some View {
        Section("Markdown Folder") {
            if let markdownFolder {
                Text(verbatim: markdownFolder.path(percentEncoded: false))
                    .textSelection(.enabled)
                #if os(macOS)
                Button("Show in Finder", systemImage: "folder") {
                    NSWorkspace.shared.activateFileViewerSelecting([markdownFolder])
                }
                #endif
            }
            Button(markdownFolder == nil ? "Choose Writable Folder…" : "Change Folder…") {
                choosingFolder = true
            }
            if markdownFolder != nil {
                Button("Disconnect Folder", role: .destructive) {
                    Task { await updateFolder(nil) }
                }
            }
            if let folderIssue { Text(verbatim: folderIssue).foregroundStyle(.secondary) }
        }
        .disabled(library == nil || updatingFolder)
        .fileImporter(isPresented: $choosingFolder, allowedContentTypes: [.folder]) { result in
            switch result {
            case .success(let folder): Task { await updateFolder(folder) }
            case .failure(let error): folderIssue = error.localizedDescription
            }
        }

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
            do {
                let binding = try await library.githubNotesBinding()
                guard !Task.isCancelled, account == cloud.libraryRevision else { return }
                githubBinding = binding
                githubIssue = nil
            } catch {
                guard !Task.isCancelled, account == cloud.libraryRevision else { return }
                githubIssue = error.localizedDescription
            }
            do {
                let folder = try await library.markdownWorkspaceFolder()
                guard !Task.isCancelled, account == cloud.libraryRevision else { return }
                markdownFolder = folder
                folderIssue = nil
            } catch {
                guard !Task.isCancelled, account == cloud.libraryRevision else { return }
                folderIssue = error.localizedDescription
            }
            self.library = library
        } catch {
            guard !Task.isCancelled, account == cloud.libraryRevision else { return }
            folderIssue = error.localizedDescription
            githubIssue = error.localizedDescription
        }
    }

    private func updateFolder(_ folder: URL?) async {
        guard let library, account == cloud.libraryRevision, !updatingFolder else { return }
        updatingFolder = true
        defer { updatingFolder = false }
        do {
            if let folder { try await library.linkMarkdownWorkspace(folder) }
            else { try await library.unlinkMarkdownWorkspace() }
            guard account == cloud.libraryRevision else { return }
            folderIssue = nil
            markdownFolder = folder
            NotificationCenter.default.post(name: .readerNoteConnectionsChanged, object: nil)
            if folder != nil {
                let result = try await library.reconcileMarkdownWorkspace()
                guard account == cloud.libraryRevision else { return }
                folderIssue = result.issue
                if result.addedRevisions { cloud.requestSync() }
            }
        } catch {
            guard account == cloud.libraryRevision else { return }
            folderIssue = error.localizedDescription
        }
    }
}

extension Notification.Name {
    static let readerNoteConnectionsChanged = Self("Synomancer.readerNoteConnectionsChanged")
}
