import Foundation

/// The original GFM table syntax, with offsets in the note's UTF-16 source.
struct ReaderMarkdownTable: Equatable, Identifiable {
    enum Alignment: String, CaseIterable { case left, center, right }
    enum Mutation {
        case cell(row: Int, column: Int, value: String)
        case insertRow(after: Int)
        case removeRow(Int)
        case insertColumn(after: Int)
        case removeColumn(Int)
        case alignColumn(Int, Alignment)
    }

    struct Row: Equatable {
        let line: NSRange
        let fullLine: NSRange
        let leading: String
        let trailing: String
        let fields: [NSRange]
        let contents: [NSRange]

        init(text: NSString, line: NSRange, fullLine: NSRange) {
            self.line = line
            self.fullLine = fullLine
            var pipes: [Int] = []
            var escaped = false
            for offset in line.location..<NSMaxRange(line) {
                let unit = text.character(at: offset)
                if unit == 124, !escaped { pipes.append(offset) }
                escaped = unit == 92 && !escaped
            }
            let trimmed = ReaderMarkdownTable.trim(text, range: line)
            var start = line.location
            var end = NSMaxRange(line)
            if pipes.first == trimmed.location { start = pipes.removeFirst() + 1 }
            if pipes.last == NSMaxRange(trimmed) - 1 { end = pipes.removeLast() }
            leading = text.substring(with: NSRange(line.location..<start))
            trailing = text.substring(with: NSRange(end..<NSMaxRange(line)))
            var last = start
            var fields: [NSRange] = []
            for pipe in pipes + [end] {
                fields.append(NSRange(last..<pipe))
                last = pipe + 1
            }
            self.fields = fields
            contents = fields.map { ReaderMarkdownTable.trim(text, range: $0) }
        }

        func values(in source: NSString) -> [String] {
            fields.map { source.substring(with: $0) }
        }

        func assembling(_ fields: [String]) -> String {
            let leftBorder = fields.count == 1 || fields.first?.trimmingCharacters(in: .whitespaces).isEmpty == true
            let rightBorder = fields.count == 1 || fields.last?.trimmingCharacters(in: .whitespaces).isEmpty == true
            let left = leading.isEmpty && leftBorder ? "| " : leading
            let right = trailing.isEmpty && rightBorder ? " |" : trailing
            return left + fields.joined(separator: "|") + right
        }
    }

    var id: Int { sourceRange.location }
    let sourceRange: NSRange
    let rows: [Row]
    let separator: Row
    let alignments: [Alignment]
    var columns: Int { alignments.count }

    static func recognized(in source: String, parsed: AttributedString) -> [Self] {
        guard source.contains("|") else { return [] }
        let text = source as NSString
        var lines: [(content: NSRange, full: NSRange)] = []
        var start = 0
        while start < text.length {
            var end = 0
            var contentsEnd = 0
            text.getLineStart(nil, end: &end, contentsEnd: &contentsEnd, for: NSRange(location: start, length: 0))
            lines.append((NSRange(start..<contentsEnd), NSRange(start..<end)))
            start = end
        }
        var tables = locations(in: parsed)
        let foundHeaders = Set(tables.values.map(\.header))
        var emptyHeaders: [Int: Int] = [:]
        for line in lines.indices.dropLast() where !foundHeaders.contains(line) {
            let candidate = lines[line]
            guard text.substring(with: candidate.content).contains("|") else { continue }
            let header = Row(text: text, line: candidate.content, fullLine: candidate.full)
            guard header.contents.allSatisfy({ $0.length == 0 }), let insertion = header.contents.first?.location else { continue }
            let next = lines[line + 1]
            let divider = Row(text: text, line: next.content, fullLine: next.full)
            if matchesDivider(divider, columns: header.fields.count, in: text) != nil { emptyHeaders[line] = insertion }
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
            func row(_ line: Int) -> Row { Row(text: text, line: lines[line].content, fullLine: lines[line].full) }
            let head = row(location.header)
            let separator = row(location.header + 1)
            guard let alignments = matchesDivider(separator, columns: head.fields.count, in: text) else { return nil }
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
            return Self(sourceRange: NSRange(head.line.location..<end), rows: rows, separator: separator, alignments: alignments)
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

    func cellSource(row: Int, column: Int, in source: String) -> String {
        guard rows.indices.contains(row), rows[row].contents.indices.contains(column) else { return "" }
        return (source as NSString).substring(with: rows[row].contents[column])
    }

    func changed(_ mutation: Mutation, in source: String) -> String? {
        let text = source as NSString
        let changes: [(NSRange, String)]
        switch mutation {
        case let .cell(row, column, value):
            guard rows.indices.contains(row), (0..<columns).contains(column) else { return nil }
            let row = rows[row]
            let value = Self.escapedCell(value)
            if row.contents.indices.contains(column) {
                changes = [(row.contents[column], value)]
            } else {
                var fields = row.values(in: text)
                fields += Array(repeating: " ", count: column - fields.count)
                fields.append(" " + value + " ")
                changes = [(row.line, row.assembling(fields))]
            }
        case let .insertRow(after):
            guard rows.indices.contains(after) else { return nil }
            let anchor = after == 0 ? separator : rows[after]
            let end = NSMaxRange(anchor.line)
            let ending = text.substring(with: NSRange(end..<NSMaxRange(anchor.fullLine)))
            let newline = ending.isEmpty
                ? text.substring(with: NSRange(NSMaxRange(separator.line)..<NSMaxRange(separator.fullLine))) : ending
            let line = "|" + String(repeating: " |", count: columns)
            let at = NSMaxRange(anchor.fullLine)
            if ending.isEmpty {
                changes = [(NSRange(location: at, length: 0), (newline.isEmpty ? "\n" : newline) + line)]
            } else {
                changes = [(NSRange(location: at, length: 0), line + ending)]
            }
        case let .removeRow(row):
            guard row > 0, rows.indices.contains(row) else { return nil }
            changes = [(rows[row].fullLine, "")]
        case let .insertColumn(after):
            guard (0..<columns).contains(after) else { return nil }
            changes = ([separator] + rows).map { row in
                var fields = row.values(in: text)
                let index = after + 1
                if index > fields.count { fields += Array(repeating: " ", count: index - fields.count) }
                fields.insert(row.line == separator.line ? " --- " : " ", at: index)
                return (row.line, row.assembling(fields))
            }
        case let .removeColumn(column):
            guard columns > 1, (0..<columns).contains(column) else { return nil }
            changes = ([separator] + rows).compactMap { row in
                var fields = row.values(in: text)
                guard fields.indices.contains(column) else { return nil }
                fields.remove(at: column)
                return (row.line, row.assembling(fields.isEmpty ? [" "] : fields))
            }
        case let .alignColumn(column, alignment):
            guard alignments.indices.contains(column) else { return nil }
            let range = separator.contents[column]
            let bars = text.substring(with: range).trimmingCharacters(in: CharacterSet(charactersIn: ":"))
            let value = switch alignment {
            case .left: ":" + bars
            case .center: ":" + bars + ":"
            case .right: bars + ":"
            }
            changes = [(range, value)]
        }
        let updated = NSMutableString(string: source)
        for (range, value) in changes.sorted(by: { $0.0.location > $1.0.location }) {
            updated.replaceCharacters(in: range, with: value)
        }
        let markdown = updated as String
        return markdown.utf8.elementsEqual(source.utf8) ? nil : markdown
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

    private static func escapedCell(_ value: String) -> String {
        var text = ""
        var escaped = false
        for character in value {
            if character == "|", !escaped { text.append("\\") }
            text.append(character.isNewline ? " " : character)
            escaped = character == "\\" && !escaped
        }
        // A trailing backslash would otherwise escape the following cell delimiter.
        if escaped { text.append("\\") }
        return text
    }

    static func displayCell(_ source: String) -> AttributedString {
        let literal = source.replacingOccurrences(of: #"\|"#, with: "|")
        return (try? AttributedString(markdown: literal, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)))
            ?? AttributedString(literal)
    }

    struct CitationCell {
        let text: AttributedString
        let links: [URL: ReaderAINoteInlineCitations.Link]
    }

    func citationCells(in source: String, markers: [ReaderAINoteInlineCitations.Marker]) -> [NSRange: CitationCell] {
        var pending = markers.sorted { $0.source.lowerBound < $1.source.lowerBound }[...]
        var cells: [NSRange: CitationCell] = [:]
        for range in rows.flatMap({ $0.contents.prefix(columns) }) {
            guard !pending.isEmpty else { break }
            let upToEnd = pending.prefix { $0.source.lowerBound < NSMaxRange(range) }
            let matches = upToEnd.filter { range.location <= $0.source.lowerBound && $0.source.upperBound <= NSMaxRange(range) }
            pending.removeFirst(upToEnd.count)
            if !matches.isEmpty, let cell = Self.citationCell(in: source as NSString, range: range, markers: matches) {
                cells[range] = cell
            }
        }
        return cells
    }

    private static func citationCell(in source: NSString, range: NSRange,
                                     markers: [ReaderAINoteInlineCitations.Marker]) -> CitationCell? {
        var markdown = ""
        var byteCount = 0
        var copied = range.location
        var generated: [URL: (Range<Int>, ReaderAINoteInlineCitations.Link)] = [:]
        func append(_ value: String) {
            markdown += value
            byteCount += value.utf8.count
        }
        func copy(upTo end: Int) {
            let raw = source.substring(with: NSRange(copied..<end))
            append(raw.replacingOccurrences(of: #"\|"#, with: "|"))
        }
        for marker in markers {
            copy(upTo: marker.source.lowerBound)
            let link = marker.link
            let label = #"\[\#(link.source.number)\]"#
            append("[")
            generated[link.url] = (byteCount..<(byteCount + label.utf8.count), link)
            append(label)
            append("](\(link.url.absoluteString))")
            copied = marker.source.upperBound
        }
        copy(upTo: NSMaxRange(range))
        let options = AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace,
                                                               appliesSourcePositionAttributes: true)
        guard let parsed = try? AttributedString(markdown: markdown, options: options) else { return nil }
        var text = AttributedString()
        var links: [URL: ReaderAINoteInlineCitations.Link] = [:]
        for run in parsed.runs {
            var piece = AttributedString(parsed[run.range])
            if let url = run.link, let (expected, link) = generated[url], let position = run.markdownSourcePosition,
               position.startLine == 1, position.endLine == 1,
               (position.startColumn - 1)..<position.endColumn == expected,
               String(piece.characters) == link.label {
                links[url] = link
            } else {
                // A Markdown-authored destination cannot impersonate a generated citation.
                piece.link = nil
            }
            text += piece
        }
        return links.isEmpty ? nil : CitationCell(text: text, links: links)
    }
}
