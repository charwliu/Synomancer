import CloudKit
import Foundation

struct ReaderCloudWriteConflict: Error {
    let id: CKRecord.ID
    let server: CKRecord?
}

struct ReaderCloudRecordAccess: Sendable {
    let fetch: @Sendable (CKRecord.ID, [String]?) async throws -> CKRecord?
    let save: @Sendable ([CKRecord], [CKRecord.ID]) async throws -> [CKRecord.ID: CKRecord]
    let delete: @Sendable ([CKRecord.ID]) async throws -> Void
}

struct ReaderCloudAssetJournal: Sendable {
    static let gateType = "ReaderAssetGateV1"
    static let registrationType = "ReaderAssetRegistrationV1"
    static let chunkSize = 8 * 1024 * 1024
    let catalogZone: CKRecordZone.ID
    let fileZone: CKRecordZone.ID
    let records: ReaderCloudRecordAccess

    func register(_ file: ReaderFileIdentity, for scope: ReaderBookGeneration) async throws {
        guard scope.isValid, file.isValid else { throw ReaderFailure.invalidCloudData }
        let gateID = gateID(scope, zone: catalogZone)
        let id = registrationID(file.fingerprint, scope: scope)
        try await retrying(gateID) {
            let gate = try await openGate(scope, zone: catalogZone)
            if let existing = try await records.fetch(id, nil) {
                let entry = try registration(existing)
                guard entry.file == file else { throw ReaderFailure.invalidCloudData }
                return
            }
            let entry = CKRecord(recordType: Self.registrationType, recordID: id)
            entry["fingerprint"] = file.fingerprint
            entry["length"] = file.bytes as NSNumber
            entry["previous"] = gate.head
            gate.record["head"] = file.fingerprint
            touch(gate.record)
            do { _ = try await records.save([gate.record, entry], []) }
            catch let conflict as ReaderCloudWriteConflict where conflict.id == id {
                // Another device registered this same asset as it advanced the gate.
                throw ReaderCloudWriteConflict(id: gateID, server: nil)
            }
        }
    }

    func saveFileRecord(_ record: CKRecord, for scope: ReaderBookGeneration) async throws -> CKRecord {
        guard scope.isValid, record.recordID.zoneID == fileZone,
              record.recordID.recordName.hasPrefix("\(scope.key).") else { throw ReaderFailure.invalidCloudData }
        let id = gateID(scope, zone: fileZone)
        return try await retrying(id) {
            let gate = try await openGate(scope, zone: fileZone)
            touch(gate.record)
            do {
                let result = try await records.save([gate.record, record], [])
                guard let saved = result[record.recordID] else { throw ReaderFailure.invalidCloudData }
                return saved
            } catch let conflict as ReaderCloudWriteConflict where conflict.id == record.recordID {
                if let existing = try await records.fetch(record.recordID, ["fingerprint", "length", "parts"]) {
                    return existing
                }
                throw conflict
            }
        }
    }

    func ensureReadable(_ scope: ReaderBookGeneration) async throws {
        guard scope.isValid else { throw ReaderFailure.invalidCloudData }
        _ = try await openGate(scope, zone: catalogZone)
    }

    func publish(_ record: CKRecord, for scope: ReaderBookGeneration, closing: Bool = false) async throws -> CKRecord {
        guard scope.isValid, record.recordID.zoneID == catalogZone else { throw ReaderFailure.invalidCloudData }
        let id = gateID(scope, zone: catalogZone)
        return try await retrying(id) {
            let gate = try await gate(scope, zone: catalogZone)
            if gate.closed {
                if closing, let saved = try await records.fetch(record.recordID, nil) { return saved }
                throw ReaderFailure.cloudBookGenerationClosed
            }
            if closing { gate.record["closed"] = true as NSNumber }
            touch(gate.record)
            let saved = try await records.save([gate.record, record], [])
            guard let published = saved[record.recordID] else { throw ReaderFailure.invalidCloudData }
            return published
        }
    }

    func reap(_ scope: ReaderBookGeneration, limit: Int = 8) async throws -> Bool {
        guard scope.isValid, limit > 0 else { throw ReaderFailure.invalidCloudData }
        let catalog = try await gate(scope, zone: catalogZone)
        guard catalog.closed else { throw ReaderFailure.cloudBookGenerationClosed }
        try await closeFileGate(scope)
        let id = catalog.record.recordID
        for _ in 0..<limit {
            let empty = try await retrying(id) {
                let current = try await gate(scope, zone: catalogZone)
                guard current.closed else { throw ReaderFailure.cloudBookGenerationClosed }
                guard let first = current.head else { return true }
                let entryID = registrationID(first, scope: scope)
                guard let entry = try await records.fetch(entryID, nil) else {
                    // A different device may have completed this step already.
                    if try await gate(scope, zone: catalogZone).head != first {
                        throw ReaderCloudWriteConflict(id: id, server: nil)
                    }
                    throw ReaderFailure.invalidCloudData
                }
                let registered = try registration(entry)
                guard registered.file.fingerprint == first, registered.previous != first
                else { throw ReaderFailure.invalidCloudData }
                let chunks = partCount(registered.file)
                for start in stride(from: 0, to: chunks, by: 40) {
                    let keys = (start..<min(start + 40, chunks)).map {
                        fileRecordID(registered.file, scope: scope, suffix: String($0))
                    }
                    try await records.delete(keys)
                }
                try await records.delete([fileRecordID(registered.file, scope: scope, suffix: "manifest")])
                current.record["head"] = registered.previous
                touch(current.record)
                _ = try await records.save([current.record], [entryID])
                return registered.previous == nil
            }
            if empty { return true }
        }
        return false
    }

    func fileRecordID(_ file: ReaderFileIdentity, scope: ReaderBookGeneration, suffix: String) -> CKRecord.ID {
        CKRecord.ID(recordName: "\(scope.key).\(file.fingerprint).\(suffix)", zoneID: fileZone)
    }

    func partCount(_ file: ReaderFileIdentity) -> Int {
        (Int(file.bytes) + Self.chunkSize - 1) / Self.chunkSize
    }

    private func closeFileGate(_ scope: ReaderBookGeneration) async throws {
        let id = gateID(scope, zone: fileZone)
        try await retrying(id) {
            let gate = try await gate(scope, zone: fileZone)
            guard !gate.closed else { return }
            gate.record["closed"] = true as NSNumber
            touch(gate.record)
            _ = try await records.save([gate.record], [])
        }
    }

    private func openGate(_ scope: ReaderBookGeneration, zone: CKRecordZone.ID) async throws -> Gate {
        let value = try await gate(scope, zone: zone)
        guard !value.closed else { throw ReaderFailure.cloudBookGenerationClosed }
        return value
    }

    private struct Gate {
        let record: CKRecord
        let head: String?
        let closed: Bool
    }

    private func gate(_ scope: ReaderBookGeneration, zone: CKRecordZone.ID) async throws -> Gate {
        let id = gateID(scope, zone: zone)
        if let record = try await records.fetch(id, nil) {
            let head = record["head"] as? String
            guard record.recordType == Self.gateType, let closed = record["closed"] as? NSNumber,
                  head.map(ReaderCloudMerge.isFingerprint) ?? true else { throw ReaderFailure.invalidCloudData }
            return Gate(record: record, head: head, closed: closed.boolValue)
        }
        let fresh = CKRecord(recordType: Self.gateType, recordID: id)
        fresh["closed"] = false as NSNumber
        return Gate(record: fresh, head: nil, closed: false)
    }

    private func registration(_ record: CKRecord) throws -> (file: ReaderFileIdentity, previous: String?) {
        let previous = record["previous"] as? String
        guard record.recordType == Self.registrationType, let fingerprint = record["fingerprint"] as? String,
              let bytes = (record["length"] as? NSNumber)?.int64Value,
              previous.map(ReaderCloudMerge.isFingerprint) ?? true else { throw ReaderFailure.invalidCloudData }
        let file = ReaderFileIdentity(fingerprint: fingerprint, bytes: bytes)
        guard file.isValid else { throw ReaderFailure.invalidCloudData }
        return (file, previous)
    }

    private func touch(_ record: CKRecord) {
        record["stamp"] = UUID().uuidString
    }

    private func gateID(_ scope: ReaderBookGeneration, zone: CKRecordZone.ID) -> CKRecord.ID {
        CKRecord.ID(recordName: "asset-generation.\(scope.key)", zoneID: zone)
    }

    private func registrationID(_ fingerprint: String, scope: ReaderBookGeneration) -> CKRecord.ID {
        CKRecord.ID(recordName: "asset-registration.\(scope.key).\(fingerprint)", zoneID: catalogZone)
    }

    private func retrying<Value>(_ gate: CKRecord.ID, _ body: () async throws -> Value) async throws -> Value {
        for attempt in 0...8 {
            try Task.checkCancellation()
            do { return try await body() }
            catch let conflict as ReaderCloudWriteConflict where conflict.id == gate && attempt < 8 {}
        }
        throw ReaderCloudWriteConflict(id: gate, server: nil)
    }
}
