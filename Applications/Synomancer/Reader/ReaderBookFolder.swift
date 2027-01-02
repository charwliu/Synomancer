import Foundation
import Darwin

enum ReaderBookFolder {
    // Reserved local reference. Resolve against this installation's work directory.
    static let home = "4D9E3245-03CE-4C2B-8BC1-B842F138609C"
    static let localInbox = "A8D64627-892B-4044-96F2-9133C7FD123F"
    static let homeBooks = "Books"
    // Providers may omit or coalesce notifications. A change is only a prompt to revalidate.
    static let changed = Notification.Name("ReaderAuthorizedBookFolderChanged")

    static func isInboxLocation(_ location: String) -> Bool {
        location.isEmpty || location == localInbox
    }

    final class Presenter: NSObject, NSFilePresenter, @unchecked Sendable {
        let presentedItemURL: URL?
        let presentedItemOperationQueue: OperationQueue
        private let signal: @Sendable () -> Void

        init(_ url: URL, signal: @escaping @Sendable () -> Void) {
            presentedItemURL = url
            presentedItemOperationQueue = OperationQueue()
            presentedItemOperationQueue.maxConcurrentOperationCount = 1
            self.signal = signal
        }

        func presentedItemDidChange() { signal() }
        func presentedItemDidMove(to newURL: URL) { signal() }
        func presentedSubitemDidAppear(at url: URL) { signal() }
        func presentedSubitemDidChange(at url: URL) { signal() }
        func presentedSubitem(at oldURL: URL, didMoveTo newURL: URL) { signal() }
        func accommodatePresentedSubitemDeletion(at url: URL, completionHandler: @escaping @Sendable (Error?) -> Void) {
            signal()
            completionHandler(nil)
        }
        func accommodatePresentedItemDeletion(completionHandler: @escaping @Sendable (Error?) -> Void) {
            signal()
            completionHandler(nil)
        }
    }

    // Only a path relative to the user's iCloud Drive is portable. Picker grants stay local.
    static func drivePath(_ url: URL) -> String? {
        let parts = url.standardizedFileURL.pathComponents
        guard url.isFileURL, let index = parts.firstIndex(of: "com~apple~CloudDocs"),
              parts[..<index].suffix(2) == ["Library", "Mobile Documents"] else { return nil }
        return parts.dropFirst(index + 1).joined(separator: "/").precomposedStringWithCanonicalMapping
    }

    // Each installation owns one file so a device without grants never clears another's sources.
    static func sharedSources(in directory: URL, device: UUID, local: Set<String>) throws -> [String] {
        let manager = FileManager.default
        try manager.createDirectory(at: directory, withIntermediateDirectories: true)
        let own = directory.appendingPathComponent(device.uuidString + ".json")
        let data = try JSONEncoder().encode(local.sorted())
        if (try? Data(contentsOf: own)) != data {
            try data.write(to: own, options: .atomic)
        }
        var pending = Set<String>()
        for file in try manager.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) {
            guard file != own, file.pathExtension == "json",
                  UUID(uuidString: file.deletingPathExtension().lastPathComponent) != nil else { continue }
            if let values = try? file.resourceValues(forKeys: [.ubiquitousItemDownloadingStatusKey, .fileSizeKey]) {
                if values.ubiquitousItemDownloadingStatus == .notDownloaded {
                    try? manager.startDownloadingUbiquitousItem(at: file)
                    continue
                }
                if (values.fileSize ?? 0) > 1_048_576 { continue }
            }
            guard let bytes = try? Data(contentsOf: file),
                  let paths = try? JSONDecoder().decode([String].self, from: bytes) else { continue }
            for path in paths where !path.hasPrefix("/") && !path.split(separator: "/").contains("..") {
                pending.insert(path)
            }
        }
        return pending.subtracting(local).sorted()
    }

    struct Location: Identifiable, Equatable, Sendable {
        let id: String
        let name: String
        let bookmark: Data
        var url: URL?
        var writable = true
        var isExternalSource = false
        var siblingInbox: URL?
        var isICloudDriveBooks: Bool {
            isExternalSource && url.flatMap(ReaderBookFolder.drivePath) == ReaderBookFolder.homeBooks
        }
        var displayName: String {
            if ReaderBookFolder.isInboxLocation(id) { return String(appLocalized: "Inbox") }
            if isICloudDriveBooks { return String(appLocalized: "Books in iCloud") }
            guard isExternalSource else { return name }
            // A second source with the same name gets a numeric suffix at import.
            if let raw = url?.lastPathComponent, raw.hasSuffix(".localized"), name.hasPrefix(raw + " "),
               Int(name.dropFirst(raw.count + 1)) != nil {
                return raw.userVisibleFolderName(at: url) + name.dropFirst(raw.count)
            }
            return name.userVisibleFolderName(at: url)
        }
        var destination: URL? {
            if ReaderBookFolder.isInboxLocation(id) { return siblingInbox ?? url?.appending(path: "Inbox") }
            if id == ReaderBookFolder.home { return url?.appending(path: ReaderBookFolder.homeBooks) }
            return url
        }
    }

    // Legacy keys are relative paths. A leading slash reserves a namespace per
    // category authorization. Decode before passing a path to the filesystem.
    struct Reference: Sendable {
        let location: String
        let path: String
        var key: String { location.isEmpty ? path : "/\(location)/\(path)" }

        init(_ location: String, _ path: String) {
            self.location = location
            self.path = path
        }

        init(key: String) throws {
            guard key.hasPrefix("/") else { self.init("", key); return }
            let parts = key.dropFirst().split(separator: "/", maxSplits: 1, omittingEmptySubsequences: false)
            guard parts.count == 2, let id = UUID(uuidString: String(parts[0])) else { throw Failure.fileUnavailable }
            self.init(id.uuidString, String(parts[1]))
        }
    }

    struct Plan: Identifiable, Sendable {
        static let localOnly = "local-only"

        struct Item: Identifiable, Sendable {
            let id = UUID()
            let source: ReaderImportSource
            let inPlace: Location?
            let version: Version?
            var inboxEntry: Entry?
            var existing: Entry?
            var registeredURL: URL?
            var defaultCategory = ""

            struct Version: Equatable, Sendable {
                let size: Int?
                let modified: Date?

                init?(_ url: URL) {
                    // A URL retained by the sheet can cache resource values across edits.
                    guard let values = try? FileManager.default.attributesOfItem(atPath: url.path) else { return nil }
                    size = (values[.size] as? NSNumber)?.intValue
                    modified = values[.modificationDate] as? Date
                }
            }
        }
        let id = UUID()
        let partition: UUID
        let locations: [Location]
        let items: [Item]
    }

    struct Availability: Sendable {
        enum State: String, Sendable {
            case verified = "已核验"
            case missing = "找不到文件"
            case pending = "文件尚未同步"
            case download = "待下载"
            case offline = "暂时离线"
            case permission = "重新授权"
            case changed = "文件内容已变更"
            case ambiguous = "有多个匹配文件，请手动定位"

            var displayName: String {
                switch self {
                case .verified: String(appLocalized: "已核验")
                case .missing: String(appLocalized: "找不到文件")
                case .pending: String(appLocalized: "文件尚未同步")
                case .download: String(appLocalized: "待下载")
                case .offline: String(appLocalized: "暂时离线")
                case .permission: String(appLocalized: "重新授权")
                case .changed: String(appLocalized: "文件内容已变更")
                case .ambiguous: String(appLocalized: "有多个匹配文件，请手动定位")
                }
            }
        }

        struct File: Sendable {
            let state: State
            let url: URL?
            let cloudAsset: Bool
            var bindingKey: String?
        }

        let partition: UUID
        let book: ReaderBook
        let original: File
        let revision: File?
        let locations: [Location]
        var originalFilename: String? {
            if let key = original.bindingKey, let ref = try? Reference(key: key) {
                return ref.path.split(separator: "/").last.map(String.init)
            }
            return book.pdfImportName
        }

        var ready: Bool { original.state == .verified && (revision == nil || revision?.state == .verified) }
    }

    // Only this account's private receipts can authorize cleanup, never a filename alone.
    struct Publication: Codable {
        let folder: String
        let prefix: String
        let name: String
        let identity: FileIdentity
        let fingerprint: String
        let bytes: Int64

        func save(in directory: URL) throws -> URL {
            guard name.wholeMatch(of: #/\.import-[0-9A-F-]{36}-[0-9A-F-]{36}/#) != nil,
                  ["", "Inbox/", ReaderBookFolder.revisionFolder + "/"].contains(prefix) else { throw Failure.fileChanged }
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let url = directory.appending(path: UUID().uuidString + ".json")
            try JSONEncoder().encode(self).write(to: url, options: .atomic)
            return url
        }

        func recover(in root: URL, siblingInbox: URL? = nil, verify: (FileHandle) throws -> (String, Int64)) throws -> Bool {
            guard folder == root.standardizedFileURL.path,
                  name.wholeMatch(of: #/\.import-[0-9A-F-]{36}-[0-9A-F-]{36}/#) != nil,
                  ["", "Inbox/", ReaderBookFolder.revisionFolder + "/"].contains(prefix) else { return false }
            // Recovery must never create a missing provider directory.
            let inbox = prefix == "Inbox/" ? siblingInbox : nil
            let parent = open((inbox ?? root).path, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
            guard parent >= 0 else { return false }
            defer { close(parent) }
            let directory = prefix.isEmpty || inbox != nil ? dup(parent) :
                openat(parent, String(prefix.dropLast()), O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
            guard directory >= 0 else { return false }
            defer { close(directory) }
            let fd = openat(directory, name, O_RDONLY | O_NONBLOCK | O_CLOEXEC | O_NOFOLLOW)
            guard fd >= 0 else { return errno == ENOENT }
            let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            defer { try? handle.close() }
            var info = stat()
            guard flock(fd, LOCK_EX | LOCK_NB) == 0, fstat(fd, &info) == 0,
                  info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1,
                  info.st_dev == identity.device, info.st_ino == identity.inode,
                  info.st_birthtimespec.tv_sec == identity.created, info.st_birthtimespec.tv_nsec == identity.nanos,
                  info.st_flags & UInt32(SF_DATALESS) == 0 else { return false }
            if info.st_size != 0 {
                guard info.st_size == bytes, try verify(handle) == (fingerprint, bytes) else { return false }
            }
            var current = stat()
            guard fstatat(directory, name, &current, AT_SYMLINK_NOFOLLOW) == 0,
                  current.st_nlink == 1, current.st_dev == info.st_dev, current.st_ino == info.st_ino,
                  current.st_size == info.st_size, current.st_mtimespec.tv_sec == info.st_mtimespec.tv_sec,
                  current.st_mtimespec.tv_nsec == info.st_mtimespec.tv_nsec else { return false }
            return unlinkat(directory, name, 0) == 0
        }
    }

    struct Migration: Codable, Equatable, Sendable {
        let operation: UUID
        let category: String
        let filename: String
        var revisions: [String: String] = [:]
        var completed = false
    }

    struct LegacyBook: Identifiable, Sendable {
        let partition: UUID
        let book: ReaderBook
        let original: URL
        let revisions: [String: ReaderFileIdentity]
        let cloudFiles: Set<String>
        let revisionPaths: [String: URL]
        var missing: Int { cloudFiles.count }
        let issue: String?
        let previous: Migration?
        var id: String { book.generation.key }
    }

    struct Move: Codable, Equatable, Sendable {
        let operation: UUID
        let scope: ReaderBookGeneration
        let source: String
        let identity: FileIdentity
        let category: String
        let target: String
        var sourceGrant: Data?
        var targetGrant: Data?
    }

    struct FileIdentity: Codable, Hashable, Sendable {
        let device: Int32
        let inode: UInt64
        let created: Int
        let nanos: Int
        let modified: Int
        let modifiedNanos: Int
        let bytes: Int64

        init(_ url: URL) throws {
            var info = stat()
            guard lstat(url.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { throw Failure.fileUnavailable }
            self.init(info: info)
        }

        init(info: stat) {
            device = info.st_dev
            inode = info.st_ino
            created = info.st_birthtimespec.tv_sec
            nanos = info.st_birthtimespec.tv_nsec
            modified = info.st_mtimespec.tv_sec
            modifiedNanos = info.st_mtimespec.tv_nsec
            bytes = info.st_size
        }
    }

    struct Entry: Identifiable, Hashable, Sendable {
        let relativePath: String
        let format: ReaderFormat
        var bookmark: Data?
        var location = ""
        var registered = false
        var requiresDownload = false
        var fingerprint: String?
        var identity: FileIdentity?
        // Directory browsing can publish names before inspecting individual files.
        var needsInspection = false
        var expectedFingerprint: String?
        var inInbox: Bool { ReaderBookFolder.isInboxLocation(location) && relativePath.hasPrefix("Inbox/") }

        var id: String { relativePath }
        var filename: String { (relativePath as NSString).lastPathComponent }
        var title: String { (filename as NSString).deletingPathExtension }
        var parent: String { (relativePath as NSString).deletingLastPathComponent }
    }

    struct MoveIssue: Sendable {
        let operation: UUID
        let message: String
    }

    enum ListingScope: String, Hashable, CaseIterable {
        case all, books, inbox

        func includes(_ entry: Entry) -> Bool {
            switch self {
            case .all: true
            case .books: !entry.inInbox
            case .inbox: entry.inInbox
            }
        }
    }

    struct Listing: Sendable {
        let name: String
        var entries: [Entry]
        var root: URL?
        var siblingInbox: URL?
        var writable = false
        var moveIssues = [MoveIssue]()
        var unresolved = 0

        var displayName: String { name.userVisibleFolderName(at: root) }

        func displayParent(for entry: Entry) -> String {
            let parent = entry.parent
            guard parent.contains(".localized") else { return parent }
            var folder = root
            return parent.split(separator: "/").map { component in
                folder = folder?.appending(component: String(component), directoryHint: .isDirectory)
                return String(component).userVisibleFolderName(at: folder)
            }.joined(separator: "/")
        }

        // Display only. File operations must validate every component with file(_:in:siblingInbox:).
        func displayPath(for entry: Entry) -> String {
            if let siblingInbox, entry.inInbox {
                return siblingInbox.appending(path: String(entry.relativePath.dropFirst("Inbox/".count)),
                                              directoryHint: .notDirectory).userVisiblePath
            }
            return root?.appending(path: entry.relativePath, directoryHint: .notDirectory).userVisiblePath ?? entry.relativePath
        }

        func url(for entry: Entry) -> URL? {
            guard let root else { return nil }
            return try? ReaderBookFolder.file(entry.relativePath, in: root, siblingInbox: siblingInbox)
        }
    }

    enum Failure: LocalizedError {
        case unavailable, fileUnavailable, fileChanged

        var errorDescription: String? {
            switch self {
            case .unavailable: String(appLocalized: "The book folder is unavailable. Choose the folder again to restore access.")
            case .fileUnavailable: String(appLocalized: "The book file is unavailable in the linked folder.")
            case .fileChanged: String(appLocalized: "This book file has changed. Open it again from the iCloud Drive shelf.")
            }
        }
    }

    static func bookmark(for folder: URL, writable: Bool = false) throws -> Data {
        let access = ReaderImportSource(folder)
        defer { withExtendedLifetime(access) {} }
        guard try folder.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true else {
            throw Failure.unavailable
        }
        #if os(macOS)
        let options: URL.BookmarkCreationOptions = writable ? [.withSecurityScope] : [.withSecurityScope, .securityScopeAllowOnlyReadAccess]
        #else
        let options: URL.BookmarkCreationOptions = [.minimalBookmark]
        #endif
        return try folder.bookmarkData(options: options, includingResourceValuesForKeys: nil, relativeTo: nil)
    }

    static func coordinateRemoval(of source: URL, keeping target: URL, body: () throws -> Void) throws {
        var error: NSError?
        var result: Result<Void, Error>?
        NSFileCoordinator().coordinate(readingItemAt: target, options: .withoutChanges,
                                       writingItemAt: source, options: .forDeleting, error: &error) { read, write in
            result = Result {
                guard read.standardizedFileURL == target.standardizedFileURL,
                      write.standardizedFileURL == source.standardizedFileURL else { throw Failure.fileChanged }
                try body()
            }
        }
        if let error { throw error }
        guard let result else { throw Failure.unavailable }
        try result.get()
    }

    static func conflictsWithInbox(_ category: URL, primary: URL, siblingInbox: URL? = nil) -> Bool {
        let path = category.resolvingSymlinksInPath().standardizedFileURL.pathComponents
        let root = primary.resolvingSymlinksInPath().standardizedFileURL.pathComponents
        let inbox = siblingInbox?.resolvingSymlinksInPath().standardizedFileURL.pathComponents ?? root + ["Inbox"]
        return path == root || path.starts(with: root + ["Inbox"]) || path.starts(with: inbox)
    }

    static func relativePath(of source: URL, in folder: URL, siblingInbox: URL? = nil) throws -> String? {
        if let siblingInbox, let relative = try relativePath(of: source, in: siblingInbox) {
            return "Inbox/" + relative
        }
        let base = folder.resolvingSymlinksInPath().standardizedFileURL.pathComponents
        let path = source.standardizedFileURL.pathComponents
        let prefix = folder.standardizedFileURL.pathComponents
        let components: [String]
        if path.starts(with: prefix) {
            components = Array(path.dropFirst(prefix.count))
        } else {
            let resolved = source.resolvingSymlinksInPath().standardizedFileURL.pathComponents
            guard resolved.starts(with: base) else { return nil }
            components = Array(resolved.dropFirst(base.count))
        }
        let relative = components.joined(separator: "/")
        if siblingInbox != nil, components.first == "Inbox" { return nil }
        try validateFile(file(relative, in: folder))
        return relative
    }

    static let revisionFolder = ".Synomancer-Revisions"

    private static func isRevisionDirectory(_ component: some StringProtocol) -> Bool {
        component.caseInsensitiveCompare(revisionFolder) == .orderedSame
    }

    static func withInbox<T>(in folder: URL, useInbox: Bool = true, revisions: Bool = false, siblingInbox: URL? = nil,
                             _ body: (Int32) throws -> T) throws -> T {
        if useInbox, !revisions, let siblingInbox {
            return try withInbox(in: siblingInbox, useInbox: false, body)
        }
        var error: NSError?
        var result: Result<T, Error>?
        NSFileCoordinator().coordinate(writingItemAt: folder, options: .forMerging, error: &error) { url in
            result = Result {
                try Task.checkCancellation()
                let root = open(url.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
                guard root >= 0 else { throw Failure.unavailable }
                defer { close(root) }
                if !useInbox && !revisions {
                    guard faccessat(root, ".", W_OK, 0) == 0 else { throw CocoaError(.fileWriteNoPermission) }
                    return try body(root)
                }
                let child = revisions ? revisionFolder : "Inbox"
                guard mkdirat(root, child, 0o700) == 0 || errno == EEXIST else {
                    throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                }
                let directory = openat(root, child, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
                guard directory >= 0 else { throw Failure.unavailable }
                defer { close(directory) }
                guard faccessat(directory, ".", W_OK, 0) == 0 else { throw CocoaError(.fileWriteNoPermission) }
                let value = try body(directory)
                var current = stat()
                var opened = stat()
                guard fstat(directory, &opened) == 0, fstatat(root, child, &current, AT_SYMLINK_NOFOLLOW) == 0,
                      current.st_ino == opened.st_ino, current.st_dev == opened.st_dev else { throw Failure.unavailable }
                return value
            }
        }
        if let error { throw error }
        guard let result else { throw Failure.unavailable }
        return try result.get()
    }

    static func placeholder(_ url: URL) -> Bool {
        if (try? url.resourceValues(forKeys: [.ubiquitousItemDownloadingStatusKey]).ubiquitousItemDownloadingStatus) == .notDownloaded {
            return true
        }
        var info = stat()
        return lstat(url.path, &info) == 0 && info.st_flags & UInt32(SF_DATALESS) != 0
    }

    static func listHomeBooks(in workspace: URL, checkCancellation: () throws -> Void) throws -> Listing {
        let books = try file(homeBooks, in: workspace)
        let listing = try list(in: books, checkCancellation: checkCancellation)
        // Book bindings and LAN offers remain relative to the work directory.
        let entries = listing.entries.map {
            Entry(relativePath: homeBooks + "/" + $0.relativePath, format: $0.format, requiresDownload: $0.requiresDownload)
        }
        return .init(name: listing.name, entries: entries, root: workspace)
    }

    static func list(in folder: URL, siblingInbox: URL? = nil, revisions: Bool = false,
                     browsing scope: ListingScope? = nil, checkCancellation: () throws -> Void) throws -> Listing {
        if !revisions, folder.resolvingSymlinksInPath().pathComponents.contains(where: isRevisionDirectory) {
            return Listing(name: folder.lastPathComponent, entries: [], root: folder, siblingInbox: siblingInbox)
        }
        if scope == .inbox, let siblingInbox {
            let inbox = try list(in: siblingInbox, browsing: .all, checkCancellation: checkCancellation)
            let entries = inbox.entries.map {
                Entry(relativePath: "Inbox/" + $0.relativePath, format: $0.format, needsInspection: true)
            }
            return Listing(name: folder.lastPathComponent, entries: entries, root: folder, siblingInbox: siblingInbox)
        }
        // iCloud may mark the individual files in .Synomancer-Revisions as hidden.
        // Only the dedicated revision lookup should see those files.
        var options: FileManager.DirectoryEnumerationOptions = [.skipsPackageDescendants]
        if !revisions { options.insert(.skipsHiddenFiles) }
        // Browsing needs names only. Let the enumerator strip the root once instead
        // of standardizing and splitting every absolute path in a large library.
        if scope != nil { options.insert(.producesRelativePathURLs) }
        var keys: Set<URLResourceKey> = [.isRegularFileKey, .isSymbolicLinkKey]
        if scope == nil { keys.insert(.ubiquitousItemDownloadingStatusKey) }
        guard try folder.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true,
              FileManager.default.isReadableFile(atPath: folder.path),
              let files = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: Array(keys),
                                                         options: options)
        else { throw Failure.unavailable }
        let prefix = folder.standardizedFileURL.pathComponents
        let excludeInbox = siblingInbox != nil || scope == .books
        var entries = [Entry]()
        for case let file as URL in files {
            try checkCancellation()
            if !revisions, isRevisionDirectory(file.lastPathComponent) {
                files.skipDescendants()
                continue
            }
            if scope != nil, excludeInbox || scope == .inbox, file.hasDirectoryPath, files.level == 1 {
                let isInbox = file.lastPathComponent == "Inbox"
                if (excludeInbox && isInbox) || (scope == .inbox && !isInbox) {
                    files.skipDescendants()
                    continue
                }
            }
            guard let format = ReaderFormat(rawValue: file.pathExtension.lowercased()),
                  let values = try? file.resourceValues(forKeys: keys),
                  values.isRegularFile == true, values.isSymbolicLink != true else { continue }
            let relative: String
            let candidate = scope == nil ? nil : file.relativePath
            if let candidate, !candidate.hasPrefix("/") {
                relative = candidate
            } else {
                let path = file.standardizedFileURL.pathComponents
                guard path.starts(with: prefix), path.count > prefix.count else { continue }
                relative = path.dropFirst(prefix.count).joined(separator: "/")
            }
            if !revisions, relative.split(separator: "/").contains(where: isRevisionDirectory) { continue }
            if excludeInbox && relative.hasPrefix("Inbox/") { continue }
            if scope == .inbox && !relative.hasPrefix("Inbox/") { continue }
            entries.append(.init(relativePath: relative, format: format,
                                 requiresDownload: scope == nil && placeholder(file), needsInspection: scope != nil))
        }
        if let siblingInbox, scope != .books {
            let inbox = try list(in: siblingInbox, browsing: scope, checkCancellation: checkCancellation)
            entries += inbox.entries.map {
                .init(relativePath: "Inbox/" + $0.relativePath, format: $0.format, requiresDownload: $0.requiresDownload, needsInspection: $0.needsInspection)
            }
        }
        entries.sort { $0.relativePath.localizedStandardCompare($1.relativePath) == .orderedAscending }
        return .init(name: folder.lastPathComponent, entries: entries, root: folder, siblingInbox: siblingInbox)
    }

    static func file(_ path: String, in folder: URL, siblingInbox: URL? = nil) throws -> URL {
        let components = path.split(separator: "/", omittingEmptySubsequences: false)
        guard !path.utf8.contains(0), components.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." })
        else { throw Failure.fileUnavailable }
        if let siblingInbox, components.first == "Inbox" {
            var info = stat()
            guard lstat(siblingInbox.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR else {
                throw Failure.fileUnavailable
            }
            guard components.count > 1 else { return siblingInbox }
            return try file(components.dropFirst().joined(separator: "/"), in: siblingInbox)
        }
        var file = folder
        // Resolving the complete path can leave /var unexpanded when a leaf is missing.
        // Inspect each existing component below the authorized root, including dangling links.
        for (index, component) in components.enumerated() {
            file.append(component: String(component), directoryHint: index + 1 == components.count ? .notDirectory : .isDirectory)
            var info = stat()
            if lstat(file.path, &info) == 0 {
                guard info.st_mode & S_IFMT != S_IFLNK else { throw Failure.fileUnavailable }
            } else if errno != ENOENT {
                throw Failure.fileUnavailable
            }
        }
        return file
    }

    static func validateFile(_ file: URL) throws {
        let values = try file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
        guard values.isRegularFile == true, values.isSymbolicLink != true else { throw Failure.fileUnavailable }
    }
}
