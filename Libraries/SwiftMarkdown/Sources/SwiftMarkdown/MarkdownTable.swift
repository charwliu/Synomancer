import Foundation

/// The original GFM table syntax, with offsets in the note's UTF-16 source.
public struct MarkdownTable: Equatable, Identifiable, Sendable {
    public enum Alignment: String, CaseIterable, Sendable { case left, center, right }
    public struct Row: Equatable, Sendable {
        let line: NSRange
        public let contents: [NSRange]

        init(text: NSString, line: NSRange) {
            self.line = line
            var pipes: [Int] = []
            var escaped = false
            for offset in line.location..<NSMaxRange(line) {
                let unit = text.character(at: offset)
                if unit == 124, !escaped { pipes.append(offset) }
                escaped = unit == 92 && !escaped
            }
            let trimmed = MarkdownTable.trim(text, range: line)
            var start = line.location
            var end = NSMaxRange(line)
            if pipes.first == trimmed.location { start = pipes.removeFirst() + 1 }
            if pipes.last == NSMaxRange(trimmed) - 1 { end = pipes.removeLast() }
            var last = start
            var cells: [NSRange] = []
            for pipe in pipes + [end] {
                cells.append(MarkdownTable.trim(text, range: NSRange(last..<pipe)))
                last = pipe + 1
            }
            contents = cells
        }
    }

    public var id: Int { sourceRange.location }
    public let sourceRange: NSRange
    public let rows: [Row]
    public let alignments: [Alignment]
    public var columns: Int { alignments.count }

    public static func recognized(in source: String, parsed: AttributedString) -> [Self] {
        guard source.contains("|") else { return [] }
        let text = source as NSString
        var lines: [NSRange] = []
        var start = 0
        while start < text.length {
            var end = 0
            var contentsEnd = 0
            text.getLineStart(nil, end: &end, contentsEnd: &contentsEnd, for: NSRange(location: start, length: 0))
            lines.append(NSRange(start..<contentsEnd))
            start = end
        }
        var tables = locations(in: parsed)
        let foundHeaders = Set(tables.values.map(\.header))
        var emptyHeaders: [Int: Int] = [:]
        for line in lines.indices.dropLast() where !foundHeaders.contains(line) {
            let candidate = lines[line]
            guard text.substring(with: candidate).contains("|") else { continue }
            let header = Row(text: text, line: candidate)
            guard header.contents.allSatisfy({ $0.length == 0 }), let insertion = header.contents.first?.location else { continue }
            let next = lines[line + 1]
            let divider = Row(text: text, line: next)
            if matchesDivider(divider, columns: header.contents.count, in: text) != nil { emptyHeaders[line] = insertion }
        }
        if !emptyHeaders.isEmpty {
            // GFM creates no attributed runs for a completely empty table.
            // A probe character lets the parser distinguish it from examples inside code blocks.
            let probe = NSMutableString(string: source)
            for insertion in emptyHeaders.values.sorted(by: >) {
                probe.insert("x", at: insertion)
            }
            let options = AttributedString.MarkdownParsingOptions(appliesSourcePositionAttributes: true)
            if let parsed = try? AttributedString(markdown: probe as String, options: options) {
                for (id, location) in locations(in: parsed) where emptyHeaders[location.header] != nil {
                    tables[-id] = location
                }
            }
        }
        return tables.values.sorted { $0.header < $1.header }.compactMap { location in
            guard lines.indices.contains(location.header), lines.indices.contains(location.header + 1),
                  lines.indices.contains(location.last) else { return nil }
            func row(_ line: Int) -> Row { Row(text: text, line: lines[line]) }
            let head = row(location.header)
            let separator = row(location.header + 1)
            guard let alignments = matchesDivider(separator, columns: head.contents.count, in: text) else { return nil }
            var rows = [head]
            var index = location.header + 2
            while index < lines.count {
                let candidate = row(index)
                if index > location.last {
                    // The parser has no attributed runs for a completely empty row.
                    guard candidate.contents.allSatisfy({ $0.length == 0 }),
                          text.substring(with: candidate.line).contains("|") else { break }
                }
                rows.append(candidate)
                index += 1
            }
            let end = NSMaxRange(rows.count > 1 ? rows[rows.count - 1].line : separator.line)
            return Self(sourceRange: NSRange(head.line.location..<end), rows: rows, alignments: alignments)
        }
    }

    private static func locations(in parsed: AttributedString) -> [Int: (header: Int, last: Int)] {
        var tables: [Int: (header: Int, last: Int)] = [:]
        for run in parsed.runs {
            guard let position = run.markdownSourcePosition,
                  let components = run.presentationIntent?.components,
                  !components.contains(where: {
                      if case .listItem = $0.kind { return true }
                      return $0.kind == .blockQuote
                  }),
                  let table = components.first(where: { if case .table = $0.kind { true } else { false } }) else { continue }
            let line = position.startLine - 1
            let header: Int
            if components.contains(where: { $0.kind == .tableHeaderRow }) {
                header = line
            } else if let data = components.first(where: { if case .tableRow = $0.kind { true } else { false } }),
                      case .tableRow(let row) = data.kind {
                header = line - row - 1
            } else { continue }
            let previous = tables[table.identity]
            tables[table.identity] = (previous?.header ?? header, max(previous?.last ?? line, line))
        }
        return tables
    }

    private static func matchesDivider(_ row: Row, columns: Int, in source: NSString) -> [Alignment]? {
        guard columns > 0, row.contents.count == columns else { return nil }
        let alignments = row.contents.compactMap { range -> Alignment? in
            let token = source.substring(with: range)
            let bars = token.trimmingCharacters(in: CharacterSet(charactersIn: ":"))
            guard !bars.isEmpty, bars.allSatisfy({ $0 == "-" }) else { return nil }
            if token.hasSuffix(":") { return token.hasPrefix(":") ? .center : .right }
            return .left
        }
        return alignments.count == columns ? alignments : nil
    }

    public func cellSource(row: Int, column: Int, in source: String) -> String {
        guard rows.indices.contains(row), rows[row].contents.indices.contains(column) else { return "" }
        return (source as NSString).substring(with: rows[row].contents[column])
    }

    private static func trim(_ source: NSString, range: NSRange) -> NSRange {
        var left = range.location
        var right = NSMaxRange(range)
        func whitespace(_ index: Int) -> Bool {
            let unit = source.character(at: index)
            return unit == 32 || unit == 9
        }
        while left < right, whitespace(left) { left += 1 }
        while right > left, whitespace(right - 1) { right -= 1 }
        if left == right, range.length > 0 { return NSRange(location: range.location + range.length / 2, length: 0) }
        return NSRange(left..<right)
    }

    public static func displayCell(_ source: String) -> AttributedString {
        let literal = source.replacingOccurrences(of: #"\|"#, with: "|")
        return (try? AttributedString(markdown: literal, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)))
            ?? AttributedString(literal)
    }
}
