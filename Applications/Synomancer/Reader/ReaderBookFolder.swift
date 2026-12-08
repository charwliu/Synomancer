import Foundation

enum ReaderBookFolder {
    struct Entry: Identifiable, Hashable, Sendable {
        let relativePath: String
        let format: ReaderFormat

        var id: String { relativePath }
        var filename: String { (relativePath as NSString).lastPathComponent }
        var title: String { (filename as NSString).deletingPathExtension }
        var parent: String { (relativePath as NSString).deletingLastPathComponent }
    }

    struct Listing: Sendable {
        let name: String
        let entries: [Entry]
    }

    enum Failure: LocalizedError {
        case unavailable, fileUnavailable, fileChanged

        var errorDescription: String? {
            switch self {
            case .unavailable: String(localized: "The book folder is unavailable. Choose the folder again to restore access.")
            case .fileUnavailable: String(localized: "The book file is unavailable in the linked folder.")
            case .fileChanged: String(localized: "This book file has changed. Open it again from the iCloud Drive shelf.")
            }
        }
    }

    static func bookmark(for folder: URL) throws -> Data {
        let access = ReaderImportSource(folder)
        defer { withExtendedLifetime(access) {} }
        guard try folder.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true else {
            throw Failure.unavailable
        }
        #if os(macOS)
        let options: URL.BookmarkCreationOptions = [.withSecurityScope, .securityScopeAllowOnlyReadAccess]
        #else
        let options: URL.BookmarkCreationOptions = [.minimalBookmark]
        #endif
        return try folder.bookmarkData(options: options, includingResourceValuesForKeys: nil, relativeTo: nil)
    }

    static func list(in folder: URL, checkCancellation: () throws -> Void) throws -> Listing {
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .isSymbolicLinkKey]
        guard try folder.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true,
              FileManager.default.isReadableFile(atPath: folder.path),
              let files = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: Array(keys),
                                                         options: [.skipsHiddenFiles, .skipsPackageDescendants])
        else { throw Failure.unavailable }
        let prefix = folder.standardizedFileURL.pathComponents
        var entries: [Entry] = []
        for case let file as URL in files {
            try checkCancellation()
            guard let format = ReaderFormat(rawValue: file.pathExtension.lowercased()),
                  let values = try? file.resourceValues(forKeys: keys),
                  values.isRegularFile == true, values.isSymbolicLink != true else { continue }
            let path = file.standardizedFileURL.pathComponents
            guard path.starts(with: prefix), path.count > prefix.count else { continue }
            entries.append(.init(relativePath: path.dropFirst(prefix.count).joined(separator: "/"), format: format))
        }
        entries.sort { $0.relativePath.localizedStandardCompare($1.relativePath) == .orderedAscending }
        return .init(name: folder.lastPathComponent, entries: entries)
    }

    static func file(_ path: String, in folder: URL) throws -> URL {
        let components = path.split(separator: "/", omittingEmptySubsequences: false)
        guard components.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }) else { throw Failure.fileUnavailable }
        var file = folder
        for (index, component) in components.enumerated() {
            file.append(component: String(component), directoryHint: index + 1 == components.count ? .notDirectory : .isDirectory)
        }
        let root = folder.resolvingSymlinksInPath().standardizedFileURL.pathComponents
        let resolved = file.resolvingSymlinksInPath().standardizedFileURL.pathComponents
        guard resolved == root + components.map(String.init) else { throw Failure.fileUnavailable }
        return file
    }

    static func validateFile(_ file: URL) throws {
        let values = try file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
        guard values.isRegularFile == true, values.isSymbolicLink != true else { throw Failure.fileUnavailable }
    }
}
