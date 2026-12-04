import Foundation

enum ReaderMarkdownFormatting: Equatable {
    case bold, italic, link(URL), bullets, numbers, checklist

    struct Result {
        let source: String
        let selections: [NSRange]
    }

    private struct Edit {
        let range: NSRange
        let replacement: String
        var selected: NSRange? = nil
    }

    func apply(to source: String, selections: [NSRange]) -> Result? {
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
        pattern: #"^(?:([-+*])|[0-9]{1,9}[.)])(?:[\t ]+|$)(?:(\[[ xX]\])(?:[\t ]+|$))?"#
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

    private func listEdits(for selections: [NSRange], in text: NSString) -> [Edit] {
        var lines: [Int: ListLine] = [:]
        for selection in selections {
            for line in Self.lines(in: selection, text: text) {
                let item = Self.listLine(line, in: text)
                if !item.empty || selection.length == 0 { lines[line.location] = item }
            }
        }
        let sorted = lines.values.sorted { $0.prefix.location < $1.prefix.location }
        let remove = sorted.allSatisfy { $0.style == self }
        return sorted.enumerated().map { index, line in
            let replacement: String
            if remove {
                replacement = ""
            } else if line.style == self, self != .numbers {
                replacement = text.substring(with: line.prefix)
            } else {
                switch self {
                case .bullets: replacement = "- "
                case .numbers: replacement = "\(index + 1). "
                case .checklist: replacement = "- [ ] "
                default: replacement = ""
                }
            }
            return Edit(range: line.prefix, replacement: replacement)
        }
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
