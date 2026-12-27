import Foundation

package enum PDFObjectError: Error { case invalid, unsupported, limit, protectedDocument }

// Adapted from ReaderPDFTextLayer. Keep source slices with each parsed
// value so unknown entries survive edits, including compressed objects.
package struct PDFObjectReference: Hashable, Sendable {
    let number: Int
    let generation: Int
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

    let range: Range<Int>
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

    mutating func value(depth: Int = 0) throws -> PDFValue {
        skipWhitespace()
        remaining -= 1
        guard remaining >= 0, depth < 64, cursor < bytes.count else { throw PDFObjectError.invalid }
        let start = cursor
        let kind: PDFValue.Kind
        if consume([60, 60]) {
            var values: [String: PDFValue] = [:]
            while true {
                skipWhitespace()
                if consume([62, 62]) { break }
                let key = try name()
                guard values[key] == nil else { throw PDFObjectError.invalid }
                values[key] = try value(depth: depth + 1)
            }
            kind = .dictionary(values)
        } else if consume([91]) {
            var values: [PDFValue] = []
            while true {
                skipWhitespace()
                if consume([93]) { break }
                values.append(try value(depth: depth + 1))
            }
            kind = .array(values)
        } else if bytes[cursor] == 47 {
            kind = .name(try name())
        } else if consume([40]) {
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
        } else if consume([60]) {
            while cursor < bytes.count && bytes[cursor] != 62 { cursor += 1 }
            guard consume([62]) else { throw PDFObjectError.invalid }
            kind = .scalar
        } else {
            let first = try token()
            if let number = Int(first) {
                let saved = cursor
                if number > 0, let next = try? token(), let generation = Int(next),
                    (0...65_535).contains(generation), (try? token()) == "R"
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

    private mutating func name() throws -> String {
        guard consume([47]) else { throw PDFObjectError.invalid }
        let start = cursor
        while cursor < bytes.count, !Self.delimiter(bytes[cursor]) {
            guard cursor - start < 1024 else { throw PDFObjectError.invalid }
            cursor += 1
        }
        guard cursor > start, cursor - start <= 1024 else { throw PDFObjectError.invalid }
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
        guard let text = String(bytes: key, encoding: .utf8) else { throw PDFObjectError.invalid }
        return text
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

    private mutating func consume(_ token: [UInt8]) -> Bool {
        guard cursor + token.count <= bytes.count, bytes[cursor..<(cursor + token.count)].elementsEqual(token)
        else { return false }
        cursor += token.count
        return true
    }

    private static func whitespace(_ byte: UInt8) -> Bool {
        byte == 0 || byte == 9 || byte == 10 || byte == 12 || byte == 13 || byte == 32
    }

    private static func delimiter(_ byte: UInt8) -> Bool {
        whitespace(byte) || [37, 40, 41, 47, 60, 62, 91, 93, 123, 125].contains(byte)
    }
}
