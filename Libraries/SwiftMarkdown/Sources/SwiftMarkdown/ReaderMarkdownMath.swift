import SwiftMath
import Foundation

/// Shields math from Markdown escapes and emphasis while retaining the original UTF-16 positions.
public struct ReaderMarkdownMath: Sendable {
    public struct Formula: Sendable {
        public let range: Range<Int>
        public let source: String
        public let display: Bool
        public let expression: EBookMathExpression?

        public var usesDisplayFractionSize: Bool { display || source.hasPrefix("$$") }
    }

    private struct Token {
        let range: Range<Int>
        let value: String
        let standalone: Bool
    }

    private struct Replacement {
        let formula: Formula
        let range: Range<Int>
    }

    private static let delimiters = try! NSRegularExpression(pattern: #"\\[()\[\]]|\$+"#)

    public let projected: String
    public let marker: String
    public let formulas: [Formula]
    private let replacements: [Replacement]

    public init(_ source: String, visible: [Range<Int>], code: [Range<Int>]) {
        let text = source as NSString
        let tokens = Self.delimiters.matches(in: source, range: NSRange(location: 0, length: text.length)).compactMap { match -> Token? in
            let start = match.range.location
            let upper = NSMaxRange(match.range)
            guard !Self.isEscaped(start, in: text), Self.contains(start, in: visible), !Self.contains(start, in: code) else { return nil }
            let range = start..<upper
            let value = text.substring(with: match.range)
            return Token(range: range, value: value,
                         standalone: Self.isDisplayDelimiter(value) && Self.isStandalone(range, in: text))
        }
        var formulas: [Formula] = []
        var block: Token?
        var inline: Token?
        for token in tokens {
            if let opening = block {
                let closing = opening.value == "$$" ? "$$" : #"\]"#
                if token.value == closing && token.standalone {
                    if !Self.overlaps(opening.range.upperBound..<token.range.lowerBound, in: code) {
                        formulas.append(Self.formula(from: opening, to: token, in: text, display: true))
                        block = nil
                        continue
                    }
                    block = nil
                } else if token.value == #"\["# && token.standalone {
                    block = token
                }
            } else if token.standalone && (token.value == "$$" || token.value == #"\["#) {
                block = token
            }

            if let opening = inline {
                let middle = opening.range.upperBound..<token.range.lowerBound
                if Self.isInlinePair(opening, token, in: text), !Self.overlaps(middle, in: code) {
                    let range = opening.range.lowerBound..<token.range.upperBound
                    let display = opening.value == "$$" && Self.isStandalone(range, in: text)
                    formulas.append(Self.formula(from: opening, to: token, in: text, display: display))
                    inline = nil
                    continue
                }
            }
            let next = token.range.upperBound
            if token.value == #"\("# || (token.value == "$$" && !token.standalone)
                || (token.value == "$" && next < text.length && !Self.isWhitespace(text.character(at: next))) {
                inline = token
            } else {
                inline = nil
            }
        }

        // A standalone display formula takes precedence over inline delimiters inside it.
        for token in tokens where token.value == #"\("# || (token.value == #"\["# && token.standalone) {
            formulas.append(Formula(range: token.range, source: token.value, display: false, expression: nil))
        }
        let ordered = formulas.sorted {
            if $0.range.lowerBound != $1.range.lowerBound { return $0.range.lowerBound < $1.range.lowerBound }
            return $0.range.upperBound > $1.range.upperBound
        }
        var selected: [Formula] = []
        for formula in ordered where selected.last.map({ $0.range.upperBound <= formula.range.lowerBound }) ?? true {
            selected.append(formula)
        }
        self.formulas = selected

        var marker = "\u{E000}"
        while source.contains(marker) { marker += "\u{E000}" }
        self.marker = marker

        var masked = ""
        var replacements: [Replacement] = []
        var cursor = 0
        var offset = 0
        for (index, formula) in selected.enumerated() {
            masked += text.substring(with: NSRange(cursor..<formula.range.lowerBound))
            offset += formula.range.lowerBound - cursor
            let token = "\(marker)\(index)\(marker)"
            let replacement = formula.display ? "\n\n\(token)\n\n" : token
            masked += replacement
            let range = offset..<(offset + replacement.utf16.count)
            replacements.append(Replacement(formula: formula, range: range))
            offset = range.upperBound
            cursor = formula.range.upperBound
        }
        masked += text.substring(from: cursor)
        projected = masked
        self.replacements = replacements
    }

    public func sourceRange(for range: Range<Int>) -> Range<Int> {
        originalOffset(range.lowerBound)..<originalOffset(range.upperBound)
    }

    private func originalOffset(_ offset: Int) -> Int {
        var low = 0
        var high = replacements.count
        while low < high {
            let middle = (low + high) / 2
            if replacements[middle].range.lowerBound < offset { low = middle + 1 }
            else { high = middle }
        }
        guard low > 0 else { return offset }
        let prior = replacements[low - 1]
        if offset < prior.range.upperBound { return prior.formula.range.lowerBound }
        return offset + prior.formula.range.upperBound - prior.range.upperBound
    }

    private static func formula(from opening: Token, to closing: Token, in text: NSString, display: Bool) -> Formula {
        let range = opening.range.lowerBound..<closing.range.upperBound
        let body = text.substring(with: NSRange(opening.range.upperBound..<closing.range.lowerBound))
        return Formula(range: range, source: text.substring(with: NSRange(range)), display: display,
                       expression: ReaderLaTeXMath.expression(body, display: display))
    }

    private static func isInlinePair(_ opener: Token, _ closer: Token, in text: NSString) -> Bool {
        let middle = opener.range.upperBound..<closer.range.lowerBound
        guard !middle.isEmpty,
              text.rangeOfCharacter(from: .newlines, range: NSRange(middle)).location == NSNotFound else { return false }
        if opener.value == #"\("# { return closer.value == #"\)"# }
        if opener.value == "$$" { return closer.value == "$$" }
        guard closer.value == "$", !isWhitespace(text.character(at: middle.upperBound - 1)) else { return false }
        let after = closer.range.upperBound
        return after == text.length || !(48...57).contains(text.character(at: after))
    }

    private static func isDisplayDelimiter(_ value: String) -> Bool { value == "$$" || value == #"\["# || value == #"\]"# }

    private static func isStandalone(_ range: Range<Int>, in text: NSString) -> Bool {
        func whitespaceToLineEnd(from start: Int, stride: Int) -> Bool {
            var offset = start
            while (0..<text.length).contains(offset) {
                let scalar = Unicode.Scalar(text.character(at: offset))
                if scalar.map({ CharacterSet.newlines.contains($0) }) == true { return true }
                guard scalar.map({ CharacterSet.whitespaces.contains($0) }) == true else { return false }
                offset += stride
            }
            return true
        }
        return whitespaceToLineEnd(from: range.lowerBound - 1, stride: -1)
            && whitespaceToLineEnd(from: range.upperBound, stride: 1)
    }

    private static func isEscaped(_ offset: Int, in text: NSString) -> Bool {
        var cursor = offset
        while cursor > 0, text.character(at: cursor - 1) == 92 { cursor -= 1 }
        return (offset - cursor) % 2 != 0
    }

    private static func isWhitespace(_ codeUnit: UInt16) -> Bool {
        Unicode.Scalar(codeUnit).map { CharacterSet.whitespacesAndNewlines.contains($0) } ?? false
    }

    private static func contains(_ offset: Int, in ranges: [Range<Int>]) -> Bool {
        overlaps(offset..<(offset + 1), in: ranges)
    }

    private static func overlaps(_ range: Range<Int>, in ranges: [Range<Int>]) -> Bool {
        guard !range.isEmpty else { return false }
        var low = 0
        var high = ranges.count
        while low < high {
            let middle = (low + high) / 2
            if ranges[middle].upperBound <= range.lowerBound { low = middle + 1 }
            else { high = middle }
        }
        return low < ranges.count && ranges[low].lowerBound < range.upperBound
    }
}
