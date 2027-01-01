import CryptoKit
import Foundation

extension SQRLIdentity {
    /// Imports the checksummed Base56 transcription printed by SQRL clients.
    public init(paperIdentity: String) throws {
        let bytes = try PaperIdentity.decode(paperIdentity)
        try self.init(data: Data("sqrldata".utf8) + bytes)
    }

    /// Exports the rescue-code-protected identity as SQRL's checksummed Base56 transcription.
    public func paperIdentity() throws -> String {
        try PaperIdentity.encode(Data(serialized().dropFirst(8)))
    }
}

private enum PaperIdentity {
    private static let alphabet = Array("23456789ABCDEFGHJKLMNPQRSTUVWXYZabcdefghijkmnpqrstuvwxyz".utf8)
    private static let digits = Dictionary(uniqueKeysWithValues: alphabet.enumerated().map { ($1, $0) })
    private static let digitsPerLine = 19

    static func encode(_ data: Data) throws -> String {
        guard data.count <= 1024 else { throw SQRLError.unsupportedIdentityParameters }
        var value = Array(data)
        let length = encodedLength(for: value.count)
        var encoded = [UInt8]()
        for _ in 0..<length {
            var remainder = 0
            for position in value.indices.reversed() {
                let dividend = remainder * 256 + Int(value[position])
                value[position] = UInt8(dividend / 56)
                remainder = dividend % 56
            }
            encoded.append(alphabet[remainder])
        }

        return stride(from: 0, to: encoded.count, by: digitsPerLine).enumerated().map { line, offset in
            var row = Array(encoded[offset..<min(encoded.count, offset + digitsPerLine)])
            row.append(checksum(row, line: line))
            return stride(from: 0, to: row.count, by: 4).map { start in
                String(decoding: row[start..<min(row.count, start + 4)], as: UTF8.self)
            }.joined(separator: " ")
        }.joined(separator: "\n")
    }

    static func decode(_ text: String) throws -> Data {
        guard text.utf8.count <= 4096 else { throw SQRLError.invalidIdentity }
        let bytes = text.utf8.filter { ![UInt8(9), 10, 13, 32].contains($0) }
        var payload = [Int]()
        for (line, offset) in stride(from: 0, to: bytes.count, by: digitsPerLine + 1).enumerated() {
            let end = min(bytes.count, offset + digitsPerLine + 1)
            guard end - offset >= 2, line <= UInt8.max else { throw SQRLError.invalidIdentity }
            let row = Array(bytes[offset..<(end - 1)])
            guard checksum(row, line: line) == bytes[end - 1] else { throw SQRLError.invalidIdentity }
            for byte in row {
                guard let digit = digits[byte] else { throw SQRLError.invalidIdentity }
                payload.append(digit)
            }
        }
        let byteCount = Int(Double(payload.count) * log2(56) / 8)
        guard (4...1024).contains(byteCount), encodedLength(for: byteCount) == payload.count else {
            throw SQRLError.invalidIdentity
        }
        var value = [UInt8](repeating: 0, count: byteCount)
        for digit in payload.reversed() {
            var carry = digit
            for index in value.indices {
                let product = Int(value[index]) * 56 + carry
                value[index] = UInt8(truncatingIfNeeded: product)
                carry = product / 256
            }
            guard carry == 0 else { throw SQRLError.invalidIdentity }
        }
        return Data(value)
    }

    private static func checksum(_ bytes: [UInt8], line: Int) -> UInt8 {
        let hash = SHA256.hash(data: bytes + [UInt8(line)])
        let remainder = Array(hash).reversed().reduce(0) { ($0 * 256 + Int($1)) % 56 }
        return alphabet[remainder]
    }

    private static func encodedLength(for byteCount: Int) -> Int {
        Int(ceil(Double(byteCount) * 8 / log2(56)))
    }
}
