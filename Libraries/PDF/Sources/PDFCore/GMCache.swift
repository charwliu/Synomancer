import CryptoKit
import Foundation
import PDFObjectStore

// Store one generation per configured issuer. The digest detects accidental
// damage, not a malicious restore. Trust comes from checking the DER again.
struct GMCache {
    struct Snapshot: Codable, Equatable {
        let lists: [Data]
        let delta: Data?
        let fetched: Date
        var invalid = false
        // Optional so existing direct and full-only snapshots still decode.
        var partitionDeltas: [Int: Data]?

        func change(at index: Int) -> Data? { partitionDeltas?[index] ?? delta }

        var allLists: [Data] {
            lists + lists.indices.compactMap { change(at: $0) }
        }
    }

    let directory: URL

    private let maximumSize: Int

    init(_ directory: URL, limit: Int) throws {
        // Binary property-list metadata is additional to the signed DER.
        maximumSize = min(limit, (Int.max - 4096) / 2) * 2 + 4096
        guard directory.isFileURL else { throw PDFUnsupported("CRL cache directory") }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        self.directory = directory
    }

    func transaction<T>(_ key: Data, _ body: (inout Snapshot?) throws -> T) throws -> T {
        let name = SHA256.hash(data: key).map { String(format: "%02x", $0) }.joined()
        let file = directory.appendingPathComponent(name + ".crls")
        let fd = open(directory.appendingPathComponent(".lock").path, O_CREAT | O_RDWR | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw PDFUnsupported("CRL cache lock") }
        defer { close(fd) }
        guard flock(fd, LOCK_EX) == 0 else { throw PDFUnsupported("CRL cache lock") }
        var snapshot: Snapshot?
        if FileManager.default.fileExists(atPath: file.path) {
            let info = try file.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey, .isSymbolicLinkKey])
            guard info.isRegularFile == true, info.isSymbolicLink != true,
                  let size = info.fileSize, (33...maximumSize).contains(size) else { throw PDFUnsupported("CRL cache size") }
            let raw = try Data(contentsOf: file, options: .mappedIfSafe)
            let payload = raw.dropFirst(32)
            guard raw.prefix(32).elementsEqual(SHA256.hash(data: key + payload)) else {
                throw PDFUnsupported("CRL cache integrity")
            }
            snapshot = try PropertyListDecoder().decode(Snapshot.self, from: payload)
        }
        let previous = snapshot
        let value = try body(&snapshot)
        if let snapshot, previous != snapshot {
            let payload = try PropertyListEncoder().encode(snapshot)
            let raw = Data(SHA256.hash(data: key + payload)) + payload
            try raw.write(to: file, options: .atomic)
        }
        return value
    }
}
