#if os(iOS)
import Darwin
import FileProvider
import Foundation
import UniformTypeIdentifiers

struct MyFilesEntry: Codable, Identifiable {
    let id: String
    var parent: String
    var name: String
    let isFolder: Bool
    var modified: Date
    var blob: String?
    var size: Int
    var revision: Int
    var creationRequest: String?
}

struct MyFilesStore {
    static let group = "group.com.synomancer.notebook.myfiles"
    static let domainID = NSFileProviderDomainIdentifier("my-files")
    static let rootID = NSFileProviderItemIdentifier.rootContainer.rawValue

    enum Conflict: LocalizedError {
        case name(MyFilesEntry)
        case revision(MyFilesEntry)

        var errorDescription: String? {
            switch self {
            case .name: String(localized: "A file or folder with that name already exists.")
            case .revision: String(localized: "This file has changed. Try again.")
            }
        }
    }

    struct State: Codable {
        var entries: [String: MyFilesEntry] = [:]
        var deleted: [String: Int] = [:]
        var revision = 0

        func entry(_ id: String) throws -> MyFilesEntry {
            guard let entry = entries[id] else { throw NSFileProviderError(.noSuchItem) }
            return entry
        }
    }

    static var domain: NSFileProviderDomain {
        NSFileProviderDomain(identifier: domainID, displayName: "Synomancer")
    }

    private let directory: URL

    init() throws {
        guard let groupURL = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: Self.group) else {
            throw CocoaError(.fileReadNoPermission)
        }
        directory = groupURL.appending(path: "My Files", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    private var index: URL { directory.appending(path: "index.json") }

    private func withState<T>(_ action: (State) throws -> T) throws -> T {
        let fd = open(directory.appending(path: "index.lock").path, O_CREAT | O_RDWR, 0o600)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        defer { close(fd) }
        guard flock(fd, LOCK_EX) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        let state: State
        do {
            state = try JSONDecoder().decode(State.self, from: Data(contentsOf: index))
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            state = State()
        }
        return try action(state)
    }

    func snapshot() throws -> State { try withState { $0 } }

    private func save(_ state: State) throws {
        try JSONEncoder().encode(state).write(to: index, options: .atomic)
    }

    func copyContents(_ id: String, to destination: URL) throws -> MyFilesEntry {
        try withState { state in
            let entry = try state.entry(id)
            guard let blob = entry.blob else { throw NSFileProviderError(.noSuchItem) }
            try FileManager.default.copyItem(at: directory.appending(path: blob), to: destination)
            return entry
        }
    }

    func put(id: String? = nil, parent: String, name: String, folder: Bool,
             contents: URL?, expectedRevision: Int? = nil, reuseFolder: Bool = false,
             creationRequest: String? = nil) throws -> MyFilesEntry {
        try withState { original in
            var state = original
            if let creationRequest,
               let replay = state.entries.values.first(where: { $0.creationRequest == creationRequest }) {
                return replay
            }
            let previous = try id.map { try state.entry($0) }
            if let expectedRevision, let previous, previous.revision != expectedRevision {
                throw Conflict.revision(previous)
            }
            if parent != Self.rootID, try !state.entry(parent).isFolder {
                throw NSFileProviderError(.noSuchItem)
            }
            var ancestor = parent
            while ancestor != Self.rootID {
                guard ancestor != id else { throw CocoaError(.fileWriteInvalidFileName) }
                ancestor = try state.entry(ancestor).parent
            }
            guard !name.isEmpty, name != ".", name != "..",
                  !name.contains("/"), !name.utf8.contains(0), name.utf8.count <= 255 else {
                throw CocoaError(.fileWriteInvalidFileName)
            }
            if let collision = state.entries.values.first(where: {
                $0.id != id && $0.parent == parent && $0.name.caseInsensitiveCompare(name) == .orderedSame
            }) {
                if reuseFolder && folder && collision.isFolder { return collision }
                throw Conflict.name(collision)
            }

            var blob = previous?.blob
            var size = previous?.size ?? 0
            var staged: URL?
            if !folder, let contents {
                let values = try contents.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
                guard values.isRegularFile == true, values.isSymbolicLink != true else {
                    throw CocoaError(.fileReadUnsupportedScheme)
                }
                size = values.fileSize ?? 0
                let key = UUID().uuidString
                blob = key
                staged = directory.appending(path: key)
            }
            guard folder || blob != nil else { throw CocoaError(.fileReadNoSuchFile) }

            state.revision += 1
            let entry = MyFilesEntry(id: id ?? UUID().uuidString, parent: parent, name: name,
                                     isFolder: folder, modified: Date(), blob: blob, size: size,
                                     revision: state.revision, creationRequest: previous?.creationRequest ?? creationRequest)
            state.entries[entry.id] = entry
            do {
                if let staged, let contents { try FileManager.default.copyItem(at: contents, to: staged) }
                try save(state)
            } catch {
                if let staged { try? FileManager.default.removeItem(at: staged) }
                throw error
            }
            if let old = previous?.blob, old != blob {
                try? FileManager.default.removeItem(at: directory.appending(path: old))
            }
            return entry
        }
    }

    func delete(_ id: String, expectedRevision: Int? = nil) throws {
        try withState { original in
            var state = original
            guard let entry = state.entries[id] else { return }
            if let expectedRevision, entry.revision != expectedRevision {
                throw Conflict.revision(entry)
            }
            var removed = [entry]
            var cursor = 0
            let children = Dictionary(grouping: state.entries.values, by: \.parent)
            while cursor < removed.count {
                removed.append(contentsOf: children[removed[cursor].id] ?? [])
                cursor += 1
            }
            state.revision += 1
            for item in removed {
                state.entries.removeValue(forKey: item.id)
                state.deleted[item.id] = state.revision
            }
            try save(state)
            for blob in removed.compactMap(\.blob) {
                try? FileManager.default.removeItem(at: directory.appending(path: blob))
            }
        }
    }
}
#endif
