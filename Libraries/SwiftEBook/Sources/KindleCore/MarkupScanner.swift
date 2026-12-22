import Foundation

/// Locates markup and verbatim text in the input byte stream without rewriting it.
public struct MarkupScanner {
    public struct Tag {
        public let name: String
        public let range: Range<Int>
        public let closing: Bool
        public let opaque: Bool
        public let attributes: [String: String]
        public var verbatimText: Range<Int>? = nil
    }

    public let bytes: UnsafeBufferPointer<UInt8>
    public let links: Bool
    private var cursor = 0
    private var nextCancellationCheck = 0

    public init(bytes: UnsafeBufferPointer<UInt8>, links: Bool) {
        self.bytes = bytes
        self.links = links
    }

    public mutating func next() throws -> Tag? {
        while cursor < bytes.count {
            try checkCancellation()
            let start = cursor
            cursor += 1
            guard bytes[start] == 60 else { continue }
            if matches("<!--", at: start) {
                cursor = try find("-->", from: start + 4).map { $0 + 3 } ?? bytes.count
                return Tag(name: "", range: start..<cursor, closing: false, opaque: true, attributes: [:])
            }
            if matches("<![CDATA[", at: start) {
                let content = start + 9
                let end = try find("]]>", from: content)
                cursor = end.map { $0 + 3 } ?? bytes.count
                return Tag(name: "", range: start..<cursor, closing: false, opaque: true, attributes: [:],
                           verbatimText: content..<(end ?? bytes.count))
            }
            if matches("<!", at: start) || matches("<?", at: start) {
                cursor = try tagEnd(startingAt: start + 2) ?? bytes.count
                return Tag(name: "", range: start..<cursor, closing: false, opaque: true, attributes: [:])
            }
            skipWhitespace()
            let closing = cursor < bytes.count && bytes[cursor] == 47
            if closing { cursor += 1; skipWhitespace() }
            let nameStart = cursor
            guard nameStart < bytes.count, Self.isLetter(bytes[nameStart]) else { continue }
            while cursor < bytes.count, Self.isNameByte(bytes[cursor]) { cursor += 1 }
            let name = cursor - nameStart <= 24 ? String(decoding: bytes[nameStart..<cursor], as: UTF8.self).lowercased() : ""
            let body = cursor
            guard let end = try tagEnd(startingAt: body) else {
                return Tag(name: "", range: start..<cursor, closing: false, opaque: true, attributes: [:])
            }
            if !closing, ["script", "style", "textarea", "title"].contains(name) {
                cursor = try find("</" + name, from: end, closing: true) ?? bytes.count
                return Tag(name: name, range: start..<cursor, closing: false, opaque: true, attributes: [:],
                           verbatimText: end..<cursor)
            }
            let attributes = links && !closing && (name == "a" || name == "reference")
                ? self.attributes(in: body..<(end - 1)) : [:]
            return Tag(name: name, range: start..<end, closing: closing, opaque: false, attributes: attributes)
        }
        return nil
    }

    private mutating func skipWhitespace() {
        while cursor < bytes.count, Self.isWhitespace(bytes[cursor]) { cursor += 1 }
    }

    private mutating func tagEnd(startingAt index: Int) throws -> Int? {
        cursor = index
        var quote: UInt8?
        while cursor < bytes.count {
            try checkCancellation()
            let byte = bytes[cursor]
            cursor += 1
            if let active = quote {
                if byte == active { quote = nil }
            } else if byte == 34 || byte == 39 {
                quote = byte
            } else if byte == 62 {
                return cursor
            } else if byte == 60 {
                cursor -= 1
                return nil
            }
        }
        return nil
    }

    private func attributes(in range: Range<Int>) -> [String: String] {
        var result: [String: String] = [:]
        var index = range.lowerBound
        while index < range.upperBound {
            let start = index
            while index < range.upperBound, Self.isNameByte(bytes[index]) { index += 1 }
            if index == start { index += 1; continue }
            let name = index - start <= 7 ? String(decoding: bytes[start..<index], as: UTF8.self).lowercased() : ""
            while index < range.upperBound, Self.isWhitespace(bytes[index]) { index += 1 }
            guard index < range.upperBound, bytes[index] == 61 else { continue }
            index += 1
            while index < range.upperBound, Self.isWhitespace(bytes[index]) { index += 1 }
            guard index < range.upperBound else { break }
            let quote: UInt8? = [34, 39].contains(bytes[index]) ? bytes[index] : nil
            if quote != nil { index += 1 }
            let value = index
            while index < range.upperBound, quote.map({ bytes[index] != $0 }) ?? !Self.isWhitespace(bytes[index]) {
                index += 1
            }
            if index - value <= 128, name == "filepos" || name == "href" || name == "type" {
                result[name] = String(decoding: bytes[value..<index], as: UTF8.self)
            }
            if quote != nil, index < range.upperBound { index += 1 }
        }
        return result
    }

    private mutating func find(_ pattern: String, from start: Int, closing: Bool = false) throws -> Int? {
        let key = Array(pattern.utf8)
        cursor = start
        while cursor <= bytes.count - key.count {
            try checkCancellation()
            let end = cursor + key.count
            if bytes[cursor] == key[0], zip(bytes[cursor..<end], key).allSatisfy({ Self.lowercase($0) == $1 }),
               !closing || end == bytes.count || bytes[end] == 62 || Self.isWhitespace(bytes[end]) {
                return cursor
            }
            cursor += 1
        }
        return nil
    }

    private func matches(_ pattern: String, at start: Int) -> Bool {
        let key = pattern.utf8
        return key.count <= bytes.count - start && bytes[start..<(start + key.count)].elementsEqual(key)
    }

    private mutating func checkCancellation() throws {
        if cursor >= nextCancellationCheck {
            try Task.checkCancellation()
            nextCancellationCheck = cursor + 16 * 1024
        }
    }

    private static func isWhitespace(_ byte: UInt8) -> Bool { (9...13).contains(byte) || byte == 32 }
    private static func lowercase(_ byte: UInt8) -> UInt8 { (65...90).contains(byte) ? byte + 32 : byte }
    private static func isLetter(_ byte: UInt8) -> Bool { (97...122).contains(lowercase(byte)) }
    private static func isNameByte(_ byte: UInt8) -> Bool {
        isLetter(byte) || (48...57).contains(byte) || byte == 45 || byte == 58 || byte == 95
    }
}
