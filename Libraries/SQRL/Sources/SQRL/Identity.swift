import CryptoKit
import Foundation
internal import OpenSSL

/// An encrypted SQRL Secure Storage (S4) identity. Password derivation is synchronous and can take seconds.
public struct SQRLIdentity: Sendable {
    public enum Encoding: Sendable {
        case binary
        case base64URL
    }

    private let blocks: [Block]

    public init(data: Data) throws {
        guard data.count <= 1_048_576, data.count >= 8 else { throw SQRLError.invalidIdentity }
        let raw: Data
        switch String(data: data.prefix(8), encoding: .ascii) {
        case "sqrldata":
            raw = Data(data.dropFirst(8))
        case "SQRLDATA":
            guard let text = String(data: data.dropFirst(8), encoding: .ascii),
                  let decoded = decodeBase64URL(text.trimmingCharacters(in: .whitespacesAndNewlines)) else {
                throw SQRLError.invalidIdentity
            }
            raw = decoded
        default: throw SQRLError.invalidIdentity
        }
        var blocks = [Block]()
        var types = Set<UInt16>()
        var offset = 0
        while offset < raw.count {
            guard raw.count - offset >= 4 else { throw SQRLError.invalidIdentity }
            let length = Int(raw.littleEndianUInt16(at: offset))
            let type = raw.littleEndianUInt16(at: offset + 2)
            guard length >= 4, length <= raw.count - offset else { throw SQRLError.invalidIdentity }
            if (1...3).contains(type), !types.insert(type).inserted { throw SQRLError.invalidIdentity }
            blocks.append(Block(type: type, data: Data(raw[offset..<(offset + length)])))
            offset += length
        }
        guard types.contains(1) || types.contains(2) else { throw SQRLError.invalidIdentity }
        self.blocks = blocks
    }

    private init(blocks: [Block]) {
        self.blocks = blocks
    }

    /// Generates a fresh SQRL identity. Save the returned rescue code separately from the identity.
    public static func create(
        password: String, options: SQRLAccountOptions = []
    ) throws -> (identity: SQRLIdentity, rescueCode: String) {
        try create(password: password, initialUnlockKey: randomSQRLBytes(32), options: options, work: .calibrated)
    }

    /// Creates an initial identity using a caller-provided, cryptographically generated 32-byte key.
    public static func create(
        password: String, initialUnlockKey: Data, options: SQRLAccountOptions = []
    ) throws -> (identity: SQRLIdentity, rescueCode: String) {
        try create(password: password, initialUnlockKey: initialUnlockKey, options: options, work: .calibrated)
    }

    static func create(
        password: String, initialUnlockKey: Data, options: SQRLAccountOptions = [], work: EnScrypt.Work
    ) throws -> (identity: SQRLIdentity, rescueCode: String) {
        guard initialUnlockKey.count == 32 else { throw SQRLError.invalidIdentity }
        return try make(password: password, unlockKey: initialUnlockKey, options: options, history: [], edition: 0, work: work)
    }

    /// Excludes the password block by default, leaving a rescue-code-protected recovery backup.
    public func serialized(encoding: Encoding = .binary, includePasswordBlock: Bool = false) throws -> Data {
        if !includePasswordBlock, block(2) == nil { throw SQRLError.invalidIdentity }
        let serializedBlocks = blocks.filter { includePasswordBlock || $0.type != 1 }
            .reduce(into: Data()) { $0.append($1.data) }
        switch encoding {
        case .binary: return Data("sqrldata".utf8) + serializedBlocks
        case .base64URL: return Data(("SQRLDATA" + base64URL(serializedBlocks)).utf8)
        }
    }

    public func unlock(password: String) throws -> SQRLIdentityKeys {
        guard let passwordBlock = block(1) else { throw SQRLError.invalidIdentity }
        let data = passwordBlock.data
        guard data.count >= 125 else { throw SQRLError.invalidIdentity }
        let headerSize = Int(data.littleEndianUInt16(at: 4))
        guard headerSize >= 45, headerSize <= data.count - 80 else { throw SQRLError.invalidIdentity }
        let key = try EnScrypt.derive(
            password: passwordBytes(password), salt: Data(data[18..<34]), factor: data[34],
            iterations: data.littleEndianUInt32(at: 35)
        )
        let plaintext = try passwordBlock.open(headerSize: headerSize, nonce: Data(data[6..<18]), key: key)
        let masterKey = Data(plaintext.prefix(32))
        return SQRLIdentityKeys(
            masterKey: masterKey,
            lockKey: Data(plaintext[32..<64]),
            previousUnlockKeys: try previousKeys(masterKey: masterKey).keys,
            options: SQRLAccountOptions(rawValue: data.littleEndianUInt16(at: 39)).intersection(.known)
        )
    }

    public func authorize(rescueCode: String) throws -> SQRLUnlockKey {
        guard let rescueBlock = block(2), rescueBlock.data.count == 73 else { throw SQRLError.invalidIdentity }
        let data = rescueBlock.data
        let code = rescueCode.utf8.filter { $0 != 32 && $0 != 45 }
        guard code.count == 24, code.allSatisfy({ (48...57).contains($0) }) else {
            throw SQRLError.invalidRescueCode
        }
        let key = try EnScrypt.derive(
            password: Data(code), salt: Data(data[4..<20]), factor: data[20], iterations: data.littleEndianUInt32(at: 21)
        )
        return SQRLUnlockKey(try rescueBlock.open(headerSize: 25, nonce: Block.zeroNonce, key: key))
    }

    /// Adds or resets the working password while preserving the identity and rescue code.
    public func recover(
        rescueCode: String, newPassword: String, options: SQRLAccountOptions = []
    ) throws -> SQRLIdentity {
        try recover(rescueCode: rescueCode, newPassword: newPassword, options: options, work: .calibrated)
    }

    func recover(
        rescueCode: String, newPassword: String, options: SQRLAccountOptions, work: EnScrypt.Work
    ) throws -> SQRLIdentity {
        let unlockKey = try authorize(rescueCode: rescueCode).bytes
        _ = try previousKeys(masterKey: enHash(unlockKey))
        let replacement = try Self.passwordBlock(unlockKey: unlockKey, password: newPassword, options: options, work: work)
        return SQRLIdentity(blocks: [replacement] + blocks.filter { $0.type != 1 })
    }

    /// Creates a new identity edition and preserves the latest four unlock keys for on-site migration.
    public func rekey(
        rescueCode: String, newPassword: String, options: SQRLAccountOptions = []
    ) throws -> (identity: SQRLIdentity, rescueCode: String) {
        try rekey(rescueCode: rescueCode, newPassword: newPassword, options: options, work: .calibrated)
    }

    func rekey(
        rescueCode: String, newPassword: String, options: SQRLAccountOptions, work: EnScrypt.Work
    ) throws -> (identity: SQRLIdentity, rescueCode: String) {
        let retired = try authorize(rescueCode: rescueCode).bytes
        let history = try previousKeys(masterKey: enHash(retired))
        let (edition, overflow) = history.edition.addingReportingOverflow(1)
        guard !overflow else { throw SQRLError.unsupportedIdentityParameters }
        return try Self.make(
            password: newPassword, unlockKey: randomSQRLBytes(32), options: options,
            history: Array(([retired] + history.keys).prefix(4)), edition: edition, work: work
        )
    }

    private func block(_ type: UInt16) -> Block? {
        blocks.first { $0.type == type }
    }

    private func previousKeys(masterKey: Data) throws -> (edition: UInt16, keys: [Data]) {
        guard let history = block(3) else { return (0, []) }
        let numberOfBytes = history.data.count - 22
        guard (32...128).contains(numberOfBytes), numberOfBytes.isMultiple(of: 32) else { throw SQRLError.invalidIdentity }
        let plaintext = try history.open(headerSize: 6, nonce: Block.zeroNonce, key: masterKey)
        let keys = stride(from: 0, to: plaintext.count, by: 32).map { Data(plaintext[$0..<($0 + 32)]) }
        return (history.data.littleEndianUInt16(at: 4), keys)
    }

    private static func make(
        password: String, unlockKey: Data, options: SQRLAccountOptions, history: [Data],
        edition: UInt16, work: EnScrypt.Work
    ) throws -> (SQRLIdentity, String) {
        let passwordBlock = try passwordBlock(unlockKey: unlockKey, password: password, options: options, work: work)
        let rescueCode = (0..<24).map { _ in String(UInt8.random(in: 0...9)) }.joined()
        let salt = randomSQRLBytes(16)
        let rescue = try EnScrypt.generate(password: Data(rescueCode.utf8), salt: salt, work: work)
        var header = Data([73, 0, 2, 0])
        header.append(salt)
        header.append(EnScrypt.defaultFactor)
        header.appendLittleEndian(rescue.iterations)

        var blocks = [
            passwordBlock,
            try Block.seal(type: 2, header: header, nonce: Block.zeroNonce, key: rescue.key, plaintext: unlockKey)
        ]
        if !history.isEmpty {
            var header = Data()
            header.appendLittleEndian(UInt16(22 + history.count * 32))
            header.appendLittleEndian(UInt16(3))
            header.appendLittleEndian(edition)
            let plaintext = history.reduce(into: Data()) { $0.append($1) }
            blocks.append(try Block.seal(
                type: 3, header: header, nonce: Block.zeroNonce, key: enHash(unlockKey), plaintext: plaintext
            ))
        }
        return (SQRLIdentity(blocks: blocks), rescueCode)
    }

    private static func passwordBlock(
        unlockKey: Data, password: String, options: SQRLAccountOptions, work: EnScrypt.Work
    ) throws -> Block {
        let bytes = try passwordBytes(password)
        guard !bytes.isEmpty else { throw SQRLError.invalidPassword }
        let nonce = randomSQRLBytes(12)
        let salt = randomSQRLBytes(16)
        let password = try EnScrypt.generate(password: bytes, salt: salt, work: work)
        let masterKey = enHash(unlockKey)
        let lockKey = try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: unlockKey).publicKey.rawRepresentation

        var header = Data([125, 0, 1, 0, 45, 0])
        header.append(nonce)
        header.append(salt)
        header.append(EnScrypt.defaultFactor)
        header.appendLittleEndian(password.iterations)
        // Keep the S4 preference that warns about logging in without a client-provided session.
        header.appendLittleEndian(options.intersection(.known).rawValue | 0x0100)
        header.append(contentsOf: [4, 5, 15, 0])

        return try Block.seal(type: 1, header: header, nonce: nonce, key: password.key, plaintext: masterKey + lockKey)
    }
}

private struct Block: Sendable {
    static let zeroNonce = Data(repeating: 0, count: 12)
    let type: UInt16
    let data: Data

    func open(headerSize: Int, nonce: Data, key: Data) throws -> Data {
        let box = try AES.GCM.SealedBox(
            nonce: AES.GCM.Nonce(data: nonce), ciphertext: data[headerSize..<(data.count - 16)], tag: data.suffix(16)
        )
        do {
            return try AES.GCM.open(box, using: SymmetricKey(data: key), authenticating: data.prefix(headerSize))
        } catch {
            throw SQRLError.identityAuthenticationFailed
        }
    }

    static func seal(type: UInt16, header: Data, nonce: Data, key: Data, plaintext: Data) throws -> Block {
        let sealed = try AES.GCM.seal(
            plaintext, using: SymmetricKey(data: key), nonce: AES.GCM.Nonce(data: nonce), authenticating: header
        )
        return Block(type: type, data: header + sealed.ciphertext + sealed.tag)
    }
}

enum EnScrypt {
    static let defaultFactor: UInt8 = 9

    enum Work {
        case calibrated
        case fixed(UInt32)
    }

    static func derive(password: Data, salt: Data, factor: UInt8, iterations: UInt32) throws -> Data {
        try run(password: password, salt: salt, factor: factor, work: .fixed(iterations)).key
    }

    static func generate(password: Data, salt: Data, work: Work) throws -> (key: Data, iterations: UInt32) {
        try run(password: password, salt: salt, factor: defaultFactor, work: work)
    }

    private static func run(
        password: Data, salt: Data, factor: UInt8, work: Work
    ) throws -> (key: Data, iterations: UInt32) {
        guard (1...11).contains(factor) else { throw SQRLError.unsupportedIdentityParameters }
        let cost = UInt64(1) << factor
        let maxIterations = min(4096, UInt32(512 * 4096 / cost))
        let deadline = DispatchTime.now() + .seconds(5)
        let limit: UInt32
        switch work {
        case .calibrated:
            limit = maxIterations
        case let .fixed(iterations):
            guard (1...maxIterations).contains(iterations) else { throw SQRLError.unsupportedIdentityParameters }
            limit = iterations
        }

        var salt = salt
        var key = Data(repeating: 0, count: 32)
        for index in 0..<limit {
            let digest = try scrypt(password: password, salt: salt, cost: cost)
            for index in key.indices {
                key[index] ^= digest[index]
            }
            salt = digest
            if case .calibrated = work, DispatchTime.now() >= deadline { return (key, index + 1) }
        }
        return (key, limit)
    }

    private static func scrypt(password: Data, salt: Data, cost: UInt64) throws -> Data {
        var result = Data(repeating: 0, count: 32)
        let outputSize = result.count
        let success = result.withUnsafeMutableBytes { outputBytes in
            salt.withUnsafeBytes { saltBytes in
                password.withUnsafeBytes { passwordBytes in
                    EVP_PBE_scrypt(
                        passwordBytes.bindMemory(to: CChar.self).baseAddress, password.count,
                        saltBytes.bindMemory(to: UInt8.self).baseAddress, salt.count,
                        cost, 256, 1, 96 * 1024 * 1024,
                        outputBytes.bindMemory(to: UInt8.self).baseAddress, outputSize
                    )
                }
            }
        }
        guard success == 1 else { throw SQRLError.keyDerivationFailed }
        return result
    }
}

private func passwordBytes(_ password: String) throws -> Data {
    let bytes = Data(password.utf8)
    guard !bytes.contains(0) else { throw SQRLError.invalidPassword }
    return bytes
}

private func randomSQRLBytes(_ count: Int) -> Data {
    var random = SystemRandomNumberGenerator()
    return Data((0..<count).map { _ in UInt8.random(in: .min ... .max, using: &random) })
}

private extension Data {
    func littleEndianUInt16(at offset: Int) -> UInt16 {
        UInt16(self[offset]) | UInt16(self[offset + 1]) << 8
    }

    func littleEndianUInt32(at offset: Int) -> UInt32 {
        UInt32(littleEndianUInt16(at: offset)) | UInt32(littleEndianUInt16(at: offset + 2)) << 16
    }

    mutating func appendLittleEndian<T: FixedWidthInteger>(_ value: T) {
        Swift.withUnsafeBytes(of: value.littleEndian) { append(contentsOf: $0) }
    }
}
