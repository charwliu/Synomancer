import Foundation

@_spi(Parsing) extension CSSSyntax {
    public struct Declaration: Sendable {
        public let name: String
        public let value: String
        public let important: Bool
        let offset: Int
    }

    // Replace comments outside strings with the same number of UTF-8 bytes.
    public static func withoutComments(_ text: String) -> String {
        guard text.contains("/*") else { return text }
        var bytes = Array(text.utf8)
        var quote: UInt8?
        var i = 0
        while i < bytes.count {
            let c = bytes[i]
            if c == 92 { i += 2; continue }
            if let active = quote {
                if c == active { quote = nil }
            } else if c == 34 || c == 39 {
                quote = c
            } else if c == 47, i + 1 < bytes.count, bytes[i+1] == 42 {
                let start = i
                i += 2
                while i + 1 < bytes.count && !(bytes[i] == 42 && bytes[i+1] == 47) { i += 1 }
                i = min(i + 2, bytes.count)
                for index in start..<i { bytes[index] = 32 }
                continue
            }
            i += 1
        }
        return String(decoding: bytes, as: UTF8.self)
    }

    static func escape(_ text: Substring, at i: inout String.Index) -> Character? {
        text.formIndex(after: &i)
        guard i < text.endIndex, !text[i].isNewline else { return nil }
        let start = i
        while i < text.endIndex, text[i].isASCII, text[i].isHexDigit, text.distance(from: start, to: i) < 6 {
            text.formIndex(after: &i)
        }
        if i == start {
            defer { text.formIndex(after: &i) }
            return text[i]
        }
        let number = UInt32(text[start..<i], radix: 16) ?? 0
        if i < text.endIndex, isCSSWhitespace(text[i]) { text.formIndex(after: &i) }
        return number == 0 ? "�" : Character(Unicode.Scalar(number) ?? "�")
    }

    static func identifier(_ text: Substring, at i: inout String.Index) -> String? {
        var result = ""
        while i < text.endIndex {
            let ch = text[i]
            if ch == "\\" {
                guard let decoded = escape(text, at: &i) else { return nil }
                result.append(decoded)
            } else if isIdentifierCharacter(ch) || !ch.isASCII {
                if result.isEmpty && ch.isASCII && ch.isNumber { return nil }
                result.append(ch)
                text.formIndex(after: &i)
            } else { break }
        }
        return result.isEmpty ? nil : result
    }

    public static func address(_ source: Substring, quoted: Bool = true) -> (url: String, rest: Substring)? {
        var body = source.drop(while: isCSSWhitespace)
        let wrapped = body.prefix(4).lowercased() == "url("
        if wrapped { body = body.dropFirst(4).drop(while: isCSSWhitespace) }
        guard wrapped || quoted else { return nil }
        var value = ""
        if body.first == "'" || body.first == "\"" {
            guard let (url, rest) = quotedCSSString(body) else { return nil }
            value = url
            body = rest[...].drop(while: isCSSWhitespace)
        } else {
            guard wrapped else { return nil }
            var i = body.startIndex
            while i < body.endIndex, body[i] != ")", !isCSSWhitespace(body[i]) {
                if body[i] == "\\" {
                    guard let ch = escape(body, at: &i) else { return nil }
                    value.append(ch)
                } else {
                    guard !"'\"(".contains(body[i]) else { return nil }
                    value.append(body[i])
                    body.formIndex(after: &i)
                }
            }
            body = body[i...].drop(while: isCSSWhitespace)
        }
        guard !value.isEmpty, !wrapped || body.first == ")" else { return nil }
        return (value, (wrapped ? body.dropFirst() : body).drop(while: isCSSWhitespace))
    }

    // A malformed literal must not displace a valid declaration. A var() value,
    // on the other hand, can become invalid only after the cascade has selected it.
    static func validComponents(_ words: [Substring], limit: Int) -> Bool {
        guard !words.isEmpty, words.count <= limit else { return false }
        return words.count == 1 || !words.contains {
            ["inherit", "initial", "unset", "revert", "revert-layer"].contains($0.lowercased())
        }
    }

    private static func validShorthand(_ property: String, _ tokens: String) -> Bool {
        let limit: Int
        switch property {
        case "margin", "padding", "inset", "border-width", "border-style", "border-color": limit = 4
        case "overflow", "gap": limit = 2
        default: return true
        }
        return mayUseVariables(tokens) || validComponents(words(in: tokens[...]), limit: limit)
    }

    public static func declarations(_ text: Substring, offset: Int = 0,
                                    invalid: (Int) -> Void = { _ in }) -> [Declaration] {
        let input = withoutComments(String(text))[...]
        var output: [Declaration] = []
        for entry in components(input, separatedBy: ";", skippingBrackets: true) {
            if Task.isCancelled { break }
            let field = entry.drop(while: isCSSWhitespace)
            if field.isEmpty { continue }
            let position = offset + input.utf8.distance(from: input.startIndex, to: field.startIndex)
            var i = field.startIndex
            guard let name = identifier(field, at: &i), name != "-", name != "--" else {
                invalid(position)
                continue
            }
            let tail = field[i...].drop(while: isCSSWhitespace)
            guard tail.first == ":" else { invalid(position); continue }
            var value = tail.dropFirst()
            var important = false
            if let bang = boundaries(in: value, for: ["!"], skippingBrackets: true).first(where: { _ in true }) {
                let flag = value[value.index(after: bang)...].trimmingCharacters(in: .whitespacesAndNewlines)
                guard flag.lowercased() == "important" else { invalid(position); continue }
                important = true
                value = value[..<bang]
            }
            let tokens = value.trimmingCharacters(in: .whitespacesAndNewlines)
            let custom = name.hasPrefix("--")
            let property = custom ? name : name.lowercased()
            guard custom || (!tokens.isEmpty && validShorthand(property, tokens)) else {
                invalid(position)
                continue
            }
            output.append(Declaration(name: property, value: tokens,
                                      important: important, offset: position))
        }
        return output
    }
}
