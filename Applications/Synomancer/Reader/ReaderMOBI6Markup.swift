import Foundation

/// Indexes Mobipocket markup before decoding. Page delimiters and filepos point
/// into the assembled, decompressed byte stream, not into its Unicode text.
enum ReaderMOBI6Markup {
    struct Anchor: Sendable {
        let filepos: String
        let byte: Int

        var id: String { "filepos" + filepos }
    }

    struct Index {
        var breaks: [Range<Int>] = []
        var readableSections: [Bool] = []
        var anchors: [Anchor] = []
        var contents: String?
    }

    private struct Tag {
        let name: String
        let range: Range<Int>
        let closing: Bool
        let opaque: Bool
        let attributes: [String: String]
    }

    static func index(_ data: Data, encoding: ReaderKindleFile.Encoding) throws -> Index {
        try data.withUnsafeBytes { raw in
            let bytes = raw.bindMemory(to: UInt8.self)
            var scanner = Scanner(bytes: bytes, links: true)
            var index = Index()
            var seen: Set<String> = []
            var requested: [(filepos: String, byte: Int)] = []
            var previousEnd = 0
            var insideHead = false
            var hasVisibleContent = false
            while let tag = try scanner.next() {
                if !insideHead, !hasVisibleContent {
                    hasVisibleContent = bytes[previousEnd..<tag.range.lowerBound].contains { $0 > 32 }
                }
                previousEnd = tag.range.upperBound
                if tag.name == "head" { insideHead = !tag.closing }
                guard !tag.closing, !tag.opaque else { continue }
                if tag.name == "mbp:pagebreak" || tag.name == "pagebreak" {
                    guard index.breaks.count < 20_000 else { throw ReaderFailure.publicationResourceLimit }
                    index.breaks.append(tag.range)
                    index.readableSections.append(hasVisibleContent)
                    hasVisibleContent = false
                }
                if !insideHead, tag.name == "img" || tag.name == "image" { hasVisibleContent = true }
                guard let filepos = filepos(tag.attributes), let byte = decimal(filepos), byte < bytes.count else { continue }
                if tag.name == "reference", index.contents == nil,
                   tag.attributes["type"]?.lowercased().split(whereSeparator: \.isWhitespace).contains("toc") == true {
                    index.contents = filepos
                }
                if seen.insert(filepos).inserted {
                    guard requested.count < 100_000 else { throw ReaderFailure.publicationResourceLimit }
                    requested.append((filepos, byte))
                }
            }
            if !insideHead, !hasVisibleContent {
                hasVisibleContent = bytes[previousEnd..<bytes.count].contains { $0 > 32 }
            }
            index.readableSections.append(hasVisibleContent)
            guard !requested.isEmpty else { return index }

            // An author can reference a tag boundary, text, or an offset inside
            // an opening tag. Move the latter to the start of the same tag.
            scanner = Scanner(bytes: bytes, links: false)
            var tag = try scanner.next()
            for (filepos, byte) in requested.sorted(by: { $0.byte < $1.byte }) {
                try Task.checkCancellation()
                while let current = tag, current.range.upperBound <= byte { tag = try scanner.next() }
                let position: Int
                if let tag, tag.range.contains(byte) {
                    guard !tag.opaque else { continue }
                    position = tag.closing ? tag.range.upperBound : tag.range.lowerBound
                } else {
                    position = entityEnd(containing: byte, in: bytes) ?? byte
                }
                guard position < bytes.count, encoding != .utf8 || bytes[position] & 0xC0 != 0x80 else { continue }
                index.anchors.append(Anchor(filepos: filepos, byte: position))
            }
            index.anchors.sort { $0.byte < $1.byte }
            return index
        }
    }

    static func filepos(_ attributes: [String: String]) -> String? {
        if let direct = attributes["filepos"] { return direct }
        guard let href = attributes["href"], href.lowercased().hasPrefix("filepos:") else { return nil }
        return String(href.dropFirst("filepos:".count))
    }

    static func decimal(_ value: String) -> Int? {
        guard !value.isEmpty, value.utf8.count <= 12, value.utf8.allSatisfy({ (48...57).contains($0) }) else { return nil }
        return Int(value)
    }

    private static func entityEnd(containing byte: Int, in bytes: UnsafeBufferPointer<UInt8>) -> Int? {
        func entityCharacter(_ value: UInt8) -> Bool {
            (48...57).contains(value) || (65...90).contains(value) || (97...122).contains(value) || value == 35
        }
        var start = byte
        while start > max(0, byte - 33), entityCharacter(bytes[start - 1]) { start -= 1 }
        guard start > 0, bytes[start - 1] == 38 else { return nil }
        var end = byte
        while end < min(bytes.count, start + 33), entityCharacter(bytes[end]) { end += 1 }
        return end < bytes.count && end > start && bytes[end] == 59 ? end + 1 : nil
    }

    private struct Scanner {
        let bytes: UnsafeBufferPointer<UInt8>
        let links: Bool
        private var cursor = 0
        private var nextCancellationCheck = 0

        init(bytes: UnsafeBufferPointer<UInt8>, links: Bool) {
            self.bytes = bytes
            self.links = links
        }

        mutating func next() throws -> Tag? {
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
                    cursor = try find("]]>", from: start + 9).map { $0 + 3 } ?? bytes.count
                    return Tag(name: "", range: start..<cursor, closing: false, opaque: true, attributes: [:])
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
                    return Tag(name: name, range: start..<cursor, closing: false, opaque: true, attributes: [:])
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
}
