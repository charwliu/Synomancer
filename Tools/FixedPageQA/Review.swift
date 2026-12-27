import Foundation

struct BookReview: Codable {
    struct Frame: Codable {
        let id: String
        let system, metal, prepare, gpu, wait, readback: Double
        let hits, misses, submissions: Int
        let mean, outliers: Double
    }
    var frames = [Frame]()
    var folder = UUID().uuidString
    static var root: URL {
        URL.applicationSupportDirectory.appending(path: "FixedPageReview", directoryHint: .isDirectory)
    }
    static var manifest: URL { root.appending(path: "index.json") }
    var directory: URL { Self.root.appending(path: folder, directoryHint: .isDirectory) }
    func file(_ id: String, _ mode: String) -> URL {
        directory.appending(path: "\(id)-\(mode).png")
    }
    static func load() throws -> Self {
        try JSONDecoder().decode(Self.self, from: Data(contentsOf: manifest))
    }
}
