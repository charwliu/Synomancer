import Foundation

public enum ReaderMarkdownSyntax {
    public enum Kind: Sendable { case heading, marker, emphasis, code, fencedCode, link, formula }

    public struct Span: Sendable {
        public let range: NSRange
        public let kind: Kind
    }

    private struct Fence {
        let marker: String
        let canClose: Bool
    }

    private static let fence = try! NSRegularExpression(pattern: #"^ {0,3}(`{3,}|~{3,})(.*)$"#)
    private static let codeSpan = try! NSRegularExpression(pattern: #"(?<![\\`])(`+)(?!`).*?(?<!`)\1(?!`)"#)
    private static let heading = try! NSRegularExpression(pattern: #"^ {0,3}#{1,6}(?:[ \t]+|$).*$"#)
    private static let marker = try! NSRegularExpression(pattern: #"^ {0,3}(?:>|[-+*](?:[ \t]+\[[ xX]\])?|[0-9]{1,9}[.)])(?=[ \t]|$)|(?<!\\)\|"#)
    private static let emphasis = try! NSRegularExpression(pattern: #"(?<!\\)(?:\*{1,3}|_{1,3}|~~)"#)
    private static let link = try! NSRegularExpression(pattern: #"(?<!\\)!?\[[^\]\r\n]*\]\([^\r\n)]*\)"#)

    public static func spans(in source: String) -> [Span] {
        let text = source as NSString
        var highlighted: [Span] = []
        var code: [Range<Int>] = []
        var openFence: Fence?
        var offset = 0
        while offset < text.length {
            var contentEnd = 0
            var lineEnd = 0
            text.getLineStart(nil, end: &lineEnd, contentsEnd: &contentEnd, for: NSRange(location: offset, length: 0))
            let range = NSRange(location: offset, length: contentEnd - offset)
            let line = text.substring(with: range)
            defer { offset = lineEnd }
            if let current = openFence {
                let closing = fence(in: line).map {
                    $0.canClose && $0.marker.first == current.marker.first && $0.marker.count >= current.marker.count
                } ?? false
                highlighted.append(Span(range: range, kind: closing ? .marker : .fencedCode))
                code.append(offset..<lineEnd)
                if closing { openFence = nil }
                continue
            }
            if let opening = fence(in: line) {
                openFence = opening
                highlighted.append(Span(range: range, kind: .marker))
                code.append(offset..<lineEnd)
                continue
            }
            let inlineCode = matches(codeSpan, in: line).map { shifted($0, by: offset) }
            for span in inlineCode {
                highlighted.append(Span(range: span, kind: .code))
                code.append(span.location..<NSMaxRange(span))
            }
            for (rule, kind) in [(heading, Kind.heading), (marker, .marker), (emphasis, .emphasis), (link, .link)] {
                for match in matches(rule, in: line) {
                    let span = shifted(match, by: offset)
                    if kind == .heading || !inlineCode.contains(where: { NSIntersectionRange($0, span).length > 0 }) {
                        highlighted.append(Span(range: span, kind: kind))
                    }
                }
            }
        }

        if source.contains("$") || source.contains(#"\("#) || source.contains(#"\["#) {
            let formulas = ReaderMarkdownMath(source, visible: [0..<text.length], code: code).formulas
            highlighted.append(contentsOf: formulas.map { Span(range: NSRange($0.range), kind: .formula) })
        }
        return highlighted.sorted { lhs, rhs in
            // Draw broad heading spans before other syntax appearing inside the heading.
            if lhs.kind == .heading && rhs.kind != .heading { return true }
            if rhs.kind == .heading && lhs.kind != .heading { return false }
            if lhs.kind == .formula && rhs.kind != .formula { return false }
            if rhs.kind == .formula && lhs.kind != .formula { return true }
            return lhs.range.location < rhs.range.location
        }
    }

    private static func fence(in line: String) -> Fence? {
        guard let match = fence.firstMatch(in: line, range: NSRange(location: 0, length: line.utf16.count)),
              let markerRange = Range(match.range(at: 1), in: line),
              let infoRange = Range(match.range(at: 2), in: line) else { return nil }
        let marker = String(line[markerRange])
        let info = line[infoRange]
        guard marker.first != "`" || !info.contains("`") else { return nil }
        return Fence(marker: marker, canClose: info.allSatisfy { $0 == " " || $0 == "\t" })
    }

    private static func matches(_ rule: NSRegularExpression, in line: String) -> [NSRange] {
        rule.matches(in: line, range: NSRange(location: 0, length: line.utf16.count)).map(\.range)
    }

    private static func shifted(_ range: NSRange, by offset: Int) -> NSRange {
        NSRange(location: range.location + offset, length: range.length)
    }
}
