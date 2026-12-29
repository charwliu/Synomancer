import Foundation

extension String {
    // Display only. Never feed the translated component back into a file URL or bookmark.
    func userVisibleFolderName(at resolve: @autoclosure () -> URL?) -> String {
        let suffix = ".localized"
        guard hasSuffix(suffix), count > suffix.count else { return self }
        let stem = String(dropLast(suffix.count))
        switch stem {
        case "Books": return String(appLocalized: "Books")
        case "Inbox": return String(appLocalized: "Inbox")
        default:
            if let url = resolve(), url.lastPathComponent == self,
               let name = try? url.resourceValues(forKeys: [.localizedNameKey]).localizedName,
               !name.isEmpty, !name.hasSuffix(suffix) { return name }
            return stem
        }
    }
}

extension URL {
    var userVisiblePath: String {
        #if os(iOS)
        userVisiblePath(documentsDirectory: .documentsDirectory)
        #else
        userVisiblePath(documentsDirectory: nil)
        #endif
    }

    func userVisiblePath(documentsDirectory: URL?) -> String {
        guard isFileURL else { return path(percentEncoded: false) }
        let original = pathComponents
        var components = original
        for index in original.indices where original[index].hasSuffix(".localized") {
            components[index] = original[index].userVisibleFolderName(
                at: URL(fileURLWithPath: NSString.path(withComponents: Array(original[...index])), isDirectory: true))
        }
        if let documentsDirectory {
            // Bookmarks and picker URLs can differ by the /private alias.
            func canonicalComponents(_ path: [String]) -> ArraySlice<String> {
                path.dropFirst(path.starts(with: ["/", "private", "var"]) ? 2 : 1)
            }
            let documents = canonicalComponents(documentsDirectory.pathComponents)
            let file = canonicalComponents(original)
            if !documents.isEmpty, file.starts(with: documents) {
                return (["Documents"] + components.suffix(file.count - documents.count)).joined(separator: "/")
            }
        }
        var localPath: String {
            components == original ? path(percentEncoded: false) : NSString.path(withComponents: components)
        }
        guard let root = original.indices.first(where: { index in
            index >= 2 && original[index - 2] == "Library" && original[index - 1] == "Mobile Documents"
        }) else { return localPath }
        let drive = String(appLocalized: "iCloud Drive")
        switch original[root] {
        case "com~apple~CloudDocs":
            return ([drive] + components.dropFirst(root + 1)).joined(separator: "/")
        case "iCloud~com~synomancer~notebook" where original.dropFirst(root + 1).first == "Documents":
            return ([drive, "Synomancer"] + components.dropFirst(root + 2)).joined(separator: "/")
        default:
            return localPath
        }
    }
}
