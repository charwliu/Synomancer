import Foundation

/// Markdown parsing with original source coordinates and protected formulas.
public enum MarkdownParser {
    public struct EmptyFence: Sendable {
        public init(range: Range<Int>, kind: PresentationIntent.Kind, quoted: Bool) {
            self.range = range
            self.kind = kind
            self.quoted = quoted
        }

        public let range: Range<Int>
        public let kind: PresentationIntent.Kind
        public let quoted: Bool
    }

    private static let fenceLine = try! NSRegularExpression(pattern:
        #"(?m)^((?: {0,3}(?:>[ \t]?|(?:[-+*]|[0-9]{1,9}[.)])[ \t]+))*[ \t]*)(?:`{3,}[^`\r\n]*|~{3,}[^\r\n]*)(?=[\r\n]|\z)"#)

    /// Foundation omits empty code blocks. Probe unrepresented openings with a temporary content line
    /// so the same parser can identify real fences inside lists and quotes and ignore literal examples.
    public static func emptyFences(in raw: NSString, occupied: [Range<Int>]) -> [EmptyFence] {
        let matches = fenceLine.matches(in: raw as String, range: NSRange(location: 0, length: raw.length))
        guard !matches.isEmpty else { return [] }
        let occupied = occupied.sorted { $0.lowerBound < $1.lowerBound }
        var next = occupied.startIndex
        let token = UUID().uuidString
        var probes: [String: (before: Int, after: Int)] = [:]
        var input = ""
        var cursor = 0
        var inserted = 0
        for match in matches {
            let range = match.range
            while next < occupied.endIndex, occupied[next].upperBound <= range.location { next += 1 }
            guard next == occupied.endIndex || occupied[next].lowerBound >= NSMaxRange(range) else { continue }
            let end = NSMaxRange(range)
            let indentation = raw.substring(with: match.range(at: 1)).map { $0 == ">" || $0.isWhitespace ? $0 : " " }
            let key = token + "-" + String(probes.count)
            let line = "\n" + String(indentation) + key
            input += raw.substring(with: NSRange(cursor..<end)) + line
            cursor = end
            probes[key] = (inserted, inserted + line.utf16.count)
            inserted += line.utf16.count
        }
        guard !probes.isEmpty else { return [] }
        input += raw.substring(from: cursor)
        let parsed = parse(input)
        let coordinates = SourceCoordinates(input)
        return parsed.runs.compactMap { run in
            guard let intent = run.presentationIntent, let kind = intent.components.first?.kind,
                  case .codeBlock = kind,
                  let position = run.markdownSourcePosition, let span = coordinates.range(for: position),
                  let probe = probes[String(parsed[run.range].characters).trimmingCharacters(in: .whitespacesAndNewlines)]
            else { return nil }
            let start = span.lowerBound - probe.before
            let end = span.upperBound - probe.after
            guard 0 <= start, start < end, end <= raw.length else { return nil }
            return EmptyFence(range: start..<end, kind: kind, quoted: intent.components.contains { $0.kind == .blockQuote })
        }
    }

    public static func openingFence(in line: some StringProtocol) -> Substring? {
        let content = line.drop(while: \.isWhitespace)
        guard let marker = content.first, marker == "`" || marker == "~" else { return nil }
        let fence = content.prefix(while: { $0 == marker })
        return fence.count >= 3 ? Substring(fence) : nil
    }

    public static func isClosedFence(_ source: String) -> Bool {
        let lines = source.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
        guard lines.count > 2, let first = lines.first, let last = lines.last(where: { !$0.allSatisfy(\.isWhitespace) }),
              let opening = openingFence(in: first), let marker = opening.first else { return false }
        let close = last.drop(while: { $0.isWhitespace || $0 == ">" })
        let closing = close.prefix(while: { $0 == marker }).count
        return closing >= opening.count && close.dropFirst(closing).allSatisfy(\.isWhitespace)
    }

    private static func parse(_ source: String) -> AttributedString {
        MarkdownProjection.parse(source) ?? foundationProjection(source)
    }

    static func foundationProjection(_ source: String) -> AttributedString {
        (try? AttributedString(markdown: source,
            options: .init(failurePolicy: .returnPartiallyParsedIfPossible, appliesSourcePositionAttributes: true)))
            ?? AttributedString(source)
    }

    public static func isHTMLLineBreak(_ text: some StringProtocol) -> Bool {
        ["<br>", "<br/>", "<br />"].contains(text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased())
    }

    public static func parseNote(_ source: String) -> AttributedString {
        let parsed = parse(source)
        var linesToSeparate = Set<Int>()
        for run in parsed.runs {
            guard run.inlinePresentationIntent?.contains(.blockHTML) == true,
                  let position = run.markdownSourcePosition, position.startLine < position.endLine else { continue }
            let lines = String(parsed[run.range].characters).split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
            for (index, line) in lines.prefix(position.endLine - position.startLine).enumerated() {
                guard isHTMLLineBreak(line) else { break }
                linesToSeparate.insert(position.startLine + index)
            }
        }
        guard !linesToSeparate.isEmpty else { return parsed }

        // A standalone <br> HTML block can consume the following Markdown.
        // End that block in the parser input and translate positions back to the note.
        let bytes = Array(source.utf8)
        let starts = sourceLineStarts(in: bytes)
        var input: [UInt8] = []
        var originalLines: [Int] = []
        for index in starts.indices {
            let end = index + 1 < starts.count ? starts[index + 1] : bytes.count
            let line = bytes[starts[index]..<end]
            input.append(contentsOf: line)
            originalLines.append(index + 1)
            if linesToSeparate.contains(index + 1), index + 1 < starts.count {
                let prefix = line.prefix { $0 != 0x3c }
                if let quote = prefix.lastIndex(of: 0x3e) {
                    input.append(contentsOf: prefix[...quote].map { $0 == 0x3e || $0 == 0x09 ? $0 : 0x20 })
                }
                input.append(line.last == 0x0d ? 0x0d : 0x0a)
                originalLines.append(index + 2)
            }
        }
        let separated = parse(String(decoding: input, as: UTF8.self))
        var result = AttributedString()
        for run in separated.runs {
            var piece = AttributedString(separated[run.range])
            if let position = run.markdownSourcePosition,
               originalLines.indices.contains(position.startLine - 1),
               originalLines.indices.contains(position.endLine - 1) {
                piece.markdownSourcePosition = .init(startLine: originalLines[position.startLine - 1],
                                                     startColumn: position.startColumn,
                                                     endLine: originalLines[position.endLine - 1],
                                                     endColumn: position.endColumn)
            }
            result += piece
        }
        return result
    }

    public static func math(in source: String, parsed: AttributedString) -> MarkdownMath? {
        guard source.contains("$") || source.contains(#"\("#) || source.contains(#"\["#) else { return nil }
        let coordinates = SourceCoordinates(source)
        var visible: [Range<Int>] = []
        var code: [Range<Int>] = []
        for run in parsed.runs {
            guard let position = run.markdownSourcePosition, let range = coordinates.range(for: position) else { continue }
            let isCodeBlock = run.presentationIntent?.components.contains {
                if case .codeBlock = $0.kind { return true }
                return false
            } ?? false
            if isCodeBlock || run.inlinePresentationIntent?.contains(.code) == true { code.append(range) }
            else { visible.append(range) }
        }
        func union(_ ranges: [Range<Int>]) -> [Range<Int>] {
            var result: [Range<Int>] = []
            for range in ranges.sorted(by: { $0.lowerBound < $1.lowerBound }) {
                if let last = result.last, last.upperBound >= range.lowerBound {
                    result[result.count - 1] = last.lowerBound..<max(last.upperBound, range.upperBound)
                } else {
                    result.append(range)
                }
            }
            return result
        }
        let math = MarkdownMath(source, visible: union(visible), code: union(code))
        return math.formulas.isEmpty ? nil : math
    }

    public static func sourceLineStarts(in bytes: [UInt8]) -> [Int] {
        var lines = [0]
        for index in bytes.indices {
            if bytes[index] == 10 || (bytes[index] == 13 && (index + 1 == bytes.count || bytes[index + 1] != 10)) {
                lines.append(index + 1)
            }
        }
        return lines
    }

    public struct SourceCoordinates: Sendable {
        let lines: [Int]
        let utf16: [Int]

        public init(_ source: String) {
            let bytes = Array(source.utf8)
            lines = MarkdownParser.sourceLineStarts(in: bytes)
            var offsets: [Int] = []
            offsets.reserveCapacity(bytes.count + 1)
            var offset = 0
            for scalar in source.unicodeScalars {
                offsets.append(contentsOf: repeatElement(offset, count: scalar.utf8.count))
                offset += scalar.value > 0xffff ? 2 : 1
            }
            offsets.append(offset)
            utf16 = offsets
        }

        public func range(for position: AttributedString.MarkdownSourcePosition) -> Range<Int>? {
            // Foundation's parser reports one-based UTF-8 columns, with an
            // inclusive end. Match them against the original line terminators.
            guard position.startLine > 0, position.endLine >= position.startLine, position.endLine <= lines.count,
                  position.startColumn > 0, position.endColumn >= 0 else { return nil }
            let firstLine = lines[position.startLine - 1]
            let lastLine = lines[position.endLine - 1]
            guard position.startColumn < utf16.count - firstLine, position.endColumn < utf16.count - lastLine else { return nil }
            let lower = firstLine + position.startColumn - 1
            var upper = lastLine + position.endColumn
            guard lower < upper else { return nil }
            let last = utf16[upper - 1]
            while upper < utf16.count - 1, utf16[upper] == last { upper += 1 }
            return utf16[lower]..<utf16[upper]
        }
    }
}
