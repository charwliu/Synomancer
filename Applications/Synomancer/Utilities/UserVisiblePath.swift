import Foundation

extension URL {
    var userVisiblePath: String {
        let components = pathComponents
        guard isFileURL,
              let root = components.indices.first(where: { index in
                  index >= 2 && components[index - 2] == "Library" &&
                      components[index - 1] == "Mobile Documents"
              }) else {
            return path(percentEncoded: false)
        }
        let drive = String(appLocalized: "iCloud Drive")
        switch components[root] {
        case "com~apple~CloudDocs":
            return ([drive] + components.dropFirst(root + 1)).joined(separator: "/")
        case "iCloud~com~synomancer~notebook" where components.dropFirst(root + 1).first == "Documents":
            return ([drive, "Synomancer"] + components.dropFirst(root + 2)).joined(separator: "/")
        default:
            return path(percentEncoded: false)
        }
    }
}
