import Foundation

struct ReaderNoteWikiLink: Codable, Equatable, Sendable {
    enum Anchor: Codable, Equatable, Sendable {
        case heading(String)
        case block(String)
    }

    struct Match: Equatable, Sendable {
        let target: ReaderNoteWikiLink
        let display: NSRange
        let source: NSRange

        func sourceBytes(in markdown: String) -> Range<Int>? {
            guard let range = Range(source, in: markdown) else { return nil }
            let utf8 = markdown.utf8
            let lower = utf8.distance(from: utf8.startIndex, to: range.lowerBound)
            let upper = utf8.distance(from: utf8.startIndex, to: range.upperBound)
            return lower..<upper
        }

        func resolve(from source: ReaderPersonalNote, revision: ReaderNoteRevision, markdown: String,
                     notes: [ReaderPersonalNote], notebooks: [ReaderNotebook]) -> Resolution? {
            guard source.id == revision.noteID, source.current.isPrivate == revision.isPrivate,
                  let span = sourceBytes(in: markdown) else { return nil }
            if let binding = revision.linkBinding(at: span, in: Data(markdown.utf8)) {
                let destination = binding.destination(from: revision, notes: notes, notebooks: notebooks)
                return .init(alreadyBound: true, destinations: destination.map { [$0] } ?? [], source: span)
            }
            return .init(alreadyBound: false, destinations: target.destinations(from: source, notes: notes, notebooks: notebooks),
                         source: span)
        }
    }

    struct Resolution {
        let alreadyBound: Bool
        let destinations: [Destination]
        let source: Range<Int>
    }

    struct Destination: Identifiable, Equatable, Sendable {
        struct ID: Hashable, Sendable {
            let revision: UUID
            let sourceBytes: Range<Int>?
        }

        let id: ID
        let noteID: UUID
        let title: String
        let notebook: String
        let line: Int?
    }

    let name: String
    let anchor: Anchor?

    private static let brackets = try! NSRegularExpression(pattern: #"\[\[([^\[\]\r\n]+)\]\]"#)

    private init?(_ reference: String) {
        let split = reference.firstIndex(where: { $0 == "#" || $0 == "^" }) ?? reference.endIndex
        name = Self.trim(String(reference[..<split]))
        if split < reference.endIndex {
            let delimiter = reference[split]
            var value = Self.trim(String(reference[reference.index(after: split)...]))
            let isBlock = delimiter == "^" || value.hasPrefix("^")
            if delimiter == "#", isBlock { value.removeFirst() }
            value = Self.trim(value)
            guard !value.isEmpty else { return nil }
            anchor = isBlock ? .block(value) : .heading(value)
        } else {
            guard !name.isEmpty else { return nil }
            anchor = nil
        }
    }

    static func matches(in document: ReaderMarkdownDocument, embeds: Bool = false,
                        excludingAIAnswerRanges answerRanges: [Range<Int>] = []) -> [Match] {
        guard document.text.contains("[[") else { return [] }
        let source = document.source as NSString
        let display = document.text as NSString
        return document.blocks.flatMap { block -> [Match] in
            switch block.kind {
            case .paragraph, .header: break
            default: return []
            }
            return block.runs.flatMap { run -> [Match] in
                guard let rawRange = run.sourceRange, rawRange.count >= 5, !run.style.contains(.code),
                      run.formula == nil, run.noteImage == nil, run.link == nil,
                      document.revealedSource != NSRange(rawRange) else { return [] }
                let raw = source.substring(with: NSRange(rawRange))
                guard raw.contains("[[") else { return [] }
                var cursor = run.range.lowerBound
                return brackets.matches(in: raw, range: NSRange(location: 0, length: rawRange.count)).compactMap { match in
                    let opening = rawRange.lowerBound + match.range.location
                    let embedded = opening > 0 && source.character(at: opening - 1) == 33
                    let start = embedded ? opening - 1 : opening
                    let span = NSRange(start..<(opening + match.range.length))
                    guard start >= rawRange.lowerBound else { return nil }
                    let literal = source.substring(with: span)
                    let visible = display.range(of: literal, options: .literal, range: NSRange(cursor..<run.range.upperBound))
                    guard visible.location != NSNotFound else { return nil }
                    cursor = NSMaxRange(visible)
                    guard embedded == embeds, !isEscaped(at: span.location, in: source),
                          let target = Self((raw as NSString).substring(with: match.range(at: 1))) else { return nil }
                    let link = Match(target: target, display: visible, source: span)
                    if !answerRanges.isEmpty, ReaderAICitationReview.isCitationMarker(literal),
                       let bytes = link.sourceBytes(in: document.source),
                       answerRanges.contains(where: { $0.lowerBound <= bytes.lowerBound && bytes.upperBound <= $0.upperBound }) {
                        return nil
                    }
                    return link
                }
            }
        }
    }

    private static func isEscaped(at offset: Int, in source: NSString) -> Bool {
        var start = offset
        while start > 0, source.character(at: start - 1) == 92 { start -= 1 }
        return (offset - start) % 2 == 1
    }

    func destinations(from origin: ReaderPersonalNote, notes: [ReaderPersonalNote],
                      notebooks: [ReaderNotebook]) -> [Destination] {
        destinations(from: origin.id, isPrivate: origin.current.isPrivate, notes: notes, notebooks: notebooks)
    }

    func destinations(from origin: UUID, isPrivate: Bool, notes: [ReaderPersonalNote],
                      notebooks: [ReaderNotebook]) -> [Destination] {
        let query = Self.pathKey(name)
        return notes.flatMap { note -> [Destination] in
            guard note.current.isPrivate == isPrivate else { return [] }
            let notebook = notebooks.first { $0.id == note.notebookID }?.name ?? ReaderNotebook.defaultNotebook.name
            let title = note.displayTitle
            let aliases = [title, notebook + "/" + title, note.id.uuidString] + note.current.linkAliases
                + (note.current.declaredMarkdownPath.map { [$0] } ?? [])
            guard query.isEmpty ? note.id == origin : aliases.contains(where: { Self.pathKey($0) == query }) else { return [] }
            let revision = note.current
            guard let anchor else {
                return [Destination(id: .init(revision: revision.id, sourceBytes: nil), noteID: note.id,
                                    title: title, notebook: notebook, line: nil)]
            }
            let markdown = revision.markdown
            let lines = ReaderMarkdownDocument.sourceLineStarts(in: Array(revision.source))
            return Self.sourceRanges(for: anchor, in: revision, markdown: markdown).map { bytes in
                Destination(id: .init(revision: revision.id, sourceBytes: bytes), noteID: note.id,
                            title: title, notebook: notebook, line: lines.firstIndex(where: { $0 > bytes.lowerBound }) ?? lines.count)
            }
        }
    }

    private static func sourceRanges(for anchor: Anchor, in revision: ReaderNoteRevision,
                                     markdown: String) -> [Range<Int>] {
        if case .block(let value) = anchor, let id = UUID(uuidString: value),
           let block = revision.blocks.first(where: { $0.id == id }) {
            return [block.start..<block.end]
        }
        let document = ReaderMarkdownDocument(markdown)
        let visible = document.text as NSString
        return document.blocks.compactMap { block in
            let text = trim(visible.substring(with: NSRange(block.range)))
            switch anchor {
            case .heading(let name):
                guard case .header = block.kind, key(text) == key(name) else { return nil }
            case .block(let marker):
                guard case .paragraph = block.kind, text == "^" + marker || text.hasSuffix(" ^" + marker) else { return nil }
            }
            return sourceBytes(of: block, in: markdown)
        }
    }

    static func sourceBytes(of block: ReaderMarkdownDocument.Block, in markdown: String) -> Range<Int>? {
        let spans = block.runs.compactMap(\.sourceRange)
        guard let start = spans.first?.lowerBound, let end = spans.last?.upperBound,
              let range = Range(NSRange(start..<end), in: markdown) else { return nil }
        let utf8 = markdown.utf8
        return utf8.distance(from: utf8.startIndex, to: range.lowerBound)..<utf8.distance(from: utf8.startIndex, to: range.upperBound)
    }

    static func trim(_ string: some StringProtocol) -> String { string.trimmingCharacters(in: .whitespaces) }

    static func key(_ string: String) -> String {
        trim(string).precomposedStringWithCanonicalMapping.folding(options: .caseInsensitive, locale: Locale(identifier: "en_US_POSIX"))
    }

    static func pathKey(_ string: String) -> String {
        var normalized = key(string)
        if normalized.hasPrefix("./") { normalized.removeFirst(2) }
        if normalized.hasSuffix(".md") { normalized.removeLast(3) }
        return normalized
    }
}

struct ReaderNoteLinkBinding: Codable, Equatable, Sendable {
    struct Block: Codable, Equatable, Sendable {
        let id: UUID
        let selection: Range<Int>?
    }

    var noteBytes: Range<Int>
    let targetNoteID: UUID
    let targetBlock: Block?

    init(source: Range<Int>, targetNoteID: UUID, targetBlock: Block?) {
        noteBytes = source
        self.targetNoteID = targetNoteID
        self.targetBlock = targetBlock
    }

    init?(source: Range<Int>, destination: ReaderNoteWikiLink.Destination, revision: ReaderNoteRevision) {
        guard revision.id == destination.id.revision, revision.noteID == destination.noteID else { return nil }
        noteBytes = source
        targetNoteID = destination.noteID
        if let selection = destination.id.sourceBytes {
            guard let block = revision.blocks.first(where: { $0.start <= selection.lowerBound && selection.upperBound <= $0.end }) else { return nil }
            let relative = selection == block.start..<block.end ? nil
                : (selection.lowerBound - block.start)..<(selection.upperBound - block.start)
            targetBlock = Block(id: block.id, selection: relative)
        } else {
            targetBlock = nil
        }
    }

    func destination(from origin: ReaderNoteRevision, notes: [ReaderPersonalNote],
                     notebooks: [ReaderNotebook]) -> ReaderNoteWikiLink.Destination? {
        guard let note = notes.first(where: { $0.id == targetNoteID && $0.current.isPrivate == origin.isPrivate }) else { return nil }
        let revision = note.current
        var bytes: Range<Int>?
        if let targetBlock {
            guard let block = revision.blocks.first(where: { $0.id == targetBlock.id }) else { return nil }
            let relative = targetBlock.selection ?? 0..<(block.end - block.start)
            guard relative.lowerBound >= 0, !relative.isEmpty, relative.upperBound <= block.end - block.start else { return nil }
            let range = (block.start + relative.lowerBound)..<(block.start + relative.upperBound)
            guard String(data: revision.source.subdata(in: range), encoding: .utf8) != nil else { return nil }
            bytes = range
        }
        let notebook = notebooks.first(where: { $0.id == note.notebookID })?.name ?? ReaderNotebook.defaultNotebook.name
        return .init(id: .init(revision: revision.id, sourceBytes: bytes), noteID: note.id,
                     title: note.displayTitle, notebook: notebook, line: nil)
    }

    static func validLinkRanges(in source: Data) -> Set<Range<Int>> {
        let markdown = String(decoding: source, as: UTF8.self)
        let matches = ReaderNoteWikiLink.matches(in: ReaderMarkdownDocument(markdown))
        return Set(matches.compactMap { $0.sourceBytes(in: markdown) })
    }

    static func preservingAppend(from original: ReaderNoteRevision, in edited: Data) -> [Self] {
        guard let bindings = original.wikiLinkBindings, edited.starts(with: original.source) else { return [] }
        let valid = validLinkRanges(in: edited)
        return bindings.filter { valid.contains($0.noteBytes) }
    }

    static func preserving(_ bindings: [Self], from original: ReaderNoteRevision, in edited: Data,
                           editedBlocks: [ReaderNoteRevision.Block]) -> [Self] {
        guard !bindings.isEmpty, edited != original.source else { return bindings }
        let ranges = relocatedRanges(bindings.map(\.noteBytes), valid: validLinkRanges(in: edited),
                                    from: original, in: edited, editedBlocks: editedBlocks)
        return bindings.compactMap { binding in
            guard let range = ranges[binding.noteBytes] else { return nil }
            var updated = binding
            updated.noteBytes = range
            return updated
        }.sorted { $0.noteBytes.lowerBound < $1.noteBytes.lowerBound }
    }

    static func relocatedRanges(_ ranges: [Range<Int>], valid: Set<Range<Int>>, from original: ReaderNoteRevision,
                                in edited: Data, editedBlocks: [ReaderNoteRevision.Block]) -> [Range<Int>: Range<Int>] {
        let edit = ReaderNoteByteEdit(original: original.source, edited: edited)
        let blocks = Dictionary(uniqueKeysWithValues: editedBlocks.map { ($0.id, $0) })
        let candidates = ranges.compactMap { previous -> (Range<Int>, Range<Int>)? in
            let oldBlock = original.blocks.first { $0.start <= previous.lowerBound && previous.upperBound <= $0.end }
            let unchangedBlock = oldBlock.flatMap { old in blocks[old.id].map { new in (old, new) } }
            let relocated: Range<Int>?
            if let (old, new) = unchangedBlock {
                let shift = new.start - old.start
                relocated = (previous.lowerBound + shift)..<(previous.upperBound + shift)
            } else {
                relocated = edit.relocated(previous)
            }
            guard let relocated, valid.contains(relocated), original.source[previous].elementsEqual(edited[relocated]) else { return nil }
            return (previous, relocated)
        }
        // Two source occurrences must never claim the same surviving occurrence.
        let occurrences = Dictionary(grouping: candidates, by: \.1)
        return Dictionary(uniqueKeysWithValues: candidates.filter { occurrences[$0.1]?.count == 1 })
    }
}
