import Foundation

public enum ReaderMarkdownFormatting: Equatable, Sendable {
    case bold, italic, link(URL), bullets, numbers, checklist

    public struct Result: Sendable {
        public let source: String
        public let selections: [NSRange]
    }

    private struct Edit {
        let range: NSRange
        let replacement: String
        var selected: NSRange? = nil
    }

    public func apply(to source: String, selections: [NSRange]) -> Result? {
        let text = source as NSString
        let ordered = selections.sorted { $0.location < $1.location }
        guard !ordered.isEmpty, ordered.allSatisfy({
            $0.location >= 0 && $0.location <= text.length
                && $0.length >= 0 && $0.length <= text.length - $0.location
                && Range($0, in: source) != nil
        }), zip(ordered, ordered.dropFirst()).allSatisfy({ NSMaxRange($0) <= $1.location }) else { return nil }

        let edits: [Edit]
        switch self {
        case .bold, .italic, .link:
            edits = ordered.flatMap { selection in
                if selection.length == 0 { return inlineEdit(for: selection, in: text).map { [$0] } ?? [] }
                return Self.lines(in: selection, text: text).compactMap { line in
                    let intersection = NSIntersectionRange(selection, line)
                    guard intersection.length > 0 else { return nil }
                    return inlineEdit(for: intersection, in: text)
                }
            }
        case .bullets, .numbers, .checklist:
            edits = listEdits(for: ordered, in: text)
        }

        guard !edits.isEmpty, zip(edits, edits.dropFirst()).allSatisfy({ NSMaxRange($0.range) <= $1.range.location })
        else { return nil }
        let updated = NSMutableString(string: source)
        for edit in edits.reversed() { updated.replaceCharacters(in: edit.range, with: edit.replacement) }
        let result = updated as String
        guard !result.utf8.elementsEqual(source.utf8) else { return nil }

        var delta = 0
        let inlineSelections = edits.compactMap { edit -> NSRange? in
            defer { delta += edit.replacement.utf16.count - edit.range.length }
            guard let selection = edit.selected else { return nil }
            return NSRange(location: edit.range.location + selection.location + delta, length: selection.length)
        }
        let next = inlineSelections.isEmpty ? ordered.map { selection in
            let start = Self.mappedOffset(selection.location, through: edits)
            let end = Self.mappedOffset(NSMaxRange(selection), through: edits)
            return NSRange(start..<end)
        } : inlineSelections
        return Result(source: result, selections: next)
    }

    private func inlineEdit(for selection: NSRange, in text: NSString) -> Edit? {
        var lower = selection.location
        var upper = NSMaxRange(selection)
        while lower < upper, Self.isHorizontalSpace(text.character(at: lower)) { lower += 1 }
        while lower < upper, Self.isHorizontalSpace(text.character(at: upper - 1)) { upper -= 1 }
        guard lower < upper || selection.length == 0 else { return nil }
        let range = NSRange(lower..<upper)
        let value = text.substring(with: range)
        switch self {
        case .bold, .italic:
            let count = self == .bold ? 2 : 1
            let delimiter = String(repeating: "*", count: count)
            if range.length > 0, lower >= count, upper + count <= text.length,
               text.substring(with: NSRange((lower - count)..<lower)) == delimiter,
               text.substring(with: NSRange(upper..<(upper + count))) == delimiter,
               lower == count || text.character(at: lower - count - 1) != 42,
               upper + count == text.length || text.character(at: upper + count) != 42 {
                return Edit(range: NSRange((lower - count)..<(upper + count)), replacement: value,
                            selected: NSRange(location: 0, length: range.length))
            }
            return Edit(range: range, replacement: delimiter + value + delimiter,
                        selected: NSRange(location: count, length: range.length))
        case .link(let url):
            guard ReaderExternalLink.isWebURL(url) else { return nil }
            let label = value.replacingOccurrences(of: "\\", with: "\\\\")
                .replacingOccurrences(of: "[", with: "\\[")
                .replacingOccurrences(of: "]", with: "\\]")
            return Edit(range: range, replacement: "[\(label)](<\(url.absoluteString)>)",
                        selected: NSRange(location: 1, length: label.utf16.count))
        default:
            return nil
        }
    }

    private struct ListLine {
        let prefix: NSRange
        let style: ReaderMarkdownFormatting?
        let empty: Bool
    }

    private static let indent = try! NSRegularExpression(pattern: #"^[\t ]*(?:>[\t ]*)*"#)
    private static let listPrefix = try! NSRegularExpression(
        pattern: #"^(?:([-+*•])|[0-9]{1,9}[.)])(?:[\t ]+|$)(?:(\[[ xX]\])(?:[\t ]+|$))?"#
    )

    private static func listLine(_ range: NSRange, in text: NSString) -> ListLine {
        let raw = text.substring(with: range)
        let start = indent.firstMatch(in: raw, range: NSRange(location: 0, length: range.length))!.range.length
        let rest = (raw as NSString).substring(from: start)
        guard let mark = listPrefix.firstMatch(in: rest, range: NSRange(location: 0, length: range.length - start)) else {
            return ListLine(prefix: NSRange(location: range.location + start, length: 0),
                            style: nil, empty: start == range.length)
        }
        let style: ReaderMarkdownFormatting
        if mark.range(at: 2).location != NSNotFound {
            style = .checklist
        } else {
            style = mark.range(at: 1).location == NSNotFound ? .numbers : .bullets
        }
        return ListLine(prefix: NSRange(location: range.location + start, length: mark.range.length),
                        style: style, empty: false)
    }

    private static func nextNumber(after item: ListLine, in text: NSString) -> Int? {
        guard item.style == .numbers,
              let number = Int(text.substring(with: item.prefix).prefix(while: { $0.isNumber })) else { return nil }
        return number + 1
    }

    public static func stickyReturn(in source: String, selection: NSRange) -> (range: NSRange, replacement: String)? {
        let text = source as NSString
        guard Range(selection, in: source) != nil,
              let line = lines(in: selection, text: text).first, NSMaxRange(selection) <= NSMaxRange(line) else { return nil }
        let item = listLine(line, in: text)
        guard item.style == .bullets || item.style == .numbers else { return nil }
        let contentStart = NSMaxRange(item.prefix)
        if text.substring(with: NSRange(contentStart..<NSMaxRange(line))).trimmingCharacters(in: .whitespaces).isEmpty {
            return (line, "")
        }
        guard selection.location >= contentStart else { return nil }
        let indent = text.substring(with: NSRange(line.location..<item.prefix.location))
        let marker = nextNumber(after: item, in: text).map { "\($0). " } ?? "• "
        return (selection, "\n" + indent + marker)
    }

    /// Only repair the numbered run at the edit. Other lists may deliberately start at a different number.
    public static func renumberStickyList(_ storage: NSMutableAttributedString, previous: String, selection: NSRange) -> NSRange? {
        let text = storage.string as NSString
        let old = previous as NSString
        let start = previous.commonPrefix(with: storage.string, options: .literal).utf16.count
        let oldLine = lines(in: NSRange(location: start, length: 0), text: old)[0]
        let current = lines(in: NSRange(location: start, length: 0), text: text)[0]
        let before = nextNumber(after: listLine(oldLine, in: old), in: old)
        let after = nextNumber(after: listLine(current, in: text), in: text)
        guard before != nil || after != nil else { return nil }
        if before == after, old.substring(from: NSMaxRange(oldLine)) == text.substring(from: NSMaxRange(current)) {
            return nil
        }

        var expected: Int?
        if current.location > 0 {
            let preceding = lines(in: NSRange(location: current.location - 1, length: 0), text: text)[0]
            expected = nextNumber(after: listLine(preceding, in: text), in: text)
        }
        // Removing a first item, or just its marker, leaves its ordinal available.
        if let before, after == nil || (expected == nil && after == before + 1 && text.length < old.length) {
            expected = before - 1
        }
        var edits: [Edit] = []
        for line in lines(in: NSRange(current.location..<text.length), text: text) {
            let item = listLine(line, in: text)
            guard let next = nextNumber(after: item, in: text) else {
                if line == current && before != nil { continue }
                break
            }
            let number = expected ?? (next - 1)
            if number != next - 1 {
                let digits = text.substring(with: item.prefix).prefix(while: { $0.isNumber })
                edits.append(Edit(range: NSRange(location: item.prefix.location, length: digits.utf16.count),
                                  replacement: String(number)))
            }
            expected = number + 1
        }
        guard !edits.isEmpty else { return nil }
        storage.beginEditing()
        for edit in edits.reversed() {
            storage.replaceCharacters(in: edit.range, with: edit.replacement)
        }
        storage.endEditing()
        return NSRange(mappedOffset(selection.location, through: edits)..<mappedOffset(NSMaxRange(selection), through: edits))
    }

    private func listEdits(for selections: [NSRange], in text: NSString, continueNumbering: Bool = false) -> [Edit] {
        var lines: [Int: ListLine] = [:]
        for selection in selections {
            for line in Self.lines(in: selection, text: text) {
                let item = Self.listLine(line, in: text)
                if !item.empty || selection.length == 0 { lines[line.location] = item }
            }
        }
        let sorted = lines.values.sorted { $0.prefix.location < $1.prefix.location }
        let remove = sorted.allSatisfy { $0.style == self }
        var firstNumber = 1
        if continueNumbering, self == .numbers, !remove, let start = lines.keys.min(), start > 0,
           let previous = Self.lines(in: NSRange(location: start - 1, length: 0), text: text).first {
            firstNumber = Self.nextNumber(after: Self.listLine(previous, in: text), in: text) ?? 1
        }
        return sorted.enumerated().map { index, line in
            let replacement: String
            if remove {
                replacement = ""
            } else if line.style == self, self != .numbers {
                replacement = text.substring(with: line.prefix)
            } else {
                switch self {
                case .bullets: replacement = "- "
                case .numbers: replacement = "\(index + firstNumber). "
                case .checklist: replacement = "- [ ] "
                default: replacement = ""
                }
            }
            return Edit(range: line.prefix, replacement: replacement)
        }
    }

    /// Apply only the prefixes so inline formatting survives a list style change.
    public func applyList(to text: NSMutableAttributedString, selection: NSRange,
                   attributes: [NSAttributedString.Key: Any]) -> NSRange? {
        guard self == .bullets || self == .numbers, Range(selection, in: text.string) != nil else { return nil }
        let edits = listEdits(for: [selection], in: text.string as NSString, continueNumbering: true)
        guard !edits.isEmpty else { return nil }
        for edit in edits.reversed() {
            let prefix = self == .bullets && edit.replacement == "- " ? "• " : edit.replacement
            text.replaceCharacters(in: edit.range, with: NSAttributedString(string: prefix, attributes: attributes))
        }
        return NSRange(Self.mappedOffset(selection.location, through: edits)..<Self.mappedOffset(NSMaxRange(selection), through: edits))
    }

    private static func lines(in selection: NSRange, text: NSString) -> [NSRange] {
        var lines: [NSRange] = []
        var offset = selection.location
        repeat {
            var start = 0
            var end = 0
            var contentEnd = 0
            text.getLineStart(&start, end: &end, contentsEnd: &contentEnd, for: NSRange(location: offset, length: 0))
            lines.append(NSRange(start..<contentEnd))
            guard end > offset else { break }
            offset = end
        } while offset < NSMaxRange(selection)
        return lines
    }

    private static func mappedOffset(_ offset: Int, through edits: [Edit]) -> Int {
        var delta = 0
        for edit in edits where edit.range.location <= offset {
            delta += edit.replacement.utf16.count
            if offset <= NSMaxRange(edit.range) { return edit.range.location + delta }
            delta -= edit.range.length
        }
        return offset + delta
    }

    private static func isHorizontalSpace(_ character: unichar) -> Bool {
        character == 32 || character == 9
    }
}
