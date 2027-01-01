import CryptoKit
import Foundation

public struct PasswordAccount: Hashable, Codable, Sendable {
    public let domain: String
    public let login: String

    /// Pass a website hostname. Subdomains are separate and login names are case-sensitive.
    public init(domain: String, login: String = "") throws {
        guard !domain.isEmpty, !domain.contains(where: { $0.isWhitespace || "/\\:@?#%[]".contains($0) }),
              let url = URL(string: "https://\(domain)"),
              var host = url.host(percentEncoded: false)?.lowercased() else {
            throw CredentialRecoveryError.invalidAccount
        }
        if host.hasSuffix(".") { host.removeLast() }
        let labels = host.split(separator: ".", omittingEmptySubsequences: false)
        guard host.utf8.count <= 253, labels.allSatisfy({ label in
            (1...63).contains(label.utf8.count) && label.first != "-" && label.last != "-"
                && label.utf8.allSatisfy { (97...122).contains($0) || (48...57).contains($0) || $0 == 45 }
        }) else { throw CredentialRecoveryError.invalidAccount }
        self.domain = host
        self.login = login.precomposedStringWithCanonicalMapping
    }

    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(domain: values.decode(String.self, forKey: .domain), login: values.decode(String.self, forKey: .login))
    }
}

public struct PasswordRules: Equatable, Codable, Sendable {
    public static let defaultSymbols = "!#$%&*+-=?@^_"
    public static let standard = Self(
        length: 24, lowercase: true, uppercase: true, digits: true, normalizedSymbols: defaultSymbols
    )

    public let length: Int
    public let lowercase: Bool
    public let uppercase: Bool
    public let digits: Bool
    public let symbols: String

    /// Every enabled group appears in the result. An empty symbols string disables symbols.
    public init(
        length: Int = 24, lowercase: Bool = true, uppercase: Bool = true,
        digits: Bool = true, symbols: String = Self.defaultSymbols
    ) throws {
        let symbolBytes = symbols.utf8
        guard symbolBytes.allSatisfy({
            (33...47).contains($0) || (58...64).contains($0) || (91...96).contains($0) || (123...126).contains($0)
        }) else { throw CredentialRecoveryError.invalidPasswordPolicy }
        let normalized = String(decoding: Set(symbolBytes).sorted(), as: UTF8.self)
        self.init(length: length, lowercase: lowercase, uppercase: uppercase, digits: digits, normalizedSymbols: normalized)
        let groups = self.groups
        guard (max(1, groups.count)...256).contains(length), groups.reduce(0, { $0 + $1.count }) >= 2 else {
            throw CredentialRecoveryError.invalidPasswordPolicy
        }
    }

    private init(length: Int, lowercase: Bool, uppercase: Bool, digits: Bool, normalizedSymbols: String) {
        self.length = length
        self.lowercase = lowercase
        self.uppercase = uppercase
        self.digits = digits
        self.symbols = normalizedSymbols
    }

    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(
            length: values.decode(Int.self, forKey: .length),
            lowercase: values.decode(Bool.self, forKey: .lowercase),
            uppercase: values.decode(Bool.self, forKey: .uppercase),
            digits: values.decode(Bool.self, forKey: .digits),
            symbols: values.decode(String.self, forKey: .symbols)
        )
    }

    var groups: [[UInt8]] {
        var groups = [[UInt8]]()
        if lowercase { groups.append(Array("abcdefghijklmnopqrstuvwxyz".utf8)) }
        if uppercase { groups.append(Array("ABCDEFGHIJKLMNOPQRSTUVWXYZ".utf8)) }
        if digits { groups.append(Array("0123456789".utf8)) }
        if !symbols.isEmpty { groups.append(Array(symbols.utf8)) }
        return groups
    }
}

public struct PasswordVersion: Equatable, Codable, Sendable {
    public let number: UInt64
    public let rules: PasswordRules
}

public struct PasswordProfile: Equatable, Codable, Sendable {
    public let account: PasswordAccount
    public internal(set) var current: PasswordVersion?
    public internal(set) var pending: PasswordVersion?
    // Retired draft numbers are never reused.
    var lastIssued: UInt64

    var isConsistent: Bool {
        guard lastIssued > 0 else { return false }
        if let current, current.number == 0 || current.number > lastIssued { return false }
        if let pending, pending.number != lastIssued || pending.number <= (current?.number ?? 0) { return false }
        return true
    }
}

public struct WebsitePassword: Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let version: PasswordVersion
    public let value: String

    public var description: String { "WebsitePassword(version: \(version.number), redacted)" }
    public var debugDescription: String { description }
}

enum WebsitePasswordGenerator {
    static func generate(
        account: PasswordAccount, version: PasswordVersion, masterKey: SymmetricKey
    ) throws -> WebsitePassword {
        let groups = version.rules.groups
        var context = Data("Synomancer.CredentialRecovery.Password.v1".utf8)
        append(account.domain.utf8, to: &context)
        append(account.login.utf8, to: &context)
        append(version.number, to: &context)
        append(UInt64(version.rules.length), to: &context)
        append(UInt64(groups.count), to: &context)
        for group in groups {
            append(group, to: &context)
        }

        let key = HKDF<SHA256>.deriveKey(inputKeyMaterial: masterKey, info: context, outputByteCount: 32)
        let pool = groups.flatMap { $0 }
        let groupByByte = Dictionary(uniqueKeysWithValues: groups.enumerated().flatMap { index, bytes in
            bytes.map { ($0, 1 << index) }
        })
        let required = (1 << groups.count) - 1
        var stream = HMACStream(key: key)
        for _ in 0..<4096 {
            var characters = [UInt8]()
            var included = 0
            for _ in 0..<version.rules.length {
                let byte = pool[stream.index(in: pool.count)]
                characters.append(byte)
                included |= groupByByte[byte] ?? 0
            }
            if included == required {
                return WebsitePassword(version: version, value: String(decoding: characters, as: UTF8.self))
            }
        }
        throw CredentialRecoveryError.keyDerivationFailed
    }

    private static func append(_ bytes: some Collection<UInt8>, to data: inout Data) {
        append(UInt64(bytes.count), to: &data)
        data.append(contentsOf: bytes)
    }

    private static func append(_ number: UInt64, to data: inout Data) {
        withUnsafeBytes(of: number.bigEndian) { data.append(contentsOf: $0) }
    }

    private struct HMACStream {
        let key: SymmetricKey
        private var counter: UInt64 = 0
        private var bytes = [UInt8]()
        private var offset = 0

        init(key: SymmetricKey) {
            self.key = key
        }

        mutating func index(in count: Int) -> Int {
            let accepted = 256 - 256 % count
            while true {
                if offset == bytes.count {
                    let message = withUnsafeBytes(of: counter.bigEndian) { Data($0) }
                    bytes = Array(HMAC<SHA256>.authenticationCode(for: message, using: key))
                    offset = 0
                    counter += 1
                }
                let byte = Int(bytes[offset])
                offset += 1
                if byte < accepted { return byte % count }
            }
        }
    }
}
