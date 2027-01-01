import CryptoKit
import Foundation

/// SQRL working keys. The current unlock key is separate from the keys used to sign in.
public struct SQRLIdentityKeys: Sendable {
    let masterKey: Data
    let lockKey: Data
    let previousUnlockKeys: [Data]
    public let accountOptions: SQRLAccountOptions

    init(masterKey: Data, lockKey: Data, previousUnlockKeys: [Data], options: SQRLAccountOptions) {
        self.masterKey = masterKey
        self.lockKey = lockKey
        self.previousUnlockKeys = previousUnlockKeys
        self.accountOptions = options
    }

    public func publicKey(for link: SQRLLink) throws -> Data {
        try signingKey(for: link).publicKey.rawRepresentation
    }

    func signingKey(for link: SQRLLink, previous: Int? = nil) throws -> Curve25519.Signing.PrivateKey {
        let master = previous.map { enHash(previousUnlockKeys[$0]) } ?? masterKey
        let seed = hmac(Data(link.authenticationDomain.utf8), key: master)
        return try Curve25519.Signing.PrivateKey(rawRepresentation: seed)
    }

    func associationKeys() throws -> (serverUnlockKey: Data, verifyUnlockKey: Data) {
        let randomLockKey = Curve25519.KeyAgreement.PrivateKey()
        let verification = try unlockSigningKey(privateKey: randomLockKey, publicBytes: lockKey)
        return (randomLockKey.publicKey.rawRepresentation, verification.publicKey.rawRepresentation)
    }
}

/// An offline authority for changing, removing, or re-enabling an identity association.
public struct SQRLUnlockKey: Sendable {
    let bytes: Data

    init(_ bytes: Data) {
        self.bytes = bytes
    }

    func signingKey(serverUnlockKey: Data) throws -> Curve25519.Signing.PrivateKey {
        let privateKey = try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: bytes)
        return try unlockSigningKey(privateKey: privateKey, publicBytes: serverUnlockKey)
    }
}

func enHash(_ input: Data) -> Data {
    var digest = input
    var result = Data(repeating: 0, count: 32)
    for _ in 0..<16 {
        digest = Data(SHA256.hash(data: digest))
        for index in result.indices {
            result[index] ^= digest[index]
        }
    }
    return result
}

func hmac(_ data: Data, key: Data) -> Data {
    Data(HMAC<SHA256>.authenticationCode(for: data, using: SymmetricKey(data: key)))
}

private func unlockSigningKey(
    privateKey: Curve25519.KeyAgreement.PrivateKey,
    publicBytes: Data
) throws -> Curve25519.Signing.PrivateKey {
    let publicKey = try Curve25519.KeyAgreement.PublicKey(rawRepresentation: publicBytes)
    let secret = try privateKey.sharedSecretFromKeyAgreement(with: publicKey)
    return try secret.withUnsafeBytes { bytes in
        try Curve25519.Signing.PrivateKey(rawRepresentation: bytes)
    }
}
