#if os(iOS)
import Foundation
import PDFCore
import SwiftUI
import UIKit
import UniformTypeIdentifiers

struct MyFilesBatchBar: View {
    let count: Int
    let canMerge: Bool
    let busy: Bool
    let transfer: (Bool) -> Void
    let duplicate: () -> Void
    let merge: () -> Void
    let delete: () -> Void
    let share: () -> Void

    var body: some View {
        ViewThatFits(in: .horizontal) {
            actions.labelStyle(.titleAndIcon).fixedSize(horizontal: true, vertical: false)
            actions.labelStyle(.iconOnly)
        }
        .buttonStyle(.borderless)
        .padding(.horizontal)
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity)
        .background(.bar)
        .disabled(busy || count == 0)
    }

    private var actions: some View {
        HStack(spacing: 18) {
            Button("Move to", systemImage: "folder") { transfer(false) }
            Button("Copy", systemImage: "doc.on.doc") { transfer(true) }
            Button("Duplicate", systemImage: "plus.square.on.square", action: duplicate)
            Button("Merge PDFs", systemImage: "rectangle.on.rectangle.angled", action: merge)
                .disabled(!canMerge)
            Button("Delete", systemImage: "trash", role: .destructive, action: delete)
            Button("Share", systemImage: "square.and.arrow.up", action: share)
        }
    }
}

struct MyFilesSelectionControls: ToolbarContent {
    let count: Int
    let total: Int
    let selecting: Bool
    let busy: Bool
    let selectAll: () -> Void
    let toggle: () -> Void

    var body: some ToolbarContent {
        ToolbarItemGroup(placement: .primaryAction) {
            if selecting {
                Button(count == total ? "Deselect All" : "Select All", action: selectAll)
                    .disabled(busy || total == 0)
            }
            Button(selecting ? "Done" : "Select", action: toggle)
                .disabled(busy || (!selecting && total == 0))
                .accessibilityIdentifier("MyFilesSelection")
        }
    }
}

struct MyFilesShare: Identifiable, Sendable {
    let folder: URL
    let files: [URL]
    var id: URL { folder }

    func cleanUp() { try? FileManager.default.removeItem(at: folder) }
}

struct MyFilesFolderPicker: View {
    let parent: String
    let title: String
    let folders: [MyFilesEntry]
    let source: String
    let copy: Bool
    let allowsExternal: Bool
    let finish: (String?) -> Void

    var body: some View {
        List {
            ForEach(folders.filter { $0.parent == parent }.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }) { entry in
                NavigationLink {
                    MyFilesFolderPicker(parent: entry.id, title: entry.name, folders: folders, source: source,
                                        copy: copy, allowsExternal: allowsExternal, finish: finish)
                } label: {
                    Label(entry.name, systemImage: "folder")
                }
            }
            if allowsExternal && parent == MyFilesStore.rootID {
                Button("Other Folder…", systemImage: "folder.badge.gearshape") { finish(nil) }
            }
        }
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button(copy ? "Copy Here" : "Move Here") { finish(parent) }
                    .disabled(!copy && parent == source)
            }
        }
    }
}

struct MyFilesDiskEntry: Identifiable, Sendable {
    let id: URL
    let isFolder: Bool
    let stamp: ReaderLibrary.FileStamp?
    let modified: Date?
    let size: Int?
    let downloaded: Bool

    var filename: String { id.lastPathComponent }
    var isPDF: Bool { !isFolder && id.pathExtension.lowercased() == "pdf" }
}

struct MyFilesShareSheet: UIViewControllerRepresentable {
    let share: MyFilesShare
    let completed: @MainActor () -> Void

    func makeUIViewController(context: Context) -> UIActivityViewController {
        let controller = UIActivityViewController(activityItems: share.files, applicationActivities: nil)
        controller.completionWithItemsHandler = { _, _, _, _ in
            share.cleanUp()
            Task { @MainActor in completed() }
        }
        return controller
    }

    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}

enum MyFilesDiskOperations {
    static func scratch() throws -> URL {
        let folder = URL.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        return folder
    }

    static func coordinate<T>(_ url: URL, writing: Bool, _ operation: (URL) throws -> T) throws -> T {
        var error: NSError?
        var value: Result<T, Error>?
        let coordinator = NSFileCoordinator()
        if writing {
            coordinator.coordinate(writingItemAt: url, options: .forMerging, error: &error) { target in
                value = Result { try operation(target) }
            }
        } else {
            coordinator.coordinate(readingItemAt: url, options: .withoutChanges, error: &error) { source in
                value = Result { try operation(source) }
            }
        }
        if let error { throw error }
        guard let value else { throw CocoaError(.fileReadUnknown) }
        return try value.get()
    }

    static func materialize(_ urls: [URL], in folder: URL) throws -> [URL] {
        try urls.map { url in
            if try url.resourceValues(forKeys: [.ubiquitousItemDownloadingStatusKey]).ubiquitousItemDownloadingStatus == .notDownloaded {
                try FileManager.default.startDownloadingUbiquitousItem(at: url)
                throw ReaderFailure.cloudFileNotReady
            }
            return try coordinate(url, writing: false) { source in
                try ReaderBookFolder.validateFile(source)
                let target = folder.appending(path: url.lastPathComponent)
                try FileManager.default.copyItem(at: source, to: target)
                return target
            }
        }
    }

    static func publish(_ files: [URL], to destination: URL) throws {
        let access = ReaderImportSource(destination)
        defer { withExtendedLifetime(access) {} }
        try coordinate(access.url, writing: true) { target in
            let manager = FileManager.default
            var names = try manager.contentsOfDirectory(atPath: target.path)
            var created: [URL] = []
            var staging: URL?
            do {
                for source in files {
                    let isFolder = try source.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true
                    let name = MyFilesStore.availableName(source.lastPathComponent, isFolder: isFolder, taken: names)
                    let file = target.appending(path: name)
                    let stage = target.appending(path: ".\(UUID().uuidString).synomancer-copy")
                    staging = stage
                    try manager.copyItem(at: source, to: stage)
                    try manager.moveItem(at: stage, to: file)
                    created.append(file)
                    names.append(name)
                }
            } catch {
                if let staging { try? manager.removeItem(at: staging) }
                for file in created { try? manager.removeItem(at: file) }
                throw error
            }
        }
    }

    static func merge(_ files: [URL], in scratch: URL) throws -> URL {
        let inputs = try files.map { url in
            (title: url.deletingPathExtension().lastPathComponent, data: try Data(contentsOf: url, options: .mappedIfSafe))
        }
        let merged = try PDFEditingDocument.merging(inputs)
        let name = String(localized: "Merged PDF") + ".pdf"
        let target = scratch.appending(path: MyFilesStore.availableName(name, isFolder: false,
                                                                       taken: files.map(\.lastPathComponent)))
        try merged.write(to: target, options: .atomic)
        return target
    }

    static func move(_ entry: MyFilesDiskEntry, to destination: URL) throws {
        let source = entry.id
        guard source.deletingLastPathComponent().resolvingSymlinksInPath().standardizedFileURL !=
                destination.resolvingSymlinksInPath().standardizedFileURL else { return }
        let coordinator = NSFileCoordinator()
        var error: NSError?
        var result: Result<Void, Error>?
        coordinator.coordinate(writingItemAt: source, options: .forMoving,
                               writingItemAt: destination, options: .forMerging, error: &error) { file, folder in
            result = Result {
                try check(entry, at: file)
                let manager = FileManager.default
                let name = MyFilesStore.availableName(entry.filename, isFolder: false,
                                                      taken: try manager.contentsOfDirectory(atPath: folder.path))
                let target = folder.appending(path: name)
                coordinator.item(at: file, willMoveTo: target)
                try manager.moveItem(at: file, to: target)
                coordinator.item(at: file, didMoveTo: target)
            }
        }
        if let error { throw error }
        guard let result else { throw CocoaError(.fileWriteUnknown) }
        try result.get()
    }

    static func trash(_ entry: MyFilesDiskEntry) throws {
        let manager = FileManager.default
        try check(entry, at: entry.id)
        do { try manager.trashItem(at: entry.id, resultingItemURL: nil) }
        catch let error as CocoaError where error.code == .fileNoSuchFile || error.code == .fileReadNoSuchFile {
            try check(entry, at: entry.id)
            _ = try manager.url(for: .trashDirectory, in: .userDomainMask, appropriateFor: entry.id, create: true)
            try check(entry, at: entry.id)
            try manager.trashItem(at: entry.id, resultingItemURL: nil)
        }
    }

    private static func check(_ entry: MyFilesDiskEntry, at url: URL) throws {
        guard let expected = entry.stamp, try ReaderLibrary.FileStamp(url) == expected else {
            throw ReaderBookFolder.Failure.fileChanged
        }
    }
}
#endif
