import Foundation

public struct ReaderCodeSnippet: Hashable, Sendable {
    public init(language: String, source: Data) {
        self.language = language
        self.source = source
    }

    public let language: String
    public let source: Data
}

public struct ReaderCodeToken: Equatable, Sendable {
    public init(range: Range<Int>, kind: Kind) {
        self.range = range
        self.kind = kind
    }

    public enum Kind: Int, Sendable {
        case keyword = 1, string, number, comment, type, name, meta, addition, deletion
    }

    public let range: Range<Int>
    public let kind: Kind
}

/// A code block after Markdown's container prefixes have been removed.
public struct ReaderMarkdownCode: Sendable {
    public struct Line: Sendable {
        public let body: Range<Int>
        public let source: Range<Int>
    }

    public let text: String
    public let language: String?
    public let lines: [Line]

    public var snippet: ReaderCodeSnippet? {
        language.map { ReaderCodeSnippet(language: $0, source: Data(text.utf8)) }
    }

    private static let lineBreak = CharacterSet(charactersIn: "\r\n")

    public init(parsedBody: String, languageHint: String?, source: NSString, range: Range<Int>) {
        let language = languageHint?.split(whereSeparator: \.isWhitespace).first?.lowercased()
        let bodyLines = parsedBody.split(separator: "\n", omittingEmptySubsequences: false)
        let contents = parsedBody.hasSuffix("\n") ? bodyLines.dropLast() : bodyLines[...]
        var cursor = range.lowerBound
        let first = Self.line(startingAt: cursor, in: source)
        let opening = source.substring(with: NSRange(first.contents))
        if let delimiter = opening.first, delimiter == "`" || delimiter == "~",
           opening.prefix(while: { $0 == delimiter }).count >= 3,
           languageHint != nil || opening != contents.first.map(String.init) {
            cursor = first.end
        }

        var restored = ""
        var mapping: [Line] = []
        var offset = 0
        for parsedLine in contents {
            guard cursor <= range.upperBound else {
                self.init(text: parsedBody, language: language, lines: [])
                return
            }
            let raw = Self.line(startingAt: cursor, in: source)
            let line = String(parsedLine)
            let count = line.utf16.count
            let stripped = String(line.drop(while: { $0 == " " || $0 == "\t" }))
            let ending = source.substring(with: NSRange(raw.contents.upperBound..<raw.end))
            let length = count + ending.utf16.count
            // A partially consumed tab can appear as spaces after Markdown de-indents a line.
            // All remaining code characters still have a one-to-one source mapping.
            for suffix in [line, stripped] {
                let size = suffix.utf16.count
                let start = raw.contents.upperBound - size
                guard start >= raw.contents.lowerBound,
                      source.substring(with: NSRange(start..<raw.contents.upperBound)).utf8.elementsEqual(suffix.utf8)
                else { continue }
                if start < raw.end {
                    mapping.append(Line(body: (offset + count - size)..<(offset + length), source: start..<raw.end))
                }
                break
            }
            restored += line + ending
            offset += length
            cursor = raw.end
        }
        self.init(text: restored, language: language, lines: mapping)
    }

    private init(text: String, language: String?, lines: [Line]) {
        self.text = text
        self.language = language
        self.lines = lines
    }

    private static func line(startingAt start: Int, in source: NSString) -> (contents: Range<Int>, end: Int) {
        let terminator = source.rangeOfCharacter(from: lineBreak, range: NSRange(start..<source.length))
        guard terminator.location != NSNotFound else { return (start..<source.length, source.length) }
        let contentEnd = terminator.location
        var end = contentEnd + 1
        if source.character(at: contentEnd) == 13, end < source.length, source.character(at: end) == 10 { end += 1 }
        return (start..<contentEnd, end)
    }

    public func sourceTokens(for bodyTokens: [ReaderCodeToken]) -> [ReaderCodeToken] {
        var result: [ReaderCodeToken] = []
        var next = lines.startIndex
        for token in bodyTokens {
            while next < lines.endIndex, lines[next].body.upperBound <= token.range.lowerBound { next += 1 }
            var index = next
            while index < lines.endIndex, lines[index].body.lowerBound < token.range.upperBound {
                let line = lines[index]
                let intersection = token.range.clamped(to: line.body)
                let start = line.source.lowerBound + intersection.lowerBound - line.body.lowerBound
                result.append(ReaderCodeToken(range: start..<(start + intersection.count), kind: token.kind))
                index += 1
            }
        }
        return result
    }
}
