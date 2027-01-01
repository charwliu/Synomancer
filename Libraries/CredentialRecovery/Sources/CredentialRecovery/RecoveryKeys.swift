import CryptoKit
import Foundation

struct RecoveryKeys: Sendable {
    let backupEncryption: SymmetricKey
    let passwords: SymmetricKey
    let sqrlStorage: SymmetricKey
    let backupID: String

    init(seed root: SymmetricKey) {
        backupEncryption = Self.derive("backup-encryption", from: root)
        passwords = Self.derive("password-generation", from: root)
        sqrlStorage = Self.derive("sqrl-storage", from: root)
        let locator = Self.derive("backup-locator", from: root)
        backupID = locator.withUnsafeBytes { bytes in
            "CredentialRecoveryV1-" + bytes.map { String(format: "%02x", $0) }.joined()
        }
    }

    static func initialSQRLUnlockKey(from seed: SymmetricKey) -> Data {
        derive("sqrl-initial-unlock", from: seed).withUnsafeBytes { Data($0) }
    }

    var sqrlPassword: String {
        sqrlStorage.withUnsafeBytes { Data($0).base64EncodedString() }
    }

    private static func derive(_ purpose: String, from root: SymmetricKey) -> SymmetricKey {
        HKDF<SHA256>.deriveKey(
            inputKeyMaterial: root,
            info: Data("Synomancer.CredentialRecovery.v1/\(purpose)".utf8),
            outputByteCount: 32
        )
    }
}
