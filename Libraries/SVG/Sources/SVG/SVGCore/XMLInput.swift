import Foundation

/// Normalizes the input before handing it to Foundation's XML parser.
/// The retained DTD grammar permits only bounded, non-recursive literal entities.
enum SVGXMLInput {
    private static let declarationPattern = try! NSRegularExpression(
        pattern: #"^<\?xml[ \t\r\n]+version[ \t\r\n]*=[ \t\r\n]*(['"])1\.[0-9]+\1"#
            + #"(?:[ \t\r\n]+encoding[ \t\r\n]*=[ \t\r\n]*(['"])([A-Za-z][A-Za-z0-9._-]*)\2)?"#
            + #"(?:[ \t\r\n]+standalone[ \t\r\n]*=[ \t\r\n]*(['"])(?:yes|no)\4)?[ \t\r\n]*\?>$"#
    )
    private static let doctype = Data("<!DOCTYPE".utf8)
    private static let entity = Data("<!ENTITY".utf8)

    static func prepare(_ data: Data, limits: SVGLimits, textIDs: inout Set<String>) throws -> Data {
        guard data.count <= limits.inputBytes else { throw SVGError.limitExceeded }
        let utf8 = try normalizedUTF8(data, limit: limits.inputBytes)
        if utf8.range(of: doctype) != nil {
            var prolog = LiteralEntityProlog(bytes: Array(utf8))
            return try prolog.sanitized(limits: limits, textIDs: &textIDs)
        }
        guard utf8.range(of: entity) == nil else { throw SVGError.invalidDocument }
        return utf8
    }

    private static func normalizedUTF8(_ data: Data, limit: Int) throws -> Data {
        guard !data.contains(0) else { throw SVGError.invalidDocument }
        let hasBOM = data.starts(with: [0xEF, 0xBB, 0xBF])
        let bytes = hasBOM ? data.dropFirst(3) : data
        if bytes.starts(with: "<?xml".utf8), let next = bytes.dropFirst(5).first, xmlSpace(next) {
            guard let end = bytes.prefix(4096).range(of: Data("?>".utf8))?.upperBound,
                  let header = String(data: bytes[..<end], encoding: .ascii) else {
                throw SVGError.invalidDocument
            }
            let declaration = NSRange(header.startIndex..., in: header)
            guard let match = declarationPattern.firstMatch(in: header, range: declaration) else {
                throw SVGError.invalidDocument
            }
            if let range = Range(match.range(at: 3), in: header) {
                switch header[range].lowercased() {
                case "utf-8": break
                case "us-ascii":
                    guard bytes.allSatisfy({ $0 < 128 }) else { throw SVGError.invalidDocument }
                case "windows-1251", "iso-8859-1":
                    let encoding: String.Encoding = header[range].lowercased() == "iso-8859-1" ? .isoLatin1 : .windowsCP1251
                    guard !hasBOM, let body = String(data: bytes[end...], encoding: encoding) else {
                        throw SVGError.invalidDocument
                    }
                    var declaration = header
                    declaration.replaceSubrange(range, with: "UTF-8")
                    guard body.utf8.count <= limit - declaration.utf8.count else { throw SVGError.limitExceeded }
                    var result = Data(declaration.utf8)
                    result.append(contentsOf: body.utf8)
                    return result
                default:
                    throw SVGError.invalidDocument
                }
            }
        }
        guard String(data: bytes, encoding: .utf8) != nil else { throw SVGError.invalidDocument }
        return bytes
    }
}

private func xmlSpace(_ byte: UInt8) -> Bool {
    byte == 32 || byte == 9 || byte == 10 || byte == 13
}

private struct LiteralEntityProlog {
    let bytes: [UInt8]
    private var offset = 0

    init(bytes: [UInt8]) { self.bytes = bytes }

    mutating func sanitized(limits: SVGLimits, textIDs: inout Set<String>) throws -> Data {
        if take("<?xml"), offset < bytes.count, xmlSpace(bytes[offset]) {
            try scan(through: "?>")
        } else {
            offset = 0
        }
        try skipTrivia()
        while take("<?xml-stylesheet") {
            guard whitespace() else { throw SVGError.invalidDocument }
            try scan(through: "?>")
            try skipTrivia()
        }
        let start = offset
        guard take("<!DOCTYPE"), whitespace(), let root = name(),
              root.split(separator: ":").last == "svg" else { throw SVGError.invalidDocument }
        let separated = whitespace()
        // Preserve local declarations in legacy SVGs while discarding the
        // external identifier. Foundation only receives the internal subset.
        var svgPublicID = false
        if separated, take("PUBLIC") {
            guard whitespace() else { throw SVGError.invalidDocument }
            let identifier = String(decoding: try literal(), as: UTF8.self)
            svgPublicID = ["-//W3C//DTD SVG 1.0//EN", "-//W3C//DTD SVG 1.1//EN"].contains(identifier)
            guard whitespace() else { throw SVGError.invalidDocument }
            _ = try literal()
        } else if separated, take("SYSTEM") {
            guard whitespace() else { throw SVGError.invalidDocument }
            _ = try literal()
        }
        _ = whitespace()
        let subset = take("[")
        guard subset || svgPublicID else { throw SVGError.invalidDocument }
        var declarations = Data()
        var entities: [String: Int] = [:]
        while subset {
            try Task.checkCancellation()
            try skipTrivia()
            if take("]") { break }
            // Consume only an explicit id ID declaration. No defaults, schema
            // loading or DTD attribute processing is forwarded to XMLParser.
            if take("<!ATTLIST") {
                guard whitespace(), let element = name(), whitespace(), take("id"), whitespace(),
                      take("ID"), whitespace(), take("#REQUIRED") || take("#IMPLIED") else {
                    throw SVGError.invalidDocument
                }
                _ = whitespace()
                guard take(">"), textIDs.insert(element).inserted else { throw SVGError.invalidDocument }
                guard entities.count + textIDs.count <= min(256, limits.visits) else { throw SVGError.limitExceeded }
                continue
            }
            guard take("<!ENTITY"), whitespace(), let key = name(), whitespace(),
                  !["amp", "lt", "gt", "apos", "quot"].contains(key), entities[key] == nil else {
                throw SVGError.invalidDocument
            }
            guard entities.count + textIDs.count < min(limits.visits, 256) else { throw SVGError.limitExceeded }
            let literalStart = offset
            let value = try literal()
            // No parameter, nested, or encoded entity references. This makes
            // expansion cost additive and prevents a declaration from creating
            // another declaration or a processing instruction as markup.
            guard !value.contains(38), !value.contains(37),
                  Data(value).range(of: Data("<!".utf8)) == nil,
                  Data(value).range(of: Data("<?".utf8)) == nil else { throw SVGError.invalidDocument }
            let literalEnd = offset
            _ = whitespace()
            guard take(">") else { throw SVGError.invalidDocument }
            entities[key] = value.count
            declarations.append(contentsOf: "<!ENTITY \(key) ".utf8)
            declarations.append(contentsOf: bytes[literalStart..<literalEnd])
            declarations.append(contentsOf: ">".utf8)
        }
        _ = whitespace()
        guard !subset || !entities.isEmpty || !textIDs.isEmpty, take(">") else { throw SVGError.invalidDocument }
        let prolog = Data(bytes[..<start])
        let body = Data(bytes[offset...])
        let forbidden = [Data("<!DOCTYPE".utf8), Data("<!ENTITY".utf8)]
        guard forbidden.allSatisfy({ prolog.range(of: $0) == nil && body.range(of: $0) == nil })
        else { throw SVGError.invalidDocument }

        var sanitized = prolog
        if entities.isEmpty {
            sanitized.append(body)
            return sanitized
        }
        sanitized.append(contentsOf: "<!DOCTYPE \(root) [".utf8)
        sanitized.append(declarations)
        sanitized.append(contentsOf: "]>".utf8)
        guard body.count <= limits.inputBytes - sanitized.count else { throw SVGError.limitExceeded }
        sanitized.append(body)

        var remainingBytes = limits.inputBytes - sanitized.count
        var remainingReferences = limits.visits
        while offset < bytes.count {
            if offset.isMultiple(of: 4096) { try Task.checkCancellation() }
            if bytes[offset] == 38 {
                offset += 1
                if let key = name(), take(";"), let length = entities[key] {
                    // Counting all occurrences (including inert text) is an
                    // upper bound that needs no second XML tokenizer.
                    guard remainingReferences > 0, length <= remainingBytes else { throw SVGError.limitExceeded }
                    remainingReferences -= 1
                    remainingBytes -= length
                }
            } else {
                offset += 1
            }
        }
        return sanitized
    }

    private mutating func skipTrivia() throws {
        while true {
            _ = whitespace()
            guard take("<!--") else { return }
            try scan(through: "--")
            guard take(">") else { throw SVGError.invalidDocument }
        }
    }

    private mutating func scan(through terminator: String) throws {
        while offset < bytes.count {
            if offset.isMultiple(of: 4096) { try Task.checkCancellation() }
            if take(terminator) { return }
            offset += 1
        }
        throw SVGError.invalidDocument
    }

    private mutating func take(_ token: String) -> Bool {
        let length = token.utf8.count
        guard length <= bytes.count - offset, bytes[offset..<(offset + length)].elementsEqual(token.utf8)
        else { return false }
        offset += length
        return true
    }

    private mutating func whitespace() -> Bool {
        let start = offset
        while offset < bytes.count, xmlSpace(bytes[offset]) { offset += 1 }
        return start != offset
    }

    private mutating func name() -> String? {
        func initial(_ byte: UInt8) -> Bool {
            (65...90).contains(byte) || (97...122).contains(byte) || byte == 95 || byte == 58
        }
        guard offset < bytes.count, initial(bytes[offset]) else { return nil }
        let start = offset
        offset += 1
        while offset < bytes.count {
            let byte = bytes[offset]
            guard initial(byte) || (48...57).contains(byte) || byte == 45 || byte == 46 else { break }
            offset += 1
            if offset - start > 128 { return nil }
        }
        return String(decoding: bytes[start..<offset], as: UTF8.self)
    }

    private mutating func literal() throws -> ArraySlice<UInt8> {
        guard offset < bytes.count, bytes[offset] == 34 || bytes[offset] == 39 else {
            throw SVGError.invalidDocument
        }
        let quote = bytes[offset]
        offset += 1
        let start = offset
        while offset < bytes.count, bytes[offset] != quote {
            if offset.isMultiple(of: 4096) { try Task.checkCancellation() }
            offset += 1
        }
        guard offset < bytes.count else { throw SVGError.invalidDocument }
        let value = bytes[start..<offset]
        offset += 1
        return value
    }
}
