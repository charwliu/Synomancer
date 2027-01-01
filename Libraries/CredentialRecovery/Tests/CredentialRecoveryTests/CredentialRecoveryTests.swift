import CryptoKit
import Foundation
import SQRL
import Testing
@testable import CredentialRecovery

private let samplePhrase = String(repeating: "abandon ", count: 11) + "about"

@Test func bip39ValidatesTheMnemonicAndMatchesThePublishedSeed() throws {
    // BIP-39's public all-zero 128-bit English vector.
    let phrase = try RecoveryPhrase(entropy: Data(repeating: 0, count: 16))
    #expect(phrase.text == samplePhrase)
    let sentence = try RecoveryPhrase(" \n " + samplePhrase.replacingOccurrences(of: " ", with: "\t") + "\n ")
    #expect(sentence.text == samplePhrase)
    let published = "c55257c360c07c72029aebc1b53c05ed0362ada38ead3e3e9efa3708e5349553"
        + "1f09a6987599d18264c1e1c92f2cf141630c7a3c4ab7c81b2f001698e7463b04"
    #expect(try phrase.seed(passphrase: "TREZOR").withUnsafeBytes { Data($0).hex } == published)
    #expect(throws: CredentialRecoveryError.invalidRecoveryPhrase) {
        try RecoveryPhrase(String(repeating: "abandon ", count: 12))
    }
    #expect(throws: CredentialRecoveryError.invalidRecoveryPhrase) { try RecoveryPhrase("not enough words") }

    for entropyLength in [16, 20, 24, 28, 32] {
        let entropy = Data((0..<entropyLength).map(UInt8.init))
        let phrase = try RecoveryPhrase(entropy: entropy)
        #expect(try RecoveryPhrase(phrase.text).text == phrase.text)
    }
    let newPhrase = try RecoveryPhrase.generate()
    #expect(newPhrase.text.split(separator: " ").count == 24)
    #expect(try RecoveryPhrase(newPhrase.text).text == newPhrase.text)
    #expect(!String(describing: newPhrase).contains(newPhrase.text))
}

@Test func mnemonicProducesStableAndSeparatePurposeKeys() throws {
    let seed = try RecoveryPhrase(samplePhrase).seed()
    let keys = RecoveryKeys(seed: seed)
    let repeated = RecoveryKeys(seed: try RecoveryPhrase(samplePhrase).seed())
    let outputs = [
        RecoveryKeys.initialSQRLUnlockKey(from: seed),
        keys.passwords.withUnsafeBytes { Data($0) },
        keys.backupEncryption.withUnsafeBytes { Data($0) },
        keys.sqrlStorage.withUnsafeBytes { Data($0) }
    ]
    #expect(outputs.allSatisfy { $0.count == 32 })
    #expect(Set(outputs).count == outputs.count)
    #expect(repeated.passwords == keys.passwords)
    #expect(repeated.backupID == keys.backupID)
    #expect(keys.backupID.count == "CredentialRecoveryV1-".count + 64)

    let otherSeed = try RecoveryPhrase(entropy: Data(repeating: 2, count: 16)).seed()
    let other = RecoveryKeys(seed: otherSeed)
    #expect(other.backupID != keys.backupID)
    #expect(other.passwords != keys.passwords)
}

@Test func passwordGenerationIsStableAndBindsAccountVersionAndRules() throws {
    let key = try RecoveryKeys(seed: RecoveryPhrase(samplePhrase).seed()).passwords
    let account = try PasswordAccount(domain: "EXAMPLE.com.", login: "Alice")
    let version = PasswordVersion(number: 1, rules: .standard)

    func value(_ account: PasswordAccount, _ version: PasswordVersion) throws -> String {
        try WebsitePasswordGenerator.generate(account: account, version: version, masterKey: key).value
    }

    let password = try value(account, version)
    // This project's v1 format vector, calculated independently with Python's HMAC and PBKDF2.
    #expect(password == "!^tYdwt%r0?1xznO-jeZmKA7")
    #expect(try value(PasswordAccount(domain: "example.com", login: "Alice"), version) == password)
    #expect(try value(PasswordAccount(domain: "sub.example.com", login: "Alice"), version) != password)
    #expect(try value(PasswordAccount(domain: "example.com", login: "alice"), version) != password)
    #expect(try value(account, PasswordVersion(number: 2, rules: .standard)) != password)

    let rules = try PasswordRules(length: 20, lowercase: false, uppercase: false, symbols: "%!!")
    #expect(rules.symbols == "!%")
    let limited = try value(account, PasswordVersion(number: 2, rules: rules))
    #expect(limited.count == 20)
    #expect(limited.allSatisfy { "0123456789!%".contains($0) })
    #expect(limited.contains { $0 == "!" || $0 == "%" })
    #expect(limited.contains { $0.isNumber })
    #expect(throws: CredentialRecoveryError.invalidPasswordPolicy) { try PasswordRules(length: 2) }

    let unicode = try PasswordAccount(domain: "bücher.example")
    #expect(unicode.domain == "xn--bcher-kva.example")
    #expect(throws: CredentialRecoveryError.invalidAccount) { try PasswordAccount(domain: "example.com/path") }
    #expect(throws: CredentialRecoveryError.invalidAccount) { try PasswordAccount(domain: "example..com") }
}

@Test func anotherDeviceRestoresSQRLAndTheLastConfirmedPasswordVersion() async throws {
    let phrase = try RecoveryPhrase(samplePhrase)
    let keys = RecoveryKeys(seed: try phrase.seed())
    let store = MemoryBackupStore()
    let vault = try await CredentialVault.create(phrase: phrase, in: store)
    let site = try PasswordAccount(domain: "example.com", login: "Alice")
    let otherSite = try PasswordAccount(domain: "example.net")
    let sqrlLink = try SQRLLink("sqrl://example.com/cli?nut=fake")
    let originalKey = try await vault.unlockSQRL().publicKey(for: sqrlLink)

    await #expect(throws: CredentialRecoveryError.backupAlreadyExists) {
        try await CredentialVault.create(phrase: phrase, in: store)
    }
    await #expect(throws: CredentialRecoveryError.noCurrentPassword) { try await vault.currentPassword(for: site) }
    let first = try await vault.preparePasswordRotation(for: site)
    #expect(first.version.number == 1)
    try await vault.confirmPasswordRotation(for: site, version: first.version.number)

    // A simultaneous write can take the current revision between fetching and saving.
    await store.conflictOnNextWrite()
    let second = try await vault.preparePasswordRotation(for: site)
    #expect(second.version.number == 2)

    // A new vault instance has only the phrase and a connection to the same store.
    let restored = try await CredentialVault.restore(phrase: RecoveryPhrase(samplePhrase), from: store)
    #expect(restored.profiles.count == 1)
    #expect(restored.profiles.first?.current?.number == 1)
    #expect(restored.profiles.first?.pending?.number == 2)
    #expect(try await restored.vault.currentPassword(for: site).value == first.value)
    #expect(try await restored.vault.pendingPassword(for: site)?.value == second.value)
    #expect(try await restored.vault.unlockSQRL().publicKey(for: sqrlLink) == originalKey)

    let other = try await vault.preparePasswordRotation(for: otherSite)
    try await restored.vault.confirmPasswordRotation(for: site, version: second.version.number)
    try await vault.confirmPasswordRotation(for: site, version: second.version.number)
    try await vault.confirmPasswordRotation(for: otherSite, version: other.version.number)
    #expect(try await restored.vault.currentPassword(for: site).value == second.value)
    #expect(try await restored.vault.profiles().count == 2)

    let third = try await restored.vault.preparePasswordRotation(for: site)
    try await vault.discardPasswordRotation(for: site, version: third.version.number)
    let fourth = try await restored.vault.preparePasswordRotation(for: site)
    #expect(fourth.version.number == 4)
    await #expect(throws: CredentialRecoveryError.rotationChanged) {
        try await vault.confirmPasswordRotation(for: site, version: third.version.number)
    }
    #expect(try await vault.currentPassword(for: site).version.number == 2)

    // Standard SQRL rekeying is random. Restore must use that new identity from the backup.
    await store.conflictOnNextWrite()
    try await restored.vault.rekeySQRL()
    let rekeyed = try await CredentialVault.restore(phrase: phrase, from: store)
    let replacedKey = try await rekeyed.vault.unlockSQRL().publicKey(for: sqrlLink)
    #expect(replacedKey != originalKey)
    #expect(try await rekeyed.vault.currentPassword(for: site).value == second.value)
    #expect(try await rekeyed.vault.pendingPassword(for: site)?.value == fourth.value)

    let record = try #require(await store.load(id: keys.backupID))
    #expect(record.ciphertext.range(of: Data("example.com".utf8)) == nil)
    #expect(record.ciphertext.range(of: Data(second.value.utf8)) == nil)
    let otherPhrase = try RecoveryPhrase(entropy: Data(repeating: 2, count: 16))
    await #expect(throws: CredentialRecoveryError.backupNotFound) {
        try await CredentialVault.restore(phrase: otherPhrase, from: store)
    }

    let otherKeys = RecoveryKeys(seed: try otherPhrase.seed())
    #expect(throws: CredentialRecoveryError.backupAuthenticationFailed) {
        try BackupEnvelope.open(record.ciphertext, keys: otherKeys)
    }
    var corrupted = record.ciphertext
    corrupted[corrupted.count - 1] ^= 1
    try await store.save(id: keys.backupID, ciphertext: corrupted, replacing: record.revision)
    await #expect(throws: CredentialRecoveryError.backupAuthenticationFailed) {
        try await CredentialVault.restore(phrase: phrase, from: store)
    }
}

private actor MemoryBackupStore: RecoveryBackupStore {
    private var records: [String: RecoveryBackupRecord] = [:]
    private var revision = 0
    private var simulateConflict = false

    func load(id: String) -> RecoveryBackupRecord? { records[id] }

    func save(id: String, ciphertext: Data, replacing expectedRevision: String?) throws {
        if simulateConflict, let current = records[id] {
            simulateConflict = false
            revision += 1
            records[id] = RecoveryBackupRecord(ciphertext: current.ciphertext, revision: String(revision))
        }
        guard records[id]?.revision == expectedRevision else { throw CredentialRecoveryError.backupConflict }
        revision += 1
        records[id] = RecoveryBackupRecord(ciphertext: ciphertext, revision: String(revision))
    }

    func conflictOnNextWrite() {
        simulateConflict = true
    }
}

private extension Data {
    var hex: String { self.map { String(format: "%02x", $0) }.joined() }
}
