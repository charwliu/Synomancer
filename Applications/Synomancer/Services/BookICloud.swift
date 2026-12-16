import CloudKit
import Foundation

/// One private record owns the entire ZIP. Its change tag covers the asset and the metadata.
struct BookICloud: BookVersionProvider {
    typealias Failure = BookCloudArchive.Failure
    private static let type = "BookPublicationV1"
    static let newVersion = Data("new".utf8)
    let target: URL
    private let source: BookCloudArchive
    private let container: CKContainer
    private let account: String
    private let id: CKRecord.ID

    init(source: BookCloudArchive, identifier: String) async throws {
        let container = CKContainer(identifier: identifier)
        let account = try await container.userRecordID().recordName
        let key = BookCloudArchive.digest(Data((account + "/" + source.name.lowercased()).utf8))
        self.container = container
        self.account = account
        self.source = source
        id = CKRecord.ID(recordName: "book-package-" + key)
        target = URL(string: "synomancer-cloud://private/")!.appendingPathComponent(source.name)
    }

    private func checkAccount() async throws {
        try Task.checkCancellation()
        guard try await container.userRecordID().recordName == account else { throw Failure.changed }
    }

    private func record(download: Bool = false) async throws -> CKRecord? {
        try await checkAccount()
        let keys = ["filename", "sha256", "size", "category", "origin"] + (download ? ["archive"] : [])
        let fetched = try await container.privateCloudDatabase.records(for: [id], desiredKeys: keys)
        guard let result = fetched[id] else { throw Failure.lookup }
        do {
            let value = try result.get()
            guard value.recordType == Self.type,
                  (value["filename"] as? String)?.lowercased() == source.name.lowercased(),
                  value.recordChangeTag != nil else { throw Failure.lookup }
            return value
        } catch let error as CKError where error.code == .unknownItem { return nil }
    }

    private var category: String {
        switch source.package.kind {
        case .project: "LaTeX"
        case .pdf: "PDF"
        }
    }

    private var origin: String {
        switch source.package.kind {
        case .project(let job): job.uuidString
        case .pdf(let digest): digest
        }
    }

    private func version(_ record: CKRecord?) throws -> BookPublication.Version {
        guard let record else { return .init(token: Self.newVersion, summary: "尚无同名归档，将新建。") }
        guard let tag = record.recordChangeTag, !tag.isEmpty,
              record["category"] as? String == category,
              let size = record["size"] as? NSNumber, (1...134217728).contains(size.intValue),
              let hash = record["sha256"] as? String, hash.wholeMatch(of: /[0-9a-f]{64}/) != nil,
              let original = record["origin"] as? String else { throw Failure.lookup }
        let date = record.modificationDate?.formatted() ?? ""
        let summary = "\(category) · \(size) 字节 · \(date)\n来源 \(original)\nSHA-256 \(hash)"
        return .init(token: Data(("tag:" + tag).utf8), summary: summary)
    }

    func preview(_ target: URL, kind: BookPublication.Kind) async throws -> BookPublication.Version? {
        guard target == self.target, kind == source.package.kind else { throw Failure.changed }
        return try await version(record())
    }

    func download(_ preview: BookPublication.Preview) async throws -> Data {
        guard preview.target == target, let value = try await record(download: true),
              try version(value).token == preview.version.token else { throw BookPublication.Failure.conflict }
        guard let url = (value["archive"] as? CKAsset)?.fileURL,
              let size = value["size"] as? NSNumber,
              try url.resourceValues(forKeys: [.fileSizeKey]).fileSize == size.intValue else { throw Failure.lookup }
        let bytes = try Data(contentsOf: url)
        guard bytes.count == size.intValue, BookCloudArchive.digest(bytes) == value["sha256"] as? String else { throw Failure.lookup }
        try await checkAccount()
        return bytes
    }

    func replace(_ target: URL, ifCurrent expected: BookPublication.Version, package: BookPublication) async throws -> Bool {
        guard self.target == target, source.package == package else { throw Failure.changed }
        let current = try await record()
        guard try version(current).token == expected.token else { return false }
        let item = current ?? CKRecord(recordType: Self.type, recordID: id)
        let url = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try source.archive.write(to: url, options: .withoutOverwriting)
        defer { try? FileManager.default.removeItem(at: url) }
        guard try Data(contentsOf: url) == source.archive else { throw BookPublication.Failure.incomplete }
        item["archive"] = CKAsset(fileURL: url)
        item["filename"] = source.name
        item["category"] = category
        item["origin"] = origin
        item["sha256"] = source.hash
        item["size"] = NSNumber(value: source.archive.count)
        try await checkAccount()
        do {
            let result = try await container.privateCloudDatabase.modifyRecords(
                saving: [item], deleting: [], savePolicy: .ifServerRecordUnchanged, atomically: false)
            guard let saved = try result.saveResults[id]?.get(), saved.recordChangeTag != nil,
                  saved["sha256"] as? String == source.hash else { throw Failure.uncertain }
            return true
        } catch let error as CKError where error.code == .serverRecordChanged || error.code == .unknownItem {
            return false
        } catch { throw Failure.uncertain }
    }
}
