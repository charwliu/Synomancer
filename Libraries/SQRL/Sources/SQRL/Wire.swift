import CryptoKit
import Foundation

public enum SQRLError: Error, Equatable, Sendable {
    case invalidLink
    case invalidResponse
    case unsupportedVersion
    case unknownTransactionFlags(UInt64)
    case serverRejected(SQRLTransactionFlags)
    case expiredTransaction
    case unexpectedOrigin
    case httpStatus(Int)
    case consentRequired
    case transactionAlreadyStarted
    case transactionNotPrepared
    case disabledIdentity
    case unknownIdentity
    case identityAlreadyAssociated
    case supersededIdentity
    case unlockKeyRequired
    case invalidUnlockKey
    case invalidIdentity
    case invalidRescueCode
    case invalidPassword
    case identityAuthenticationFailed
    case unsupportedIdentityParameters
    case keyDerivationFailed
}

public struct SQRLLink: Sendable, Equatable {
    public let authenticationDomain: String
    public let endpoint: URL
    let original: String
    let nonce: String
    let cancellation: String?

    public init(_ link: String) throws {
        guard link.utf8.count <= 16_384, urlASCII(link),
              link.prefix(7).lowercased() == "sqrl://",
              var parts = URLComponents(string: link),
              parts.user == nil, parts.password == nil, parts.fragment == nil else {
            throw SQRLError.invalidLink
        }
        let items = parts.queryItems ?? []
        let nonces = items.filter { $0.name == "nut" }
        let extensions = items.filter { $0.name == "x" }
        let cancellations = items.filter { $0.name == "can" }
        guard nonces.count == 1, let nonce = nonces[0].value, !nonce.isEmpty,
              nonce.utf8.allSatisfy(isBase64URLCharacter), extensions.count <= 1, cancellations.count <= 1 else {
            throw SQRLError.invalidLink
        }

        var pathLength = 0
        if let item = extensions.first {
            guard let value = item.value, !value.isEmpty,
                  value.utf8.allSatisfy({ (48...57).contains($0) }) else {
                throw SQRLError.invalidLink
            }
            pathLength = Int(value) ?? Int.max
        }
        let cancellation: String?
        if let item = cancellations.first {
            guard let encoded = item.value, let bytes = decodeBase64URL(encoded),
                  let text = String(data: bytes, encoding: .utf8), !text.isEmpty else {
                throw SQRLError.invalidLink
            }
            cancellation = text
        } else {
            cancellation = nil
        }
        let identityPath = parts.percentEncodedPath.prefix(pathLength)
        parts.scheme = "https"
        if parts.percentEncodedPath.isEmpty {
            parts.percentEncodedPath = "/"
        }
        guard let endpoint = parts.url, let origin = HTTPSOrigin(endpoint) else {
            throw SQRLError.invalidLink
        }
        self.authenticationDomain = origin.host + identityPath
        self.endpoint = endpoint
        self.original = link
        self.nonce = nonce
        self.cancellation = cancellation
    }

    func nextEndpoint(_ path: String) throws -> URL {
        guard path.first == "/", !path.hasPrefix("//"), urlASCII(path),
              let url = URL(string: path, relativeTo: endpoint)?.absoluteURL,
              HTTPSOrigin(url) == HTTPSOrigin(endpoint), url.fragment == nil else {
            throw SQRLError.unexpectedOrigin
        }
        return url
    }
}

struct HTTPSOrigin: Equatable, Sendable {
    let host: String
    let port: Int

    init?(_ url: URL) {
        guard url.scheme?.lowercased() == "https", url.user == nil, url.password == nil,
              let host = url.host(percentEncoded: true)?.lowercased(), !host.isEmpty,
              host.utf8.allSatisfy({ byte in
                  (97...122).contains(byte) || (48...57).contains(byte)
                      || byte == 45 || byte == 46 || byte == 58 || byte == 91 || byte == 93
              }),
              (1...65535).contains(url.port ?? 443) else { return nil }
        self.host = host
        self.port = url.port ?? 443
    }
}

public struct SQRLTransactionFlags: OptionSet, Equatable, Sendable {
    public let rawValue: UInt64

    public init(rawValue: UInt64) { self.rawValue = rawValue }

    public static let currentIdentity = Self(rawValue: 0x001)
    public static let previousIdentity = Self(rawValue: 0x002)
    public static let matchingIP = Self(rawValue: 0x004)
    public static let disabled = Self(rawValue: 0x008)
    public static let unsupportedFunction = Self(rawValue: 0x010)
    public static let transientError = Self(rawValue: 0x020)
    public static let commandFailed = Self(rawValue: 0x040)
    public static let clientFailure = Self(rawValue: 0x080)
    public static let badAssociation = Self(rawValue: 0x100)
    public static let superseded = Self(rawValue: 0x200)

    static let known = Self(rawValue: 0x3ff)
    static let failure: Self = [.unsupportedFunction, .transientError, .commandFailed, .clientFailure, .badAssociation]
}

public struct SQRLAccountOptions: OptionSet, Equatable, Sendable {
    public let rawValue: UInt16

    public init(rawValue: UInt16) { self.rawValue = rawValue }

    public static let sqrlOnly = Self(rawValue: 0x0004)
    public static let hardLock = Self(rawValue: 0x0008)

    static let known: Self = [.sqrlOnly, .hardLock]
}

public struct SQRLPrompt: Sendable, Equatable {
    public struct Button: Sendable, Equatable {
        public let title: String
        public let destination: URL?
    }

    public let message: String
    public let buttons: [Button]

    init(_ wireText: String, link: SQRLLink) throws {
        let parts = wireText.split(separator: "~", omittingEmptySubsequences: false)
        guard (1...3).contains(parts.count) else { throw SQRLError.invalidResponse }
        message = try Self.decodeText(parts[0])
        buttons = try parts.dropFirst().map { button in
            let fields = button.split(separator: ";", maxSplits: 1, omittingEmptySubsequences: false)
            let title = try Self.decodeText(fields[0])
            let destination = fields.count == 2 ? try link.nextEndpoint(String(fields[1])) : nil
            return Button(title: title, destination: destination)
        }
    }

    private static func decodeText(_ value: Substring) throws -> String {
        guard let bytes = decodeBase64URL(String(value)),
              let string = String(data: bytes, encoding: .utf8), !string.isEmpty else {
            throw SQRLError.invalidResponse
        }
        return string
    }
}

struct ServerReply: Sendable {
    let encoded: String
    let flags: SQRLTransactionFlags
    let nonce: String
    let queryPath: String
    let fields: [String: String]

    init(_ body: Data) throws {
        guard body.count <= maximumWireBodySize,
              let encoded = String(data: body, encoding: .ascii),
              let decoded = decodeBase64URL(encoded),
              let text = String(data: decoded, encoding: .utf8), text.hasSuffix("\r\n") else {
            throw SQRLError.invalidResponse
        }
        var lines = text.components(separatedBy: "\r\n")
        lines.removeLast()
        var fields = [String: String]()
        for line in lines {
            let fieldsInLine = line.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            guard fieldsInLine.count == 2, !fieldsInLine[0].isEmpty, !line.contains("\r"), !line.contains("\n"),
                  fields.updateValue(String(fieldsInLine[1]), forKey: String(fieldsInLine[0])) == nil else {
                throw SQRLError.invalidResponse
            }
        }
        guard let versions = fields["ver"], let hex = fields["tif"],
              let rawFlags = UInt64(hex, radix: 16), let nonce = fields["nut"], !nonce.isEmpty,
              nonce.utf8.allSatisfy(isBase64URLCharacter), let queryPath = fields["qry"] else {
            throw SQRLError.invalidResponse
        }
        let offeredVersions = versions.split(separator: ",")
        guard offeredVersions.contains(where: { entry in
            let bounds = entry.split(separator: "-", omittingEmptySubsequences: false)
            switch bounds.count {
            case 1: return Int(bounds[0]) == 1
            case 2: return Int(bounds[0]) == 1 && (Int(bounds[1]) ?? 0) >= 1
            default: return false
            }
        }) else { throw SQRLError.unsupportedVersion }
        let flags = SQRLTransactionFlags(rawValue: rawFlags)
        guard flags.subtracting(.known).isEmpty else { throw SQRLError.unknownTransactionFlags(rawFlags) }
        self.encoded = encoded
        self.flags = flags
        self.nonce = nonce
        self.queryPath = queryPath
        self.fields = fields
    }
}

let maximumWireBodySize = 64 * 1024

func base64URL(_ data: Data) -> String {
    data.base64EncodedString()
        .replacingOccurrences(of: "+", with: "-")
        .replacingOccurrences(of: "/", with: "_")
        .replacingOccurrences(of: "=", with: "")
}

func decodeBase64URL(_ value: String) -> Data? {
    guard value.utf8.allSatisfy(isBase64URLCharacter) else { return nil }
    let padding = (4 - value.utf8.count % 4) % 4
    guard padding != 3 else { return nil }
    let standard = value.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
    guard let data = Data(base64Encoded: standard + String(repeating: "=", count: padding)),
          base64URL(data) == value else { return nil }
    return data
}

private func isBase64URLCharacter(_ byte: UInt8) -> Bool {
    (65...90).contains(byte) || (97...122).contains(byte) || (48...57).contains(byte) || byte == 45 || byte == 95
}

func urlASCII(_ value: String) -> Bool {
    value.utf8.allSatisfy { (33...126).contains($0) && $0 != 92 }
}
