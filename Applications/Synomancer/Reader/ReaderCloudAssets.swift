import CloudKit
import CryptoKit
import Foundation

struct ReaderCloudAssets: Sendable {
    static let zone = CKRecordZone.ID(zoneName: "ReaderFilesV1", ownerName: CKCurrentUserDefaultName)
    private static let chunkSize = 8 * 1024 * 1024
    let container: CKContainer
    let identity: CKRecord.ID

    private var database: CKDatabase { container.privateCloudDatabase }

    func validateAccount() async throws {
        try Task.checkCancellation()
        guard try await container.userRecordID() == identity else { throw ReaderFailure.cloudAccountChanged }
        try Task.checkCancellation()
    }

    func ensureFile(_ file: ReaderFileIdentity, source: URL) async throws {
        try validate(file)
        try await validateAccount()
        let manifestID = recordID(file, suffix: "manifest")
        if let manifest = try await existing(manifestID, fields: ["fingerprint", "length", "parts"]) {
            try checkManifest(manifest, file)
            return
        }
        let handle = try FileHandle(forReadingFrom: source)
        defer { try? handle.close() }
        let temporary = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: temporary) }
        var aggregate = SHA256()
        for index in 0..<parts(file) {
            try Task.checkCancellation()
            let length = expectedLength(file, index: index)
            let bytes = try handle.read(upToCount: length) ?? Data()
            guard bytes.count == length else { throw ReaderFailure.invalidCloudData }
            aggregate.update(data: bytes)
            let fingerprint = hex(SHA256.hash(data: bytes))
            let id = recordID(file, suffix: String(index))
            try await validateAccount()
            if let available = try await existing(id, fields: ["fingerprint", "length"]) {
                try checkChunk(available, length: length, fingerprint: fingerprint)
                continue
            }
            try bytes.write(to: temporary, options: .atomic)
            let record = CKRecord(recordType: "ReaderFileChunkV1", recordID: id)
            record["length"] = length as NSNumber
            record["fingerprint"] = fingerprint
            record["asset"] = CKAsset(fileURL: temporary)
            let saved = try await saveUnchanged(record)
            try checkChunk(saved, length: length, fingerprint: fingerprint)
        }
        guard hex(aggregate.finalize()) == file.fingerprint,
              (try handle.read(upToCount: 1) ?? Data()).isEmpty else { throw ReaderFailure.invalidCloudData }
        let manifest = CKRecord(recordType: "ReaderFileManifestV1", recordID: manifestID)
        manifest["fingerprint"] = file.fingerprint
        manifest["length"] = file.bytes as NSNumber
        manifest["parts"] = parts(file) as NSNumber
        try await validateAccount()
        try checkManifest(try await saveUnchanged(manifest), file)
    }

    func download(_ file: ReaderFileIdentity, to destination: URL) async throws {
        try validate(file)
        try await validateAccount()
        let manifestID = recordID(file, suffix: "manifest")
        guard let manifest = try await existing(manifestID, fields: ["fingerprint", "length", "parts"])
        else { throw ReaderFailure.cloudFileNotReady }
        try checkManifest(manifest, file)
        guard FileManager.default.createFile(atPath: destination.path, contents: nil) else {
            throw CocoaError(.fileWriteUnknown)
        }
        let output = try FileHandle(forWritingTo: destination)
        defer { try? output.close() }
        var aggregate = SHA256()
        for index in 0..<parts(file) {
            try await validateAccount()
            let length = expectedLength(file, index: index)
            let id = recordID(file, suffix: String(index))
            guard let record = try await existing(id, fields: ["fingerprint", "length", "asset"]),
                  let url = (record["asset"] as? CKAsset)?.fileURL
            else { throw ReaderFailure.cloudFileNotReady }
            let chunk = try readAsset(url, limit: length)
            try checkChunk(record, length: length, fingerprint: hex(SHA256.hash(data: chunk)))
            guard chunk.count == length else { throw ReaderFailure.invalidCloudData }
            aggregate.update(data: chunk)
            try output.write(contentsOf: chunk)
        }
        guard hex(aggregate.finalize()) == file.fingerprint else { throw ReaderFailure.invalidCloudData }
        try output.synchronize()
    }

    private func readAsset(_ url: URL, limit: Int) throws -> Data {
        let stream = try FileHandle(forReadingFrom: url)
        defer { try? stream.close() }
        return try stream.read(upToCount: limit + 1) ?? Data()
    }

    private func existing(_ id: CKRecord.ID, fields: [String]) async throws -> CKRecord? {
        let fetched = try await database.records(for: [id], desiredKeys: fields)
        guard let result = fetched[id] else { throw ReaderFailure.invalidCloudData }
        do { return try result.get() }
        catch let error as CKError where error.code == .unknownItem { return nil }
    }

    private func saveUnchanged(_ record: CKRecord) async throws -> CKRecord {
        do { return try await database.save(record) }
        catch let error as CKError where error.code == .serverRecordChanged {
            if let server = error.serverRecord { return server }
            if let saved = try await existing(record.recordID, fields: ["fingerprint", "length", "parts"]) { return saved }
            throw error
        }
    }

    private func validate(_ file: ReaderFileIdentity) throws {
        guard file.isValid else { throw ReaderFailure.invalidCloudData }
    }

    private func parts(_ file: ReaderFileIdentity) -> Int {
        (Int(file.bytes) + Self.chunkSize - 1) / Self.chunkSize
    }

    private func expectedLength(_ file: ReaderFileIdentity, index: Int) -> Int {
        min(Self.chunkSize, Int(file.bytes) - index * Self.chunkSize)
    }

    private func recordID(_ file: ReaderFileIdentity, suffix: String) -> CKRecord.ID {
        CKRecord.ID(recordName: "\(file.fingerprint).\(suffix)", zoneID: Self.zone)
    }

    private func checkManifest(_ record: CKRecord, _ file: ReaderFileIdentity) throws {
        guard record.recordType == "ReaderFileManifestV1", record["fingerprint"] as? String == file.fingerprint,
              (record["length"] as? NSNumber)?.int64Value == file.bytes,
              (record["parts"] as? NSNumber)?.intValue == parts(file) else { throw ReaderFailure.invalidCloudData }
    }

    private func checkChunk(_ record: CKRecord, length: Int, fingerprint: String) throws {
        guard record.recordType == "ReaderFileChunkV1", record["fingerprint"] as? String == fingerprint,
              (record["length"] as? NSNumber)?.intValue == length else { throw ReaderFailure.invalidCloudData }
    }

    private func hex<Digest: Sequence>(_ bytes: Digest) -> String where Digest.Element == UInt8 {
        bytes.map { String(format: "%02x", $0) }.joined()
    }
}
