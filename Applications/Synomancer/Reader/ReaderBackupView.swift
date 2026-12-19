import SwiftUI
#if os(macOS)
import AppKit
#else
import UIKit
#endif

struct ReaderBackupView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var cloud = ReaderCloudController.shared
    @State private var importing = false
    @State private var operation: Task<Void, Never>?
    @State private var preview: ReaderBackupPreview?
    @State private var replaceConflicts = false
    @State private var destinationID = ""
    @State private var message: String?
    #if os(iOS)
    @State private var package: Export?
    #endif

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Button("Create Full Backup", systemImage: "externaldrive.badge.plus", action: create)
                    Button("Open Backup for Restore", systemImage: "arrow.down.doc") { importing = true }
                }
                .disabled(operation != nil)
                if let preview {
                    Section("Restore Preview") {
                        LabeledContent("Books", value: preview.contents.catalog.books.count.formatted())
                        LabeledContent("PDF Revisions", value: preview.contents.catalog.revisions.count.formatted())
                        LabeledContent("派生 EPUB", value: preview.restoredCatalog.editions.count.formatted())
                        LabeledContent("New Records", value: preview.newRecords.formatted())
                        LabeledContent("Conflicts", value: preview.conflicts.count.formatted())
                        if !preview.conflicts.isEmpty {
                            NavigationLink("Review Conflicts") { conflictList(preview) }
                            Picker("Conflicting Records", selection: $replaceConflicts) {
                                Text("Keep Current Records").tag(false)
                                Text("Use Backup Records").tag(true)
                            }
                        }
                        if !preview.restoredCatalog.books.isEmpty {
                            restoreDestination(preview)
                        }
                        Button("Restore Library Records", action: restore)
                            .disabled(!preview.restoredCatalog.books.isEmpty && destination(preview) == nil)
                    }
                    .disabled(operation != nil)
                }
                if operation != nil {
                    Section {
                        ProgressView("Working on Library Backup…")
                        Button("Cancel Operation", role: .cancel) { operation?.cancel() }
                    }
                }
            }
            .navigationTitle("Library Backup")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Done") { dismiss() } }
            }
            .fileImporter(isPresented: $importing, allowedContentTypes: [ReaderBackupArchive.contentType]) { selection in
                do { inspect(try selection.get()) }
                catch { message = error.localizedDescription }
            }
            #if os(iOS)
            .sheet(item: $package) { export in
                ReaderBackupExporter(package: export.package) { saved in
                    package = nil
                    if saved { message = String(appLocalized: "Library backup saved.") }
                }
            }
            #endif
            .alert("Library Backup", isPresented: Binding(get: { message != nil }, set: { if !$0 { message = nil } })) {
                Button("OK", role: .cancel) { message = nil }
            } message: {
                Text(message ?? "")
            }
            .onChange(of: cloud.libraryRevision) {
                operation?.cancel()
                preview = nil
                #if os(iOS)
                package = nil
                #endif
            }
        }
        .frame(minWidth: 360, minHeight: 320)
        .onDisappear { operation?.cancel() }
    }

    private func destination(_ preview: ReaderBackupPreview) -> ReaderBookFolder.Location? {
        preview.destinations.first { $0.id == destinationID && $0.writable && $0.url != nil }
    }

    @ViewBuilder
    private func restoreDestination(_ preview: ReaderBackupPreview) -> some View {
        let locations = preview.destinations.filter { $0.writable && $0.url != nil }
        if locations.isEmpty {
            Text("请先在「设置 → 书库 → 存储位置」授权可写目录，然后重新打开备份。")
                .foregroundStyle(.orange)
        } else {
            Picker("恢复到", selection: $destinationID) {
                ForEach(locations) { location in Text(verbatim: location.displayName).tag(location.id) }
            }
            if let folder = destination(preview), let root = folder.url, let originals = folder.destination {
                VStack(alignment: .leading, spacing: 5) {
                    Text("原件 · \(originals.userVisiblePath)")
                    if !preview.restoredCatalog.revisions.isEmpty || !preview.restoredCatalog.editions.isEmpty {
                        Text("修订 · \(root.appending(path: ReaderBookFolder.revisionFolder).userVisiblePath)")
                    }
                    Text("同名且内容一致时复用，否则另存。恢复成功后，备份中的书籍改为从此目录读取，原位置的文件会保留。")
                    Text("冲突选项只影响书库记录。中断后可重新打开同一备份，选择相同目录重试。")
                }
                .font(.callout).foregroundStyle(.secondary).textSelection(.enabled)
            }
        }
    }

    private func conflictList(_ preview: ReaderBackupPreview) -> some View {
        List(preview.conflicts.indices, id: \.self) { index in
            let record = preview.conflicts[index]
            VStack(alignment: .leading) {
                Text(record.kind.backupName).font(.caption).foregroundStyle(.secondary)
                Text(conflictName(record, in: preview))
            }
        }
        .navigationTitle("Conflicting Records")
    }

    private func conflictName(_ record: ReaderBackupRecord, in preview: ReaderBackupPreview) -> String {
        let fields = (try? JSONSerialization.jsonObject(with: record.payload)) as? [String: Any]
        let currentFields = preview.existing[record.key].flatMap {
            (try? JSONSerialization.jsonObject(with: $0)) as? [String: Any]
        }
        for key in ["title", "name", "note", "contents"] {
            guard let incoming = fields?[key] as? String, !incoming.isEmpty else { continue }
            if let current = currentFields?[key] as? String, current != incoming {
                return "\(current) → \(incoming)"
            }
            return incoming
        }
        if let bookID = fields?["bookID"] as? String, let title = preview.contents.catalog.labels[bookID] {
            return title
        }
        return record.id
    }

    private func create() {
        run {
            let revision = cloud.libraryRevision
            let result = try await cloud.createLibraryBackup()
            try Task.checkCancellation()
            #if os(macOS)
            let panel = NSSavePanel()
            panel.allowedContentTypes = [ReaderBackupArchive.contentType]
            panel.nameFieldStringValue = ReaderBackupArchive.filename
            let response = await withCheckedContinuation { continuation in
                panel.begin { result in continuation.resume(returning: result) }
            }
            guard response == .OK, let destination = panel.url else { return }
            guard revision == cloud.libraryRevision else { throw ReaderFailure.cloudAccountChanged }
            try await publish(result, to: destination)
            message = String(appLocalized: "Library backup saved.")
            #else
            guard revision == cloud.libraryRevision else { throw ReaderFailure.cloudAccountChanged }
            package = Export(package: result)
            #endif
        }
    }

    private func inspect(_ url: URL) {
        run {
            preview = nil
            let revision = cloud.libraryRevision
            let contents = try await read(url)
            guard revision == cloud.libraryRevision else { throw ReaderFailure.cloudAccountChanged }
            let plan = try await ReaderLibrary.shared.previewRestore(contents)
            guard revision == cloud.libraryRevision else { throw ReaderFailure.cloudAccountChanged }
            try Task.checkCancellation()
            replaceConflicts = false
            destinationID = plan.destinations.first { $0.writable && $0.url != nil }?.id ?? ""
            preview = plan
        }
    }

    private func restore() {
        guard let preview else { return }
        let replace = replaceConflicts
        let location = preview.restoredCatalog.books.isEmpty ? nil : destination(preview)
        guard preview.restoredCatalog.books.isEmpty || location != nil else { return }
        let revision = cloud.libraryRevision
        run {
            do {
                try await ReaderLibrary.shared.restoreBackup(preview, replaceConflicts: replace, destination: location)
            } catch ReaderBackupError.libraryChanged {
                let refreshed = try await ReaderLibrary.shared.previewRestore(preview.contents)
                try Task.checkCancellation()
                guard revision == cloud.libraryRevision else { throw ReaderFailure.cloudAccountChanged }
                self.preview = refreshed
                if destination(refreshed) == nil {
                    destinationID = refreshed.destinations.first { $0.writable && $0.url != nil }?.id ?? ""
                }
                replaceConflicts = false
                throw ReaderBackupError.libraryChanged
            }
            guard revision == cloud.libraryRevision else { throw ReaderFailure.cloudAccountChanged }
            self.preview = nil
            NotificationCenter.default.post(name: .readerLibraryChanged, object: nil)
            cloud.requestSync()
            message = String(appLocalized: "Library backup restored.")
        }
    }

    private func run(_ body: @escaping @MainActor () async throws -> Void) {
        guard operation == nil else { return }
        operation = Task {
            defer { operation = nil }
            do { try await body() }
            catch is CancellationError {}
            catch { message = error.localizedDescription }
        }
    }

    private nonisolated func read(_ url: URL) async throws -> ReaderBackupContents {
        try ReaderBackupArchive.read(url)
    }

    private nonisolated func publish(_ package: ReaderBackupPackage, to destination: URL) async throws {
        try ReaderBackupArchive.publish(package, to: destination)
    }

    #if os(iOS)
    private struct Export: Identifiable {
        let id = UUID()
        let package: ReaderBackupPackage
    }
    #endif
}

private extension ReaderRecordKind {
    var backupName: String {
        switch self {
        case .bookClosure: String(appLocalized: "Closed Book Generation")
        case .aiTurn: String(appLocalized: "AI Conversation Turn")
        case .aiClosure: String(appLocalized: "Cleared AI Conversation")
        case .noteRevision: String(appLocalized: "Note Revision")
        case .noteAttachment: String(appLocalized: "Note Attachment")
        case .noteLifecycle: String(appLocalized: "Note Deletion Status")
        case .noteRevisionRetirement: String(appLocalized: "Retired Note Revision")
        case .notebook: String(appLocalized: "Notebook")
        case .notePlacement: String(appLocalized: "Notebook Membership")
        case .noteTag: String(appLocalized: "Note Tag")
        case .noteTagLink: String(appLocalized: "Note Tag Assignment")
        case .notePin: String(appLocalized: "Pinned Note")
        case .noteGitCommit: String(appLocalized: "Note Git Commit")
        case .book: String(appLocalized: "Book")
        case .collection: String(appLocalized: "Collection")
        case .membership: String(appLocalized: "Collection Membership")
        case .bookmark: String(appLocalized: "Bookmark")
        case .pdfMark: String(appLocalized: "PDF Annotation")
        case .textMark: String(appLocalized: "Highlight or Note")
        case .epubRevision: String(appLocalized: "Derived EPUB")
        case .pdfRevision: String(appLocalized: "PDF Revision")
        }
    }
}

#if os(iOS)
private struct ReaderBackupExporter: UIViewControllerRepresentable {
    let package: ReaderBackupPackage
    let onFinish: (Bool) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(onFinish: onFinish) }

    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        let picker = UIDocumentPickerViewController(forExporting: [package.url], asCopy: true)
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ controller: UIDocumentPickerViewController, context: Context) {}

    final class Coordinator: NSObject, UIDocumentPickerDelegate {
        let onFinish: (Bool) -> Void

        init(onFinish: @escaping (Bool) -> Void) { self.onFinish = onFinish }

        func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
            onFinish(!urls.isEmpty)
        }

        func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) { onFinish(false) }
    }
}
#endif
