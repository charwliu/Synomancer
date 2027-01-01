import CloudKit
import Foundation

public struct RecoveryBackupRecord: Sendable {
    public let ciphertext: Data
    public let revision: String

    public init(ciphertext: Data, revision: String) {
        self.ciphertext = ciphertext
        self.revision = revision
    }
}

/// Implementations must compare and write atomically. A nil revision means create only.
/// Report failed comparisons as `CredentialRecoveryError.backupConflict`.
public protocol RecoveryBackupStore: Sendable {
    func load(id: String) async throws -> RecoveryBackupRecord?
    func save(id: String, ciphertext: Data, replacing revision: String?) async throws
}

/// Uses the same user's private iCloud database on each device.
public struct CloudKitRecoveryBackupStore: RecoveryBackupStore {
    private static let recordType = "CredentialRecoveryBackupV1"
    private static let payloadField = "sealedBackup"

    private let container: CKContainer
    private let account: CKRecord.ID

    public init(container: CKContainer = .default()) async throws {
        self.container = container
        self.account = try await container.userRecordID()
    }

    public func load(id: String) async throws -> RecoveryBackupRecord? {
        let recordID = CKRecord.ID(recordName: id)
        guard let record = try await record(for: recordID) else { return nil }
        guard let revision = record.recordChangeTag, let bytes = record[Self.payloadField] as? Data else {
            throw CredentialRecoveryError.invalidBackup
        }
        guard bytes.count <= BackupEnvelope.maximumCiphertextSize else { throw CredentialRecoveryError.backupTooLarge }
        return RecoveryBackupRecord(ciphertext: bytes, revision: revision)
    }

    public func save(id: String, ciphertext: Data, replacing revision: String?) async throws {
        guard ciphertext.count <= BackupEnvelope.maximumCiphertextSize else {
            throw CredentialRecoveryError.backupTooLarge
        }
        let recordID = CKRecord.ID(recordName: id)
        let current = try await record(for: recordID)
        guard current?.recordChangeTag == revision else { throw CredentialRecoveryError.backupConflict }
        let item = current ?? CKRecord(recordType: Self.recordType, recordID: recordID)
        item[Self.payloadField] = ciphertext
        try await verifyAccount()
        do {
            let changed = try await container.privateCloudDatabase.modifyRecords(
                saving: [item], deleting: [], savePolicy: .ifServerRecordUnchanged, atomically: true
            )
            guard let saved = try changed.saveResults[recordID]?.get(), saved.recordChangeTag != nil else {
                throw CredentialRecoveryError.invalidBackup
            }
            try await verifyAccount()
        } catch let error as CKError {
            let cause = error.partialErrorsByItemID?[recordID] as? CKError ?? error
            if cause.code == .serverRecordChanged || (revision != nil && cause.code == .unknownItem) {
                throw CredentialRecoveryError.backupConflict
            }
            throw error
        }
    }

    private func record(for id: CKRecord.ID) async throws -> CKRecord? {
        try await verifyAccount()
        do {
            let record = try await container.privateCloudDatabase.record(for: id)
            try await verifyAccount()
            guard record.recordType == Self.recordType, record.recordChangeTag != nil else {
                throw CredentialRecoveryError.invalidBackup
            }
            return record
        } catch let error as CKError where error.code == .unknownItem {
            try await verifyAccount()
            return nil
        }
    }

    private func verifyAccount() async throws {
        try Task.checkCancellation()
        guard try await container.userRecordID() == account else { throw CredentialRecoveryError.cloudAccountChanged }
        try Task.checkCancellation()
    }
}
