import CommonCrypto
import CryptoKit
import Foundation
import Security

/// ISO 32000-2 §7.6.4, Standard security handler, revision 6. Only the
/// per-file key and its wrapped representations survive the write transaction.
package struct PDFProtection {
    private let key: Data
    private let userEntry: (Data, Data)
    private let ownerEntry: (Data, Data)
    package private(set) var permissions: Int32

    private init(key: Data, user: (Data, Data), owner: (Data, Data), permissions: Int32) {
        self.key = key
        userEntry = user
        ownerEntry = owner
        self.permissions = permissions
    }

    package func withPermissions(_ flags: Int32) -> Self {
        var replacement = self
        replacement.permissions = flags
        return replacement
    }

    static func random(_ count: Int) throws -> Data {
        var bytes = Data(count: count)
        guard bytes.withUnsafeMutableBytes({ SecRandomCopyBytes(kSecRandomDefault, count, $0.baseAddress!) }) == errSecSuccess
        else { throw PDFObjectError.protectedDocument }
        return bytes
    }

    private static func password(_ text: String) throws -> Data {
        // Never truncate a supplied password or pass embedded NULs to CGPDF.
        guard text.utf8.count <= 127, text.rangeOfCharacter(from: .controlCharacters) == nil,
              text.precomposedStringWithCompatibilityMapping.utf8.elementsEqual(text.utf8)
        else { throw PDFObjectError.unsupported }
        return Data(text.utf8)
    }

    private static func cipher(_ data: Data, key: Data, iv: Data, decrypt: Bool = false,
                               padding: Bool = false) throws -> Data {
        var result = Data(count: data.count + kCCBlockSizeAES128)
        var length = 0
        let status = result.withUnsafeMutableBytes { output in
            data.withUnsafeBytes { input in
                key.withUnsafeBytes { secret in
                    iv.withUnsafeBytes { vector in
                        CCCrypt(CCOperation(decrypt ? kCCDecrypt : kCCEncrypt), CCAlgorithm(kCCAlgorithmAES),
                                CCOptions(padding ? kCCOptionPKCS7Padding : 0), secret.baseAddress, secret.count,
                                vector.baseAddress, input.baseAddress, input.count, output.baseAddress, output.count, &length)
                    }
                }
            }
        }
        guard status == kCCSuccess else { throw PDFObjectError.protectedDocument }
        result.count = length
        return result
    }

    private static let zero = Data(repeating: 0, count: 16)

    // Algorithm 2.B. The owner record is bound to the full 48-byte U entry.
    private static func derive(_ password: Data, salt: Data, user: Data) throws -> Data {
        var hash = Data(SHA256.hash(data: password + salt + user))
        var round = 0
        while true {
            try Task.checkCancellation()
            let block = password + hash + user
            var input = Data(capacity: block.count * 64)
            for _ in 0..<64 { input.append(block) }
            let encrypted = try cipher(input, key: hash.prefix(16), iv: hash.subdata(in: 16..<32))
            switch encrypted.prefix(16).reduce(0, { $0 + Int($1) }) % 3 {
            case 0: hash = Data(SHA256.hash(data: encrypted))
            case 1: hash = Data(SHA384.hash(data: encrypted))
            default: hash = Data(SHA512.hash(data: encrypted))
            }
            round += 1
            if round >= 64, Int(encrypted.last!) <= round - 32 { return hash.prefix(32) }
        }
    }

    private static func record(_ password: Data, binding: Data, key: Data) throws -> (Data, Data) {
        let validation = try random(8), wrapping = try random(8)
        let entry = try derive(password, salt: validation, user: binding) + validation + wrapping
        let wrapped = try cipher(key, key: derive(password, salt: wrapping, user: binding), iv: zero)
        return (entry, wrapped)
    }

    private static func permissionBlock(_ flags: Int32) -> Data {
        var word = flags.littleEndian
        var data = withUnsafeBytes(of: &word) { Data($0) }
        data.append(contentsOf: [255, 255, 255, 255])
        data.append(contentsOf: "Tadb".utf8)
        return data
    }

    package init(user: String?, owner: String?, permissions: Int32) throws {
        let userBytes = try Self.password(user ?? "")
        let ownerBytes = try owner.map(Self.password) ?? Self.random(32)
        guard !ownerBytes.isEmpty, ownerBytes != userBytes, owner != nil || !userBytes.isEmpty else {
            throw PDFObjectError.unsupported
        }
        let key = try Self.random(32)
        let u = try Self.record(userBytes, binding: Data(), key: key)
        let o = try Self.record(ownerBytes, binding: u.0, key: key)
        self.init(key: key, user: u, owner: o, permissions: permissions)
    }

    func dictionary() throws -> Data {
        let (u, ue) = userEntry
        let (o, oe) = ownerEntry
        // A single unpadded block with a zero IV is the specified ECB operation.
        let perms = try Self.cipher(Self.permissionBlock(permissions) + Self.random(4), key: key, iv: Self.zero)
        var fields = Data("""
            << /Filter /Standard /V 5 /Length 256 /R 6 /P \(permissions) /EncryptMetadata true
            /CF << /StdCF << /CFM /AESV3 /Length 32 /AuthEvent /DocOpen >> >>
            /StmF /StdCF /StrF /StdCF
            """.utf8)
        for (name, value) in [("U", u), ("UE", ue), ("O", o), ("OE", oe), ("Perms", perms)] {
            fields.append(Data(" /\(name) ".utf8))
            fields.appendHexString(value)
        }
        fields.append(Data(" >>".utf8))
        return fields
    }

    // The platform must already have opened the document with this credential.
    // Validate the owner entry independently: unrestricted user rights alone
    // are insufficient to allow editing or replacing the security handler.
    static func owner(_ fields: PDFDictionary, password: String) throws -> Self {
        guard fields["Filter"]?.name == "Standard", fields["V"]?.integer == 5,
              fields["R"]?.integer == 6, fields["Length"]?.integer == 256,
              fields["StmF"]?.name == "StdCF", fields["StrF"]?.name == "StdCF",
              fields["EFF"] == nil || fields["EFF"]?.name == "StdCF",
              fields["EncryptMetadata"] == nil || fields["EncryptMetadata"]?.raw == Data("true".utf8),
              let cf = fields["CF"]?.dictionary?["StdCF"]?.dictionary, cf["CFM"]?.name == "AESV3",
              let p = fields["P"]?.integer, let flags = Int32(exactly: p)
        else { throw PDFObjectError.unsupported }
        func bytes(_ key: String, _ count: Int) throws -> Data {
            guard let value = try fields[key]?.stringBytes(), value.count == count else { throw PDFObjectError.invalid }
            return value
        }
        let o = try bytes("O", 48), u = try bytes("U", 48)
        let input = try Self.password(password)
        let expected = try derive(input, salt: o.subdata(in: 32..<40), user: u)
        guard zip(expected, o.prefix(32)).reduce(UInt8(0), { $0 | ($1.0 ^ $1.1) }) == 0
        else { throw PDFObjectError.protectedDocument }
        let wrapping = try derive(input, salt: o.suffix(8), user: u)
        let key = try cipher(bytes("OE", 32), key: wrapping, iv: zero, decrypt: true)
        let perms = try cipher(bytes("Perms", 16), key: key, iv: zero, decrypt: true)
        guard perms.starts(with: permissionBlock(flags)) else { throw PDFObjectError.protectedDocument }
        return try Self(key: key, user: (u, bytes("UE", 32)), owner: (o, bytes("OE", 32)), permissions: flags)
    }

    func transform(_ input: Data, opening: Bool) throws -> Data {
        if opening {
            guard input.count >= 32, input.count.isMultiple(of: 16) else { throw PDFObjectError.invalid }
            return try Self.cipher(input.dropFirst(16), key: key, iv: input.prefix(16), decrypt: true, padding: true)
        }
        let iv = try Self.random(16)
        return try iv + Self.cipher(input, key: key, iv: iv, padding: true)
    }
}

extension Data {
    mutating func appendHexString(_ bytes: Data) {
        let digits = Array("0123456789ABCDEF".utf8)
        append(60)
        for byte in bytes {
            append(digits[Int(byte >> 4)])
            append(digits[Int(byte & 15)])
        }
        append(62)
    }
}
