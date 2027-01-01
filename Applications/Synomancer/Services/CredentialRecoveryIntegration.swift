import CloudKit
import CredentialRecovery
import CryptoKit
import Foundation
import SQRL

struct RestoredCredentials: Sendable {
    let vault: CredentialVault
    let sqrlFingerprint: String
    var profiles: [PasswordProfile]
}

@MainActor
enum CredentialRecoveryIntegration {
    static func cloudStore() async throws -> CloudKitRecoveryBackupStore {
        try await CloudKitRecoveryBackupStore(container: CKContainer(identifier: ReaderCloudController.containerIdentifier))
    }

    static func create(phrase: RecoveryPhrase) async throws -> RestoredCredentials {
        let store = try await cloudStore()
        let vault = try await CredentialVault.create(phrase: phrase, in: store)
        return try await makeSession(vault: vault, profiles: [])
    }

    static func restore(words: String) async throws -> RestoredCredentials {
        let phrase = try RecoveryPhrase(words)
        let store = try await cloudStore()
        let restored = try await CredentialVault.restore(phrase: phrase, from: store)
        return try await makeSession(vault: restored.vault, profiles: restored.profiles)
    }

    private static func makeSession(vault: CredentialVault, profiles: [PasswordProfile]) async throws -> RestoredCredentials {
        let keys = try await vault.unlockSQRL()
        try Task.checkCancellation()
        // This reserved domain derives a stable local comparison value without contacting a site.
        let link = try SQRLLink("sqrl://synomancer.invalid/credential-recovery?nut=local")
        let digest = SHA256.hash(data: try keys.publicKey(for: link))
        let fingerprint = Array(digest).prefix(12).map { String(format: "%02X", $0) }.joined()
        return RestoredCredentials(vault: vault, sqrlFingerprint: fingerprint, profiles: profiles)
    }
}
