import Foundation
import CryptoKit
import Darwin

/// Only this manifest is serialized. Source URLs for local files stay inside the library.
struct ReaderKnowledgeExport: Codable, Equatable, Sendable {
    struct File: Codable, Equatable, Sendable {
        let path: String
        let bytes: Int64
        let sha256: String
    }

    struct Entry: Codable, Equatable, Identifiable, Sendable {
        let id: UUID
        var kind = "未导出"
        var title: String?
        var sourceID: String?
        var revision: String?
        var generation: Int?
        var author: String?
        var format: String?
        var address: String?
        var captured: Date?
        var fetched: Bool?
        var files: [File] = []
        var omissions: [String] = []
    }

    let schema: Int
    let id: UUID
    let name: String
    let revision: Int
    let entries: [Entry]

    var fileCount: Int { entries.reduce(0) { $0 + $1.files.count } }
    var omissionCount: Int { entries.reduce(0) { $0 + $1.omissions.count } }

    func json() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .prettyPrinted, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .iso8601
        return try encoder.encode(self)
    }

    static func digest(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    static var changed: ReaderKnowledgeError {
        ReaderKnowledgeError("成员、来源版本或可导出内容已变化，请重新预览。")
    }

    // Use a private replacement directory on the destination volume. Never merge into an existing export.
    static func publish(in parent: URL, write: (URL) throws -> Void) throws -> URL {
        try Task.checkCancellation()
        let fm = FileManager.default
        let access = parent.startAccessingSecurityScopedResource()
        defer { if access { parent.stopAccessingSecurityScopedResource() } }
        let info = try parent.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        guard info.isDirectory == true, info.isSymbolicLink != true else {
            throw ReaderKnowledgeError("请选择可写入的目标目录。")
        }
        let temporary = try fm.url(for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: parent, create: true)
        defer { try? fm.removeItem(at: temporary) }
        let stage = temporary.appending(path: "package", directoryHint: .isDirectory)
        try fm.createDirectory(at: stage, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        try write(stage)
        try Task.checkCancellation()
        let target = parent.appending(path: "Knowledge-\(UUID().uuidString)", directoryHint: .isDirectory)
        guard renamex_np(stage.path, target.path, UInt32(RENAME_EXCL)) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        return target
    }
}
