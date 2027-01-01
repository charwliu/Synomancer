import CryptoKit
import Foundation
import SQRL

struct RecoveryBackup: Codable, Sendable {
    var sqrlIdentity: Data
    var sqrlRescueCode: String
    var passwords: [PasswordProfile]

    func validate() throws {
        guard sqrlRescueCode.utf8.count == 24, sqrlRescueCode.utf8.allSatisfy({ (48...57).contains($0) }),
              Set(passwords.map(\.account)).count == passwords.count,
              passwords.allSatisfy(\.isConsistent) else {
            throw CredentialRecoveryError.invalidBackup
        }
        do {
            _ = try SQRLIdentity(data: sqrlIdentity)
        } catch {
            throw CredentialRecoveryError.invalidBackup
        }
    }
}

enum BackupEnvelope {
    // CloudKit permits 1 MB per record; leave room for field and record overhead.
    static let maximumCiphertextSize = 900_000
    private static let magic = Data("SYCR".utf8)
    private static let version: UInt8 = 1
    private static let header = magic + Data([version])

    static func seal(_ backup: RecoveryBackup, keys: RecoveryKeys) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let plaintext = try encoder.encode(backup)
        guard plaintext.count <= maximumCiphertextSize - header.count - 28 else {
            throw CredentialRecoveryError.backupTooLarge
        }
        let box = try AES.GCM.seal(
            plaintext, using: keys.backupEncryption, authenticating: header + Data(keys.backupID.utf8)
        )
        guard let combined = box.combined else { throw CredentialRecoveryError.invalidBackup }
        return header + combined
    }

    static func open(_ ciphertext: Data, keys: RecoveryKeys) throws -> RecoveryBackup {
        guard ciphertext.count <= maximumCiphertextSize else { throw CredentialRecoveryError.backupTooLarge }
        guard ciphertext.count >= header.count + 28, ciphertext.prefix(magic.count) == magic else {
            throw CredentialRecoveryError.invalidBackup
        }
        guard ciphertext.prefix(header.count) == header else { throw CredentialRecoveryError.unsupportedBackupVersion }

        let plaintext: Data
        do {
            let box = try AES.GCM.SealedBox(combined: ciphertext.dropFirst(header.count))
            plaintext = try AES.GCM.open(
                box, using: keys.backupEncryption, authenticating: header + Data(keys.backupID.utf8)
            )
        } catch {
            throw CredentialRecoveryError.backupAuthenticationFailed
        }

        do {
            let backup = try JSONDecoder().decode(RecoveryBackup.self, from: plaintext)
            try backup.validate()
            return backup
        } catch {
            throw CredentialRecoveryError.invalidBackup
        }
    }
}
