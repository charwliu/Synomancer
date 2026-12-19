import Foundation

/// Immutable, rebuildable projections of the current Markdown revision.
struct ReaderNoteLinkIndex: Codable, Sendable {
    static let cacheVersion = 2

    struct Link: Codable, Sendable {
        let range: Range<Int>
        let target: ReaderNoteWikiLink
    }

    private struct Prose: Codable, Sendable {
        let text: String
        let source: Range<Int>
        let exact: Bool
        let precedingWord: Bool
        let followingWord: Bool
    }

    let links: [Link]
    private let prose: [Prose]

    private static let wikiSyntax = try! NSRegularExpression(pattern: #"!?\[\[[^\[\]\r\n]*\]\]"#)
    private static let eastAsian = try! NSRegularExpression(pattern: #"[\p{Han}\p{Hiragana}\p{Katakana}\p{Hangul}]"#)

    init(_ revision: ReaderNoteRevision) {
        let markdown = revision.markdown
        let document = ReaderMarkdownDocument(markdown, inlineNoteImages: true)
        let source = markdown as NSString
        let visible = document.text as NSString
        let bodyStart = Self.bodyStart(in: markdown)
        let wiki = Self.wikiSyntax.matches(in: markdown, range: NSRange(0..<source.length)).map(\.range)
        links = ReaderNoteWikiLink.matches(in: document, excludingAIAnswerRanges: revision.aiAnswerBlocks?.map(\.noteBytes) ?? [])
            .compactMap { match in
                guard match.source.location >= bodyStart, let bytes = match.sourceBytes(in: markdown) else { return nil }
                return Link(range: bytes, target: match.target)
            }
        var prose: [Prose] = []
        var excluded = wiki[...]
        for block in document.blocks where block.code == nil && block.mermaid == nil {
            func index(_ run: ReaderMarkdownDocument.Run, source: Range<Int>, display: Range<Int>) -> Prose {
                let preceding = display.lowerBound > block.range.lowerBound
                    && Self.isWordCharacter(at: display.lowerBound - 1, in: visible)
                let following = display.upperBound < block.range.upperBound
                    && Self.isWordCharacter(at: display.upperBound, in: visible)
                return .init(text: visible.substring(with: NSRange(display)), source: source, exact: run.exact,
                             precedingWord: preceding, followingWord: following)
            }
            for run in block.runs {
                guard let range = run.sourceRange, range.lowerBound >= bodyStart,
                      !run.style.contains(.code), run.formula == nil, run.noteImage == nil, run.link == nil else { continue }
                while let first = excluded.first, NSMaxRange(first) <= range.lowerBound { excluded.removeFirst() }
                let overlaps = excluded.prefix { $0.location < range.upperBound }
                if overlaps.isEmpty {
                    prose.append(index(run, source: range, display: run.range))
                } else if run.exact {
                    let shift = run.range.lowerBound - range.lowerBound
                    var start = range.lowerBound
                    for span in overlaps {
                        if span.location > start {
                            let piece = start..<span.location
                            prose.append(index(run, source: piece, display: (piece.lowerBound + shift)..<(piece.upperBound + shift)))
                        }
                        start = NSMaxRange(span)
                    }
                    if start < range.upperBound {
                        let piece = start..<range.upperBound
                        prose.append(index(run, source: piece, display: (piece.lowerBound + shift)..<(piece.upperBound + shift)))
                    }
                }
            }
        }
        self.prose = prose
    }

    func mentions(in revision: ReaderNoteRevision, names: [String]) -> [ReaderNoteLinks.Passage] {
        let markdown = revision.markdown
        var selected = Set<Range<Int>>()
        var matches: [ReaderNoteLinks.Passage] = []
        for run in prose {
            let text = run.text as NSString
            var ranges: [NSRange] = []
            for term in names {
                var start = 0
                while start < text.length {
                    let hit = text.range(of: term, options: .caseInsensitive, range: NSRange(start..<text.length))
                    guard hit.location != NSNotFound, hit.length > 0 else { break }
                    start = NSMaxRange(hit)
                    guard let found = Range(hit, in: run.text),
                          Self.isWordBoundary(before: found.lowerBound, in: run.text, atStart: true, adjacentWord: run.precedingWord),
                          Self.isWordBoundary(before: found.upperBound, in: run.text, atStart: false, adjacentWord: run.followingWord) else { continue }
                    if run.exact || hit.length == text.length { ranges.append(hit) }
                }
            }
            var previousEnd = 0
            for hit in ranges.sorted(by: { ($0.location, -$0.length) < ($1.location, -$1.length) }) {
                guard hit.location >= previousEnd else { continue }
                let source = run.exact
                    ? NSRange(location: run.source.lowerBound + hit.location, length: hit.length)
                    : NSRange(run.source)
                guard let indices = Range(source, in: markdown) else { continue }
                let utf8 = markdown.utf8
                let bytes = utf8.distance(from: utf8.startIndex, to: indices.lowerBound)..<utf8.distance(from: utf8.startIndex, to: indices.upperBound)
                if selected.insert(bytes).inserted {
                    matches.append(.init(revision: revision, range: bytes, label: text.substring(with: hit)))
                }
                previousEnd = NSMaxRange(hit)
            }
        }
        return matches
    }

    static func bodyStart(in markdown: String) -> Int {
        guard markdown.hasPrefix("---") else { return 0 }
        let lines = markdown.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
        guard lines.first.map(ReaderNoteWikiLink.trim) == "---",
              let end = lines.dropFirst().first(where: { ["---", "..."].contains(ReaderNoteWikiLink.trim($0)) }) else {
            return 0
        }
        let start = end.endIndex == markdown.endIndex ? end.endIndex : markdown.index(after: end.endIndex)
        return start.utf16Offset(in: markdown)
    }

    private static func isWordBoundary(before index: String.Index, in text: String, atStart: Bool, adjacentWord: Bool) -> Bool {
        let edge = atStart ? text[index] : text[text.index(before: index)]
        guard isWordCharacter(edge) else { return true }
        if index == text.startIndex || index == text.endIndex { return !adjacentWord }
        let adjacent = atStart ? text[text.index(before: index)] : text[index]
        return !isWordCharacter(adjacent)
    }

    private static func isWordCharacter(at offset: Int, in text: NSString) -> Bool {
        let range = text.rangeOfComposedCharacterSequence(at: offset)
        return text.substring(with: range).first.map(isWordCharacter) ?? false
    }

    private static func isWordCharacter(_ character: Character) -> Bool {
        guard character.isLetter || character.isNumber || character == "_" else { return false }
        let string = String(character)
        return eastAsian.firstMatch(in: string, range: NSRange(0..<string.utf16.count)) == nil
    }
}

struct ReaderNoteLinks: Sendable {
    struct Passage: Identifiable, Equatable, Sendable {
        struct ID: Hashable, Sendable {
            let revision: UUID
            let range: Range<Int>
        }

        let id: ID
        let noteID: UUID
        let title: String
        let label: String
        let context: String

        init(revision: ReaderNoteRevision, range: Range<Int>, label: String) {
            id = .init(revision: revision.id, range: range)
            noteID = revision.noteID
            title = revision.title.isEmpty ? String(appLocalized: "Untitled Note") : revision.title
            self.label = label
            let excerpt = ReaderCitedNote(revision: revision, sourceBytes: range)
            if let span = excerpt.sourceRange {
                let text = revision.markdown as NSString
                let line = text.lineRange(for: span)
                let start = max(line.location, span.location - 48)
                let end = min(NSMaxRange(line), NSMaxRange(span) + 75)
                let snippet = text.rangeOfComposedCharacterSequences(for: NSRange(start..<end))
                context = text.substring(with: snippet).trimmingCharacters(in: .whitespacesAndNewlines)
            } else {
                context = label
            }
        }
    }

    struct Outgoing: Identifiable, Sendable {
        let passage: Passage
        let destinations: [ReaderNoteWikiLink.Destination]

        var id: Passage.ID { passage.id }
    }

    struct Mention: Identifiable, Equatable, Sendable {
        let passage: Passage
        let candidates: [ReaderNoteWikiLink.Destination]

        var id: Passage.ID { passage.id }
    }

    let outgoing: [Outgoing]
    let backlinks: [Passage]
    let mentions: [Mention]

    struct Space {
        let notes: [ReaderPersonalNote]
        let notebooks: [ReaderNotebook]
        private let labels: [UUID: [String]]
        private let byName: [String: [ReaderPersonalNote]]
        private let byMention: [String: [ReaderPersonalNote]]
        private let byID: [UUID: ReaderPersonalNote]

        init(notes: [ReaderPersonalNote], notebooks: [ReaderNotebook]) {
            self.notes = notes
            self.notebooks = notebooks
            byID = Dictionary(uniqueKeysWithValues: notes.map { ($0.id, $0) })
            let shelfNames = Dictionary(uniqueKeysWithValues: notebooks.map { ($0.id, $0.name) })
            var labels: [UUID: [String]] = [:]
            var byName: [String: [ReaderPersonalNote]] = [:]
            var byMention: [String: [ReaderPersonalNote]] = [:]
            for note in notes {
                let title = note.displayTitle
                let shelf = shelfNames[note.notebookID] ?? ReaderNotebook.defaultNotebook.name
                let aliases = note.current.linkAliases.map(ReaderNoteWikiLink.trim).filter { !$0.isEmpty }
                let names = (note.current.title.isEmpty ? [] : [title]) + aliases
                labels[note.id] = names
                for name in Set(names.map(ReaderNoteWikiLink.key)) {
                    byMention[name, default: []].append(note)
                }
                let paths = note.current.declaredMarkdownPath.map { [$0] } ?? []
                for name in Set((aliases + [title, shelf + "/" + title, note.id.uuidString] + paths).map(ReaderNoteWikiLink.pathKey)) {
                    byName[name, default: []].append(note)
                }
            }
            self.labels = labels
            self.byName = byName
            self.byMention = byMention
        }

        func destinations(for link: ReaderNoteLinkIndex.Link, from note: ReaderPersonalNote,
                          binding: ReaderNoteLinkBinding?) -> [ReaderNoteWikiLink.Destination] {
            if let binding {
                guard let target = byID[binding.targetNoteID],
                      let destination = binding.destination(from: note.current, notes: [target], notebooks: notebooks) else { return [] }
                return [destination]
            }
            let key = ReaderNoteWikiLink.pathKey(link.target.name)
            let candidates = key.isEmpty ? [note] : byName[key] ?? []
            return link.target.destinations(from: note, notes: candidates, notebooks: notebooks)
        }

        func mentions(for target: UUID, from revision: ReaderNoteRevision, in index: ReaderNoteLinkIndex) -> [Mention] {
            index.mentions(in: revision, names: labels[target] ?? []).map { passage in
                let candidates = byMention[ReaderNoteWikiLink.key(passage.label)] ?? []
                return Mention(passage: passage, candidates: candidates.map(destination))
            }
        }

        func reference(for target: ReaderPersonalNote, mention: String) -> String {
            let name = ReaderNoteWikiLink.pathKey(mention)
            let invalid = CharacterSet(charactersIn: "#^[]").union(.newlines)
            if mention.rangeOfCharacter(from: invalid) == nil, targets(named: name) == [target.id] { return mention }
            return ReaderNoteLinkCompletion.referenceName(title: target.displayTitle, shelf: shelf(for: target), id: target.id,
                                                          path: target.current.declaredMarkdownPath) {
                targets(named: ReaderNoteWikiLink.pathKey($0)) == [target.id]
            }
        }

        func destination(_ note: ReaderPersonalNote) -> ReaderNoteWikiLink.Destination {
            .init(id: .init(revision: note.current.id, sourceBytes: nil), noteID: note.id,
                  title: note.displayTitle, notebook: shelf(for: note), line: nil)
        }

        private func targets(named name: String) -> [UUID] { byName[name, default: []].map(\.id) }

        private func shelf(for note: ReaderPersonalNote) -> String {
            notebooks.first(where: { $0.id == note.notebookID })?.name ?? ReaderNotebook.defaultNotebook.name
        }
    }
}
