import Foundation
import SQRL

/// Restores credentials with one phrase. The backup store receives only an opaque locator and encrypted bytes.
public struct CredentialVault: Sendable {
    private let keys: RecoveryKeys
    private let store: any RecoveryBackupStore

    private init(keys: RecoveryKeys, store: any RecoveryBackupStore) {
        self.keys = keys
        self.store = store
    }

    /// Creates a new backup. Existing backups with the same mnemonic are never overwritten.
    public static func create(
        phrase: RecoveryPhrase, in store: any RecoveryBackupStore
    ) async throws -> Self {
        let seed = try phrase.seed()
        let keys = RecoveryKeys(seed: seed)
        guard try await store.load(id: keys.backupID) == nil else { throw CredentialRecoveryError.backupAlreadyExists }
        let initialUnlock = RecoveryKeys.initialSQRLUnlockKey(from: seed)
        let created = try await Task.detached(priority: .userInitiated) {
            try SQRLIdentity.create(password: keys.sqrlPassword, initialUnlockKey: initialUnlock)
        }.value
        let backup = RecoveryBackup(
            sqrlIdentity: try created.identity.serialized(includePasswordBlock: true),
            sqrlRescueCode: created.rescueCode,
            passwords: []
        )
        try Task.checkCancellation()
        do {
            try await store.save(id: keys.backupID, ciphertext: BackupEnvelope.seal(backup, keys: keys), replacing: nil)
        } catch CredentialRecoveryError.backupConflict {
            throw CredentialRecoveryError.backupAlreadyExists
        }
        return Self(keys: keys, store: store)
    }

    /// Looks up the encrypted backup automatically and returns its last synchronized password versions.
    public static func restore(
        phrase: RecoveryPhrase, from store: any RecoveryBackupStore
    ) async throws -> (vault: Self, profiles: [PasswordProfile]) {
        let keys = RecoveryKeys(seed: try phrase.seed())
        let vault = Self(keys: keys, store: store)
        return (vault, try await vault.profiles())
    }

    public func profiles() async throws -> [PasswordProfile] {
        try await latest().backup.passwords
    }

    public func unlockSQRL() async throws -> SQRLIdentityKeys {
        let identity = try await sqrlIdentity().identity
        return try await Task.detached(priority: .userInitiated) {
            try identity.unlock(password: keys.sqrlPassword)
        }.value
    }

    /// Provides the authority needed for SQRL recovery operations such as re-enabling an association.
    public func authorizeSQRL() async throws -> SQRLUnlockKey {
        let source = try await sqrlIdentity()
        return try await Task.detached(priority: .userInitiated) {
            try source.identity.authorize(rescueCode: source.rescueCode)
        }.value
    }

    /// Saves the new S4 identity and its history before a caller can use it at any site.
    public func rekeySQRL() async throws {
        let backup = try await latest().backup
        let identity = try SQRLIdentity(data: backup.sqrlIdentity)
        let rekeyed = try await Task.detached(priority: .userInitiated) {
            let options = try identity.unlock(password: keys.sqrlPassword).accountOptions
            return try identity.rekey(
                rescueCode: backup.sqrlRescueCode, newPassword: keys.sqrlPassword, options: options
            )
        }.value

        let serialized = try rekeyed.identity.serialized(includePasswordBlock: true)
        try await update { latest in
            guard latest.sqrlIdentity == backup.sqrlIdentity else {
                throw CredentialRecoveryError.backupConflict
            }
            latest.sqrlIdentity = serialized
            latest.sqrlRescueCode = rekeyed.rescueCode
            return ((), true)
        }
    }

    public func currentPassword(for account: PasswordAccount) async throws -> WebsitePassword {
        let profiles = try await profiles()
        guard let version = profiles.first(where: { $0.account == account })?.current else {
            throw CredentialRecoveryError.noCurrentPassword
        }
        return try WebsitePasswordGenerator.generate(account: account, version: version, masterKey: keys.passwords)
    }

    /// Fetches a staged password so an interrupted website change can be resumed on another device.
    public func pendingPassword(for account: PasswordAccount) async throws -> WebsitePassword? {
        let profiles = try await profiles()
        guard let version = profiles.first(where: { $0.account == account })?.pending else { return nil }
        return try WebsitePasswordGenerator.generate(account: account, version: version, masterKey: keys.passwords)
    }

    /// Stores the pending version before returning its password. The current version is still available.
    public func preparePasswordRotation(
        for account: PasswordAccount, rules: PasswordRules? = nil
    ) async throws -> WebsitePassword {
        try await update { backup in
            if let index = backup.passwords.firstIndex(where: { $0.account == account }) {
                let profile = backup.passwords[index]
                if let pending = profile.pending {
                    guard rules == nil || rules == pending.rules else { throw CredentialRecoveryError.rotationInProgress }
                    return (try password(for: account, version: pending), false)
                }
                let (number, overflow) = profile.lastIssued.addingReportingOverflow(1)
                guard !overflow else { throw CredentialRecoveryError.versionExhausted }
                let version = PasswordVersion(number: number, rules: rules ?? profile.current?.rules ?? .standard)
                let generated = try password(for: account, version: version)
                backup.passwords[index].pending = version
                backup.passwords[index].lastIssued = number
                return (generated, true)
            }
            let version = PasswordVersion(number: 1, rules: rules ?? .standard)
            let generated = try password(for: account, version: version)
            backup.passwords.append(PasswordProfile(account: account, current: nil, pending: version, lastIssued: 1))
            return (generated, true)
        }
    }

    /// Call only after the site accepted the new password and a fresh login verified it.
    public func confirmPasswordRotation(for account: PasswordAccount, version: UInt64) async throws {
        try await update { backup in
            guard let index = backup.passwords.firstIndex(where: { $0.account == account }) else {
                throw CredentialRecoveryError.rotationChanged
            }
            if backup.passwords[index].current?.number == version { return ((), false) }
            guard let pending = backup.passwords[index].pending, pending.number == version else {
                throw CredentialRecoveryError.rotationChanged
            }
            backup.passwords[index].current = pending
            backup.passwords[index].pending = nil
            return ((), true)
        }
    }

    /// Discards a draft after the caller establishes the website did not accept it.
    public func discardPasswordRotation(for account: PasswordAccount, version: UInt64) async throws {
        try await update { backup in
            guard let index = backup.passwords.firstIndex(where: { $0.account == account }) else {
                throw CredentialRecoveryError.rotationChanged
            }
            let profile = backup.passwords[index]
            if profile.pending == nil, profile.lastIssued == version, profile.current?.number != version {
                return ((), false)
            }
            guard profile.pending?.number == version else { throw CredentialRecoveryError.rotationChanged }
            backup.passwords[index].pending = nil
            return ((), true)
        }
    }

    private func password(for account: PasswordAccount, version: PasswordVersion) throws -> WebsitePassword {
        try WebsitePasswordGenerator.generate(account: account, version: version, masterKey: keys.passwords)
    }

    private func sqrlIdentity() async throws -> (identity: SQRLIdentity, rescueCode: String) {
        let backup = try await latest().backup
        return (try SQRLIdentity(data: backup.sqrlIdentity), backup.sqrlRescueCode)
    }

    private func latest() async throws -> (record: RecoveryBackupRecord, backup: RecoveryBackup) {
        try Task.checkCancellation()
        guard let record = try await store.load(id: keys.backupID) else { throw CredentialRecoveryError.backupNotFound }
        return (record, try BackupEnvelope.open(record.ciphertext, keys: keys))
    }

    private func save(_ backup: RecoveryBackup, replacing revision: String) async throws {
        try Task.checkCancellation()
        try await store.save(id: keys.backupID, ciphertext: BackupEnvelope.seal(backup, keys: keys), replacing: revision)
    }

    private func update<T: Sendable>(
        _ mutation: (inout RecoveryBackup) throws -> (value: T, changed: Bool)
    ) async throws -> T {
        for attempt in 0..<3 {
            let snapshot = try await latest()
            var backup = snapshot.backup
            let result = try mutation(&backup)
            guard result.changed else { return result.value }
            do {
                try await save(backup, replacing: snapshot.record.revision)
                return result.value
            } catch CredentialRecoveryError.backupConflict where attempt < 2 {
                continue
            }
        }
        throw CredentialRecoveryError.backupConflict
    }
}
