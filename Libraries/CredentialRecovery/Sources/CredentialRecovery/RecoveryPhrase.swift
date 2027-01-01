import CommonCrypto
import CryptoKit
import Foundation

public enum CredentialRecoveryError: Error, Equatable, Sendable {
    case invalidRecoveryPhrase
    case unavailableWordList
    case keyDerivationFailed
    case invalidAccount
    case invalidPasswordPolicy
    case backupAlreadyExists
    case backupNotFound
    case backupConflict
    case backupTooLarge
    case invalidBackup
    case backupAuthenticationFailed
    case unsupportedBackupVersion
    case cloudAccountChanged
    case noCurrentPassword
    case rotationInProgress
    case rotationChanged
    case versionExhausted
}

/// A checksummed English BIP-39 recovery phrase. Its text is a secret.
public struct RecoveryPhrase: Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let text: String

    public var description: String { "RecoveryPhrase(redacted)" }
    public var debugDescription: String { description }

    /// Creates a wallet-independent 24-word recovery phrase.
    public static func generate() throws -> Self {
        var random = SystemRandomNumberGenerator()
        let entropy = Data((0..<32).map { _ in UInt8.random(in: .min ... .max, using: &random) })
        return try Self(entropy: entropy)
    }

    public init(_ text: String) throws {
        guard text.utf8.count <= 4096 else { throw CredentialRecoveryError.invalidRecoveryPhrase }
        let words = text.decomposedStringWithCompatibilityMapping
            .split(whereSeparator: \.isWhitespace).map(String.init)
        guard (12...24).contains(words.count), words.count.isMultiple(of: 3) else {
            throw CredentialRecoveryError.invalidRecoveryPhrase
        }

        let wordList = try Self.wordList.get()
        var bits = [UInt8]()
        for word in words {
            guard let index = wordList.indexes[word] else { throw CredentialRecoveryError.invalidRecoveryPhrase }
            for bit in (0..<11).reversed() {
                bits.append(UInt8((index >> bit) & 1))
            }
        }
        let entropyBitCount = bits.count * 32 / 33
        let entropy = Data(stride(from: 0, to: entropyBitCount, by: 8).map { offset in
            bits[offset..<(offset + 8)].reduce(0) { ($0 << 1) | $1 }
        })
        guard try Self(entropy: entropy).text == words.joined(separator: " ") else {
            throw CredentialRecoveryError.invalidRecoveryPhrase
        }
        self.text = words.joined(separator: " ")
    }

    init(entropy: Data) throws {
        guard (16...32).contains(entropy.count), entropy.count.isMultiple(of: 4) else {
            throw CredentialRecoveryError.invalidRecoveryPhrase
        }
        let wordList = try Self.wordList.get().words
        var bits = entropy.flatMap { byte in (0..<8).reversed().map { (byte >> $0) & 1 } }
        let checksum = SHA256.hash(data: entropy).withUnsafeBytes { $0[0] }
        bits.append(contentsOf: (0..<(entropy.count / 4)).map { (checksum >> (7 - $0)) & 1 })
        text = stride(from: 0, to: bits.count, by: 11).map { offset in
            let index = bits[offset..<(offset + 11)].reduce(0) { ($0 << 1) | Int($1) }
            return wordList[index]
        }.joined(separator: " ")
    }

    /// Product recovery uses the standard empty BIP-39 passphrase.
    func seed(passphrase: String = "") throws -> SymmetricKey {
        let password = Array(text.utf8)
        let salt = Array(("mnemonic" + passphrase).decomposedStringWithCompatibilityMapping.utf8)
        var output = [UInt8](repeating: 0, count: 64)
        let length = output.count
        let result = output.withUnsafeMutableBufferPointer { bytes in
            salt.withUnsafeBufferPointer { saltBytes in
                password.withUnsafeBytes { passwordBytes in
                    CCKeyDerivationPBKDF(
                        CCPBKDFAlgorithm(kCCPBKDF2), passwordBytes.bindMemory(to: CChar.self).baseAddress,
                        password.count, saltBytes.baseAddress, salt.count,
                        CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA512), 2048, bytes.baseAddress, length
                    )
                }
            }
        }
        guard result == kCCSuccess else { throw CredentialRecoveryError.keyDerivationFailed }
        return SymmetricKey(data: output)
    }

    private struct WordList: Sendable {
        let words: [String]
        let indexes: [String: Int]
    }

    private static let wordList: Result<WordList, CredentialRecoveryError> = {
        guard let resource = Bundle.module.url(forResource: "BIP39-English", withExtension: "txt"),
              let data = try? Data(contentsOf: resource),
              let string = String(data: data, encoding: .ascii) else {
            return .failure(.unavailableWordList)
        }
        let words = string.split(separator: "\n").map(String.init)
        guard words.count == 2048, Set(words).count == words.count else { return .failure(.unavailableWordList) }
        return .success(WordList(words: words, indexes: Dictionary(uniqueKeysWithValues: words.enumerated().map {
            ($0.element, $0.offset)
        })))
    }()
}
