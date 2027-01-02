import CoreFoundation
import Foundation

package enum PDFObjectError: Error { case invalid, unsupported, limit, protectedDocument }

// Adapted from ReaderPDFTextLayer. Keep source slices with each parsed
// value so unknown entries survive edits, including compressed objects.
package struct PDFObjectReference: Hashable, Sendable {
    let number: Int
    let generation: Int
    package var value: PDFValue {
        let bytes = Data(token.utf8)
        return PDFValue(bytes: bytes, range: bytes.indices, kind: .reference(self))
    }
    package var token: String { "\(number) \(generation) R" }
}

package struct PDFValue: Sendable {
    let bytes: Data
    package var raw: Data { Data(bytes[range]) }
    package indirect enum Kind: Sendable {
        case integer(Int)
        case reference(PDFObjectReference)
        case name(String)
        case dictionary([String: PDFValue])
        case array([PDFValue])
        case scalar
    }

    // Inspect the token after the dictionary without allocating the stream.
    // encodedStream validates its length, location and terminators on access.
    package var isStream: Bool {
        guard dictionary != nil else { return false }
        var scanner = PDFScanner(bytes: bytes, cursor: range.upperBound)
        return (try? scanner.token()) == "stream"
    }

    package let range: Range<Int>
    package let kind: Kind
}

struct PDFScanner {
    let bytes: Data
    var cursor = 0
    var remaining = 250_000
    mutating func token() throws -> String {
        skipWhitespace()
        let start = cursor
        while cursor < bytes.count, !Self.delimiter(bytes[cursor]) {
            guard cursor - start < 1024 else { throw PDFObjectError.invalid }
            cursor += 1
        }
        guard cursor > start, cursor - start <= 1024 else { throw PDFObjectError.invalid }
        return String(decoding: bytes[start..<cursor], as: UTF8.self)
    }

    mutating func value(depth: Int = 0, legacyFontName: Bool = false) throws -> PDFValue {
        skipWhitespace()
        remaining -= 1
        guard remaining >= 0, depth < 64, cursor < bytes.count else { throw PDFObjectError.invalid }
        let start = cursor
        let kind: PDFValue.Kind
        if consume(60, 60) {
            var values: [String: PDFValue] = [:]
            while true {
                skipWhitespace()
                if consume(62, 62) { break }
                let key = try name()
                guard values[key] == nil else { throw PDFObjectError.invalid }
                values[key] = try value(depth: depth + 1, legacyFontName: key == "BaseFont" || key == "FontName")
            }
            kind = .dictionary(values)
        } else if consume(91) {
            var values: [PDFValue] = []
            while true {
                skipWhitespace()
                if consume(93) { break }
                values.append(try value(depth: depth + 1))
            }
            kind = .array(values)
        } else if bytes[cursor] == 47 {
            kind = .name(try name(legacyFontName: legacyFontName))
        } else if consume(40) {
            var level = 1
            while level > 0, cursor < bytes.count {
                let byte = bytes[cursor]
                cursor += 1
                switch byte {
                case 40: level += 1
                case 41: level -= 1
                case 92: cursor = min(cursor + 1, bytes.count)
                default: break
                }
            }
            guard level == 0 else { throw PDFObjectError.invalid }
            kind = .scalar
        } else if consume(60) {
            while cursor < bytes.count && bytes[cursor] != 62 { cursor += 1 }
            guard consume(62) else { throw PDFObjectError.invalid }
            kind = .scalar
        } else {
            let first = try token()
            if let number = Int(first) {
                let saved = cursor
                if number > 0, let generation = referenceGeneration()
                {
                    kind = .reference(PDFObjectReference(number: number, generation: generation))
                } else {
                    cursor = saved
                    kind = .integer(number)
                }
            } else {
                guard
                    ["true", "false", "null"].contains(first)
                        || (Double(first)?.isFinite == true
                            && first.utf8.allSatisfy({ (48...57).contains($0) || [43, 45, 46].contains($0) }))
                else {
                    throw PDFObjectError.invalid
                }
                kind = .scalar
            }
        }
        return PDFValue(bytes: bytes, range: start..<cursor, kind: kind)
    }

    // Peek before tokenizing a generation number or marker. Most integers
    // inside arrays and dictionaries do not begin an indirect reference.
    private mutating func referenceGeneration() -> Int? {
        skipWhitespace()
        guard cursor < bytes.count else { return nil }
        let first = bytes[cursor]
        guard (48...57).contains(first) || first == 43 || first == 45,
              let token = try? token(), let generation = Int(token),
              (0...65_535).contains(generation) else { return nil }
        skipWhitespace()
        guard cursor < bytes.count, bytes[cursor] == 82,
              cursor + 1 == bytes.count || Self.delimiter(bytes[cursor + 1]) else { return nil }
        cursor += 1
        return generation
    }

    private static let gbk = String.Encoding(rawValue:
        CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(CFStringEncodings.GBK_95.rawValue)))

    private static func decodeName(_ bytes: some Collection<UInt8>, legacyFontName: Bool) throws -> String {
        if let text = String(bytes: bytes, encoding: .utf8) { return text }
        // Some older PDF producers wrote the Windows font name in code page 936.
        if legacyFontName, let text = String(bytes: bytes, encoding: gbk) { return text }
        throw PDFObjectError.invalid
    }

    private mutating func name(legacyFontName: Bool = false) throws -> String {
        guard consume(47) else { throw PDFObjectError.invalid }
        let start = cursor
        var escaped = false
        while cursor < bytes.count, !Self.delimiter(bytes[cursor]) {
            guard cursor - start < 1024 else { throw PDFObjectError.invalid }
            if bytes[cursor] == 35 { escaped = true }
            cursor += 1
        }
        guard cursor > start, cursor - start <= 1024 else { throw PDFObjectError.invalid }
        if !escaped {
            return try Self.decodeName(bytes[start..<cursor], legacyFontName: legacyFontName)
        }
        var key = [UInt8]()
        var i = start
        while i < cursor {
            if bytes[i] == 35 {
                guard i + 2 < cursor, let b = UInt8(String(decoding: bytes[i + 1...i + 2], as: UTF8.self), radix: 16),
                    b != 0
                else { throw PDFObjectError.invalid }
                key.append(b)
                i += 3
            } else {
                key.append(bytes[i])
                i += 1
            }
        }
        return try Self.decodeName(key, legacyFontName: legacyFontName)
    }

    private mutating func skipWhitespace() {
        while cursor < bytes.count {
            if Self.whitespace(bytes[cursor]) {
                cursor += 1
            } else if bytes[cursor] == 37 {
                while cursor < bytes.count && bytes[cursor] != 10 && bytes[cursor] != 13 { cursor += 1 }
            } else {
                break
            }
        }
    }

    private mutating func consume(_ first: UInt8, _ second: UInt8? = nil) -> Bool {
        guard cursor < bytes.count, bytes[cursor] == first else { return false }
        if let second {
            guard cursor + 1 < bytes.count, bytes[cursor + 1] == second else { return false }
            cursor += 2
        } else {
            cursor += 1
        }
        return true
    }

    private static func whitespace(_ byte: UInt8) -> Bool {
        byte == 0 || byte == 9 || byte == 10 || byte == 12 || byte == 13 || byte == 32
    }

    private static func delimiter(_ byte: UInt8) -> Bool {
        switch byte {
        case 37, 40, 41, 47, 60, 62, 91, 93, 123, 125: true
        default: whitespace(byte)
        }
    }
}

extension PDFValue {
    /// Destination names are byte strings. Literal and hexadecimal notation
    /// can denote the same entry, including PDF octal escapes.
    package func stringBytes(limit: Int = 65536) throws -> Data {
        guard range.count <= limit else { throw PDFObjectError.limit }
        let raw = Array(self.raw)
        guard raw.count >= 2 else { throw PDFObjectError.invalid }
        var result = Data()
        if raw.first == 60, raw.last == 62 {
            var high: UInt8?
            for c in raw.dropFirst().dropLast() where ![0, 9, 10, 12, 13, 32].contains(c) {
                guard let digit = UInt8(String(UnicodeScalar(c)), radix: 16) else { throw PDFObjectError.invalid }
                if let h = high { result.append(h | digit); high = nil }
                else { high = digit << 4 }
            }
            if let high { result.append(high) }
            return result
        }
        guard raw.first == 40, raw.last == 41 else { throw PDFObjectError.invalid }
        var i = 1
        while i < raw.count - 1 {
            let c = raw[i]
            i += 1
            if c == 13 {
                if raw[i] == 10 { i += 1 }
                result.append(10)
            } else if c == 92 {
                guard i < raw.count - 1 else { throw PDFObjectError.invalid }
                let next = raw[i]
                i += 1
                switch next {
                case 10: continue
                case 13: if raw[i] == 10 { i += 1 }
                case 48...55:
                    var byte = next - 48
                    for _ in 0..<2 {
                        guard (48...55).contains(raw[i]) else { break }
                        byte = (byte << 3) | (raw[i] - 48)
                        i += 1
                    }
                    result.append(byte)
                default:
                    let escapes: [UInt8: UInt8] = [110: 10, 114: 13, 116: 9, 98: 8, 102: 12]
                    result.append(escapes[next] ?? next)
                }
            } else { result.append(c) }
        }
        return result
    }
}
