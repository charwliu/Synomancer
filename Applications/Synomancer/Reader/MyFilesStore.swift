#if os(iOS)
import CryptoKit
import Darwin
import FileProvider
import Foundation
import Synchronization
import UniformTypeIdentifiers

struct MyFilesEntry: Codable, Identifiable, Sendable {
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

// The app and its Files extension use the same directory for book intake.
enum MyFilesBookInbox {
    static let id = "reader-inbox:"
    private static let localWorkspace = Mutex<String?>(nil)
    private static let keys: Set<URLResourceKey> = [.isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey,
                                                   .contentModificationDateKey, .fileSizeKey]

    static func configure(for workspace: URL) {
        let path = workspace.resolvingSymlinksInPath().standardizedFileURL.path
        localWorkspace.withLock { $0 = path }
    }

    static func usesProvider(for workspace: URL) -> Bool {
        let path = workspace.resolvingSymlinksInPath().standardizedFileURL.path
        return localWorkspace.withLock { $0 == path }
    }

    static func directory() throws -> URL {
        guard let group = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: MyFilesStore.group) else {
            throw CocoaError(.fileReadNoPermission)
        }
        return group.appending(path: "Book Inbox", directoryHint: .isDirectory)
    }

    static func contains(_ item: String) -> Bool { item.hasPrefix(id) }

    static func root(in state: MyFilesStore.State) -> MyFilesEntry {
        let names = state.entries.values.filter { $0.parent == MyFilesStore.rootID }.map(\.name)
        let name = MyFilesStore.availableName("Inbox", isFolder: true, taken: names)
        return .init(id: id, parent: MyFilesStore.rootID, name: name, isFolder: true, modified: Date(timeIntervalSince1970: 0),
                     blob: nil, size: 0, revision: 1, creationRequest: nil)
    }

    private static func valid(_ name: String) -> Bool {
        !name.isEmpty && !name.hasPrefix(".") && !name.contains("/") && !name.utf8.contains(0) && name.utf8.count <= 255
    }

    private static func url(for item: String) throws -> URL {
        guard contains(item) else { throw NSFileProviderError(.noSuchItem) }
        var url = try directory()
        if item == id { return url }
        for component in item.dropFirst(id.count).split(separator: "/", omittingEmptySubsequences: false) {
            let name = String(component)
            guard valid(name) else { throw NSFileProviderError(.noSuchItem) }
            url = url.appending(path: name)
            guard try url.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink != true else {
                throw NSFileProviderError(.noSuchItem)
            }
        }
        return url
    }

    private static func entry(_ url: URL, item: String, parent: String) throws -> MyFilesEntry? {
        let info = try url.resourceValues(forKeys: keys)
        guard info.isSymbolicLink != true, info.isDirectory == true || info.isRegularFile == true else { return nil }
        let modified = info.contentModificationDate ?? .distantPast
        let size = info.fileSize ?? 0
        // A file recreated at the same name should produce a different version.
        var stamp = stat()
        guard lstat(url.path, &stamp) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        let version = SHA256.hash(data: Data("\(stamp.st_ino):\(stamp.st_ctimespec.tv_sec):\(stamp.st_ctimespec.tv_nsec):\(size)".utf8))
        let revision = version.prefix(7).reduce(0) { ($0 << 8) | Int($1) }
        return .init(id: item, parent: parent, name: url.lastPathComponent, isFolder: info.isDirectory == true,
                     modified: modified, blob: nil, size: size, revision: revision, creationRequest: nil)
    }

    static func item(_ item: String, state: MyFilesStore.State) throws -> MyFilesEntry {
        if item == id { return root(in: state) }
        let relative = String(item.dropFirst(id.count))
        let parent = (relative as NSString).deletingLastPathComponent
        guard let entry = try entry(url(for: item), item: item, parent: id + parent) else {
            throw NSFileProviderError(.noSuchItem)
        }
        return entry
    }

    static func children(of parent: String) throws -> [MyFilesEntry] {
        let folder = try url(for: parent)
        let manager = FileManager.default
        if parent == id, !manager.fileExists(atPath: folder.path) { return [] }
        let prefix = parent == id ? id : parent + "/"
        return try manager.contentsOfDirectory(at: folder, includingPropertiesForKeys: Array(keys), options: [.skipsHiddenFiles])
            .compactMap { file in
                do { return try entry(file, item: prefix + file.lastPathComponent, parent: parent) }
                catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile { return nil }
                catch let error as POSIXError where error.code == .ENOENT { return nil }
            }
    }

    static func descendants() throws -> [MyFilesEntry] {
        var directories = [id]
        var result = [MyFilesEntry]()
        while let folder = directories.popLast() {
            let items = try children(of: folder)
            result.append(contentsOf: items)
            directories.append(contentsOf: items.filter(\.isFolder).map(\.id))
        }
        return result
    }

    static func copyContents(_ identifier: String, to destination: URL) throws -> MyFilesEntry {
        guard identifier != id else { throw NSFileProviderError(.noSuchItem) }
        let source = try url(for: identifier)
        let parent = (String(identifier.dropFirst(id.count)) as NSString).deletingLastPathComponent
        var coordinationError: NSError?
        var result: Result<MyFilesEntry, Error>?
        NSFileCoordinator().coordinate(readingItemAt: source, options: .withoutChanges, error: &coordinationError) { file in
            result = Result {
                guard let entry = try entry(file, item: identifier, parent: id + parent), !entry.isFolder else {
                    throw NSFileProviderError(.noSuchItem)
                }
                try FileManager.default.copyItem(at: file, to: destination)
                return entry
            }
        }
        if let coordinationError { throw coordinationError }
        guard let result else { throw CocoaError(.fileReadUnknown) }
        return try result.get()
    }

    static func create(parent: String, name: String, isFolder: Bool, contents: URL?, mayAlreadyExist: Bool) throws -> MyFilesEntry {
        guard valid(name) else { throw CocoaError(.fileWriteInvalidFileName) }
        let folder = try url(for: parent)
        let identifier = (parent == id ? id : parent + "/") + name
        var error: NSError?
        var result: Result<MyFilesEntry, Error>?
        NSFileCoordinator().coordinate(writingItemAt: folder, options: .forMerging, error: &error) { folder in
            result = Result {
                let manager = FileManager.default
                let target = folder.appending(path: name, directoryHint: isFolder ? .isDirectory : .notDirectory)
                if let existing = try? entry(target, item: identifier, parent: parent) {
                    if mayAlreadyExist && isFolder == existing.isFolder {
                        if isFolder { return existing }
                        if let contents, manager.contentsEqual(atPath: target.path, andPath: contents.path) { return existing }
                    }
                    throw MyFilesStore.Conflict.name(existing)
                }
                if isFolder {
                    try manager.createDirectory(at: target, withIntermediateDirectories: false)
                } else {
                    guard let contents else { throw CocoaError(.fileReadNoSuchFile) }
                    let staging = folder.appending(path: ".inbox-\(UUID().uuidString)")
                    defer { try? manager.removeItem(at: staging) }
                    try manager.copyItem(at: contents, to: staging)
                    let values = try staging.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
                    guard values.isRegularFile == true, values.isSymbolicLink != true else { throw CocoaError(.fileReadUnsupportedScheme) }
                    try manager.moveItem(at: staging, to: target)
                }
                guard let item = try entry(target, item: identifier, parent: parent) else { throw CocoaError(.fileReadUnknown) }
                return item
            }
        }
        if let error { throw error }
        guard let result else { throw CocoaError(.fileWriteUnknown) }
        return try result.get()
    }

    static func version(of items: [MyFilesEntry]) -> String {
        var hash = SHA256()
        for entry in items.sorted(by: { $0.id < $1.id }) {
            hash.update(data: Data("\(entry.id)\u{0}\(entry.revision)\u{0}".utf8))
        }
        return Data(hash.finalize()).base64EncodedString()
    }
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
             creationRequest: String? = nil, keepBoth: Bool = false) throws -> MyFilesEntry {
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
            let name = keepBoth ? Self.availableName(name, isFolder: folder, taken: state.entries.values.compactMap {
                $0.parent == parent && $0.id != id ? $0.name : nil
            }) : name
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

    static func availableName(_ name: String, isFolder: Bool, taken: [String]) -> String {
        let names = Set(taken.map { $0.precomposedStringWithCanonicalMapping.lowercased() })
        guard names.contains(name.precomposedStringWithCanonicalMapping.lowercased()) else { return name }
        let ext = isFolder ? "" : (name as NSString).pathExtension
        let stem = ext.isEmpty ? name : (name as NSString).deletingPathExtension
        var number = 2
        while true {
            let suffix = " (\(number))" + (ext.isEmpty ? "" : "." + ext)
            var base = stem
            while !base.isEmpty && base.utf8.count + suffix.utf8.count > 255 { base.removeLast() }
            let candidate = suffix.utf8.count <= 255 ? base + suffix : "\(number) " + String(stem.prefix(40))
            if !names.contains(candidate.precomposedStringWithCanonicalMapping.lowercased()) { return candidate }
            number += 1
        }
    }

    private func current(_ selected: [MyFilesEntry], in state: State) throws -> [MyFilesEntry] {
        try selected.map { selection in
            let item = try state.entry(selection.id)
            guard item.revision == selection.revision else { throw Conflict.revision(item) }
            return item
        }
    }

    func transfer(_ selected: [MyFilesEntry], to parent: String, copy: Bool) throws {
        try withState { original in
            let items = try current(selected, in: original)
            let ids = Set(items.map(\.id))
            var ancestor = parent
            while ancestor != Self.rootID {
                let folder = try original.entry(ancestor)
                guard folder.isFolder, !ids.contains(folder.id) else { throw CocoaError(.fileWriteInvalidFileName) }
                ancestor = folder.parent
            }
            var state = original
            var taken = original.entries.values.filter { $0.parent == parent }.map(\.name)
            var staged: [URL] = []
            let children = Dictionary(grouping: original.entries.values, by: \.parent)
            do {
                for item in items where copy || item.parent != parent {
                    let name = Self.availableName(item.name, isFolder: item.isFolder, taken: taken)
                    taken.append(name)
                    var pending = [(item, parent, name)]
                    while let (source, destination, name) = pending.popLast() {
                        var blob = source.blob
                        if copy, let originalBlob = blob {
                            let key = UUID().uuidString
                            let file = directory.appending(path: key)
                            staged.append(file)
                            try FileManager.default.copyItem(at: directory.appending(path: originalBlob), to: file)
                            blob = key
                        }
                        state.revision += 1
                        let entry = MyFilesEntry(id: copy ? UUID().uuidString : source.id, parent: destination, name: name,
                                                 isFolder: source.isFolder, modified: source.modified, blob: blob,
                                                 size: source.size, revision: state.revision,
                                                 creationRequest: copy ? nil : source.creationRequest)
                        state.entries[entry.id] = entry
                        if copy, let nested = children[source.id] {
                            pending.append(contentsOf: nested.map { ($0, entry.id, $0.name) })
                        }
                    }
                }
                try save(state)
            } catch {
                for file in staged { try? FileManager.default.removeItem(at: file) }
                throw error
            }
        }
    }

    // The caller owns a new scratch directory. Export the whole selection from one index revision.
    func materialize(_ selected: [MyFilesEntry], in destination: URL) throws -> [URL] {
        try withState { state in
            let roots = try current(selected, in: state)
            let children = Dictionary(grouping: state.entries.values, by: \.parent)
            let manager = FileManager.default
            let outputs = roots.map { destination.appending(path: $0.name) }
            var pending = Array(zip(roots, outputs))
            while let (item, url) = pending.popLast() {
                if item.isFolder {
                    try manager.createDirectory(at: url, withIntermediateDirectories: false)
                    pending.append(contentsOf: (children[item.id] ?? []).map { ($0, url.appending(path: $0.name)) })
                } else if let blob = item.blob {
                    try manager.copyItem(at: directory.appending(path: blob), to: url)
                } else {
                    throw NSFileProviderError(.noSuchItem)
                }
            }
            return outputs
        }
    }

    func delete(_ id: String, expectedRevision: Int? = nil) throws {
        try delete { state in
            guard let entry = state.entries[id] else { return [] }
            if let expectedRevision, entry.revision != expectedRevision {
                throw Conflict.revision(entry)
            }
            return [entry]
        }
    }

    func delete(_ selected: [MyFilesEntry]) throws {
        try delete { try current(selected, in: $0) }
    }

    private func delete(_ selection: (State) throws -> [MyFilesEntry]) throws {
        try withState { original in
            var state = original
            var removed = try selection(state)
            guard !removed.isEmpty else { return }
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
