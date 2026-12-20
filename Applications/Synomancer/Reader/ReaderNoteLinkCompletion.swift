import Foundation

struct ReaderNoteLinkCompletion {
    struct Choice: Identifiable {
        let destination: ReaderNoteWikiLink.Destination
        let label: String
        let reference: String

        var id: ReaderNoteWikiLink.Destination.ID { destination.id }
    }

    let range: NSRange
    let query: String
    let anchor: ReaderNoteWikiLink.Anchor?

    init?(in markdown: String, selection: [NSRange]) {
        guard selection.count == 1, let caret = selection.first, caret.length == 0,
              caret.location >= 2, Range(caret, in: markdown) != nil else { return nil }
        let text = markdown as NSString
        let prefix = text.lineRange(for: NSRange(location: caret.location - 1, length: 0))
        let opening = text.range(of: "[[", options: .backwards, range: NSRange(prefix.location..<caret.location))
        guard opening.location != NSNotFound else { return nil }
        let typed = text.substring(with: NSRange(NSMaxRange(opening)..<caret.location))
        let invalid = CharacterSet(charactersIn: "[]\r\n")
        guard typed.rangeOfCharacter(from: invalid) == nil else { return nil }

        let lineEnd = NSMaxRange(prefix)
        let trailing = NSRange(caret.location..<max(caret.location, lineEnd))
        let close = text.range(of: "]]", range: trailing)
        let replacesExisting = close.location != NSNotFound && text.rangeOfCharacter(
            from: invalid, range: NSRange(caret.location..<close.location)).location == NSNotFound
        let end = replacesExisting ? NSMaxRange(close) : caret.location
        let replacement = NSRange(opening.location..<end)
        guard let replaced = Range(replacement, in: markdown) else { return nil }

        // Let the rendered Markdown parser determine whether this position is prose, even for an unfinished link.
        let probe = "[[Synomancer link completion]]"
        let prospective = markdown.replacingCharacters(in: replaced, with: probe)
        guard ReaderNoteWikiLink.matches(in: ReaderMarkdownDocument(prospective)).contains(where: {
            $0.source == NSRange(location: opening.location, length: probe.utf16.count)
        }) else { return nil }

        range = replacement
        if let separator = typed.firstIndex(where: { $0 == "#" || $0 == "^" }) {
            query = String(typed[..<separator])
            let value = String(typed[typed.index(after: separator)...])
            if typed[separator] == "^" { anchor = .block(value) }
            else if value.hasPrefix("^") { anchor = .block(String(value.dropFirst())) }
            else { anchor = .heading(value) }
        } else {
            query = typed
            anchor = nil
        }
    }

    func choices(origin: ReaderNoteRevision, notes: [ReaderPersonalNote], notebooks: [ReaderNotebook]) -> [Choice] {
        struct Candidate {
            let note: ReaderPersonalNote
            let shelf: String
            let title: String
            let path: String?
            let rank: Int
        }
        let shelves = Dictionary(notebooks.map { ($0.id, $0.name) }, uniquingKeysWith: { first, _ in first })
        let term = ReaderNoteWikiLink.pathKey(query)
        var counts: [String: Int] = [:]
        var ranked: [Candidate] = []
        for note in notes where note.current.isPrivate == origin.isPrivate {
            let shelf = shelves[note.notebookID] ?? ReaderNotebook.defaultNotebook.name
            let names = note.linkNames(shelf: shelf)
            // Count each destination once, even when an alias repeats its title or path.
            for key in names.keys { counts[key, default: 0] += 1 }
            if anchor != nil, term.isEmpty, note.id != origin.noteID { continue }
            let rank: Int
            if names.keys.contains(term) { rank = 0 }
            else if term.isEmpty || names.keys.contains(where: { $0.hasPrefix(term) }) { rank = 1 }
            else if names.keys.contains(where: { $0.contains(term) }) { rank = 2 }
            else { continue }
            ranked.append(Candidate(note: note, shelf: shelf, title: names.title, path: names.path, rank: rank))
        }
        ranked.sort { left, right in
            if left.rank != right.rank { return left.rank < right.rank }
            let order = left.title.localizedStandardCompare(right.title)
            if order != .orderedSame { return order == .orderedAscending }
            return (left.shelf, left.note.id.uuidString) < (right.shelf, right.note.id.uuidString)
        }

        var choices: [Choice] = []
        for entry in ranked {
            let noteReference = Self.referenceName(title: entry.title, shelf: entry.shelf, id: entry.note.id,
                                                   path: entry.path) { counts[ReaderNoteWikiLink.pathKey($0)] == 1 }
            choices += self.choices(in: entry.note, shelf: entry.shelf, reference: noteReference, limit: 40 - choices.count)
            if choices.count == 40 { break }
        }
        return choices
    }

    static func referenceName(title: String, shelf: String, id: UUID, path: String? = nil, unique: (String) -> Bool) -> String {
        let invalid = CharacterSet(charactersIn: "#^[]").union(.newlines)
        let names = [title] + (path.map { [$0] } ?? []) + [shelf + "/" + title]
        for name in names where name.rangeOfCharacter(from: invalid) == nil && unique(name) {
            return name
        }
        return id.uuidString + ".md"
    }

    private func choices(in note: ReaderPersonalNote, shelf: String, reference: String, limit: Int) -> [Choice] {
        let revision = note.current
        func choice(label: String, suffix: String = "", bytes: Range<Int>? = nil, line: Int? = nil) -> Choice {
            .init(destination: .init(id: .init(revision: revision.id, sourceBytes: bytes), noteID: note.id,
                                     title: note.displayTitle, notebook: shelf, line: line),
                  label: label, reference: "[[" + reference + suffix + "]]")
        }
        guard let anchor else { return [choice(label: note.displayTitle)] }
        let markdown = revision.markdown
        let document = ReaderMarkdownDocument(markdown)
        let lines = ReaderMarkdownDocument.sourceLineStarts(in: Array(revision.source))
        let visible = document.text as NSString
        var result: [Choice] = []
        for block in document.blocks {
            guard let bytes = ReaderNoteWikiLink.sourceBytes(of: block, in: markdown),
                  let sourceBlock = revision.blocks.first(where: { $0.start <= bytes.lowerBound && bytes.upperBound <= $0.end }) else { continue }
            let label = visible.substring(with: NSRange(block.range)).trimmingCharacters(in: .whitespacesAndNewlines)
            let line = lines.firstIndex { $0 > bytes.lowerBound } ?? lines.count
            let filter: String
            let suffix: String
            let selection: Range<Int>
            switch anchor {
            case .heading(let name):
                guard case .header = block.kind else { continue }
                filter = name
                let safeHeading = !label.hasPrefix("^") && label.rangeOfCharacter(from: CharacterSet(charactersIn: "[]").union(.newlines)) == nil
                suffix = safeHeading ? "#" + label : "^" + sourceBlock.id.uuidString
                selection = bytes
            case .block(let name):
                guard case .paragraph = block.kind else { continue }
                filter = name
                suffix = "^" + sourceBlock.id.uuidString
                selection = sourceBlock.start..<sourceBlock.end
            }
            let needle = ReaderNoteWikiLink.key(filter)
            guard !label.isEmpty, needle.isEmpty || ReaderNoteWikiLink.key(label).contains(needle)
                || ReaderNoteWikiLink.key(sourceBlock.id.uuidString).hasPrefix(needle) else { continue }
            let preview = String(label.split(whereSeparator: \.isNewline).first?.prefix(100) ?? "")
            let candidate = choice(label: preview, suffix: suffix, bytes: selection, line: line)
            if !result.contains(where: { $0.id == candidate.id }) { result.append(candidate) }
            if result.count == limit { break }
        }
        return result
    }
}

extension ReaderPersonalNote {
    func linkNames(shelf: String) -> (title: String, aliases: [String], path: String?, keys: Set<String>) {
        let title = displayTitle
        let lines = current.linkFrontMatter
        let aliases = ReaderNoteRevision.linkAliases(in: lines)
        let path = ReaderNoteRevision.declaredMarkdownPath(in: lines)
        var keys = Set(aliases.map(ReaderNoteWikiLink.pathKey))
        keys.insert(ReaderNoteWikiLink.pathKey(title))
        keys.insert(ReaderNoteWikiLink.pathKey(shelf + "/" + title))
        keys.insert(ReaderNoteWikiLink.pathKey(id.uuidString))
        if let path { keys.insert(ReaderNoteWikiLink.pathKey(path)) }
        return (title, aliases, path, keys)
    }
}

extension ReaderNoteRevision {
    var declaredMarkdownPath: String? { Self.declaredMarkdownPath(in: linkFrontMatter) }
    var linkAliases: [String] { Self.linkAliases(in: linkFrontMatter) }

    fileprivate static func declaredMarkdownPath(in lines: [Substring]) -> String? {
        let key = "path:"
        guard let line = lines.first(where: { $0.hasPrefix(key) }),
              let path = Self.cleanedScalar(String(line.dropFirst(key.count))),
              path.lowercased().hasSuffix(".md"), path.utf8.count <= 1024,
              path.rangeOfCharacter(from: CharacterSet(charactersIn: "\\:#^[]").union(.controlCharacters)) == nil,
              path.split(separator: "/", omittingEmptySubsequences: false).allSatisfy({
                  !$0.isEmpty && $0 != "." && $0 != ".." && ReaderNoteWikiLink.trim($0) == $0
              }) else { return nil }
        return path
    }

    /// Accept the common Markdown front matter scalar, inline list, and indented list forms.
    fileprivate static func linkAliases(in lines: [Substring]) -> [String] {
        guard let key = lines.firstIndex(where: { $0.hasPrefix("aliases:") }) else { return [] }
        let value = ReaderNoteWikiLink.trim(lines[key].dropFirst(8))
        if value.hasPrefix("["), value.hasSuffix("]") {
            return Self.inlineLinkAliases(value.dropFirst().dropLast())
        }
        if !value.isEmpty { return Self.cleanedScalar(value).map { [$0] } ?? [] }
        return lines.dropFirst(key + 1).prefix { $0.isEmpty || $0.first == " " || $0.first == "\t" }.compactMap { line in
            let item = ReaderNoteWikiLink.trim(line)
            guard item.hasPrefix("- ") else { return nil }
            return Self.cleanedScalar(String(item.dropFirst(2)))
        }
    }

    fileprivate var linkFrontMatter: [Substring] {
        guard source.starts(with: "---".utf8) else { return [] }
        var remaining = markdown[...]
        guard let first = remaining.firstIndex(where: \.isNewline),
              ReaderNoteWikiLink.trim(remaining[..<first]) == "---" else { return [] }
        remaining = remaining[remaining.index(after: first)...]
        var lines: [Substring] = []
        while !remaining.isEmpty {
            let end = remaining.firstIndex(where: \.isNewline) ?? remaining.endIndex
            let line = remaining[..<end]
            let trimmed = ReaderNoteWikiLink.trim(line)
            if trimmed == "---" || trimmed == "..." { return lines }
            guard end != remaining.endIndex else { break }
            lines.append(line)
            remaining = remaining[remaining.index(after: end)...]
        }
        return []
    }

    private static func inlineLinkAliases(_ value: Substring) -> [String] {
        var aliases: [String] = []
        var quote: Character?
        var escaped = false
        var start = value.startIndex
        for index in value.indices {
            let character = value[index]
            if escaped { escaped = false; continue }
            if quote == "\"", character == "\\" { escaped = true; continue }
            if let active = quote {
                if active == character { quote = nil }
            } else if character == "\"" || character == "'" {
                quote = character
            } else if character == "," {
                if let alias = cleanedScalar(String(value[start..<index])) { aliases.append(alias) }
                start = value.index(after: index)
            }
        }
        guard quote == nil else { return [] }
        if let alias = cleanedScalar(String(value[start...])) { aliases.append(alias) }
        return aliases
    }

    private static func cleanedScalar(_ raw: String) -> String? {
        let value = ReaderNoteWikiLink.trim(raw)
        guard !value.isEmpty else { return nil }
        if value.hasPrefix("\"") { return try? JSONDecoder().decode(String.self, from: Data(value.utf8)) }
        if value.hasPrefix("'") {
            guard value.count >= 2, value.hasSuffix("'") else { return nil }
            return value.dropFirst().dropLast().replacingOccurrences(of: "''", with: "'")
        }
        return value.range(of: " #").map { ReaderNoteWikiLink.trim(value[..<$0.lowerBound]) } ?? value
    }
}
