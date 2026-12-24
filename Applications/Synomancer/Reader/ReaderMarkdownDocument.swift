import Foundation

/// One immutable projection of a Markdown revision into selectable UTF-16 text.
struct ReaderMarkdownDocument {
    struct TaskMarker: Equatable {
        let stateRange: NSRange
        let displayOffset: Int
        let state: String

        var isChecked: Bool { state != " " }

        func toggled(in source: String) -> String? {
            guard let range = Range(stateRange, in: source), source[range] == state else { return nil }
            return source.replacingCharacters(in: range, with: isChecked ? " " : "x")
        }
    }

    struct Run {
        let range: Range<Int>
        let sourceRange: Range<Int>?
        let exact: Bool
        let style: InlinePresentationIntent
        let link: URL?
        let formula: MarkdownMath.Formula?
        let noteImage: ReaderNoteAttachmentReference?
    }

    struct Block {
        let range: Range<Int>
        let displayRange: Range<Int>
        let kind: PresentationIntent.Kind
        let quoted: Bool
        let task: TaskMarker?
        let runs: [Run]
        var table: MarkdownTable? = nil
        var mermaid: Mermaid? = nil
        var code: MarkdownCode? = nil
        var embed: ReaderNoteEmbed? = nil
    }

    struct Mermaid {
        let source: Data
        let edit: EditableBlock
        let rendered: Bool
    }

    private typealias EmptyFence = MarkdownParser.EmptyFence
    private typealias SourceCoordinates = MarkdownParser.SourceCoordinates

    struct EditableBlock: Equatable {
        enum Kind: Equatable { case formula, code, diagram, embed }

        let kind: Kind
        let sourceRange: NSRange

        func text(in source: String) -> String? {
            Range(sourceRange, in: source).map { String(source[$0]) }
        }

        func replacing(in source: String, expecting expected: String, with replacement: String) -> String? {
            guard source.utf8.elementsEqual(expected.utf8), let range = Range(sourceRange, in: source) else { return nil }
            return source.replacingCharacters(in: range, with: replacement)
        }
    }

    let source: String
    let text: String
    let blocks: [Block]
    let hasRenderedMath: Bool
    let revealedSource: NSRange?
    private let aiCitations: ReaderAINoteInlineCitations?

    init(_ source: String, inlineNoteImages: Bool = false, inlineTables: Bool = false, inlineEmbeds: Bool = false,
         renderedMermaid: Set<Data>? = nil, aiCitationRevision: ReaderNoteRevision? = nil) {
        let original = MarkdownParser.parseNote(source)
        let math = MarkdownParser.math(in: source, parsed: original)
        let parsed = math.map { MarkdownParser.parseNote($0.projected) } ?? original
        var builder = Builder(source: source, math: math)
        for run in parsed.runs {
            let noteImage = inlineNoteImages ? run.imageURL.flatMap { ReaderNoteAttachmentReference(url: $0, isImage: true) } : nil
            builder.append(String(parsed[run.range].characters), presentation: run.presentationIntent,
                           style: run.inlinePresentationIntent ?? [], link: run.link, position: run.markdownSourcePosition,
                           noteImage: noteImage)
        }
        builder.finishBlock()
        let citedProse: Self? = if let revision = aiCitationRevision, revision.aiAnswerBlocks?.isEmpty == false {
            Self(source: source, text: builder.text, blocks: builder.blocks, revealedSource: nil)
                .projectingAICitations(from: revision)
        } else { nil }
        let prose = (citedProse?.text ?? builder.text, citedProse?.blocks ?? builder.blocks)
        let tables = inlineTables ? MarkdownTable.recognized(in: source, parsed: original) : []
        var projection = tables.isEmpty ? prose : Self.projectTables(tables, from: prose.0, blocks: prose.1)
        if let renderedMermaid {
            projection = Self.projectCodeBlocks(in: source, from: projection.0, blocks: projection.1, rendered: renderedMermaid)
        }
        if inlineEmbeds {
            let current = Self(source: source, text: projection.0, blocks: projection.1, revealedSource: nil)
            let embeds = ReaderNoteEmbed.matches(in: current)
            if !embeds.isEmpty { projection = Self.projectEmbeds(embeds, in: current) }
        }
        self = Self(source: source, text: projection.0, blocks: projection.1, revealedSource: nil,
                    aiCitations: citedProse?.aiCitations)
    }

    private init(source: String, text: String, blocks: [Block], revealedSource: NSRange?,
                 aiCitations: ReaderAINoteInlineCitations? = nil) {
        self.source = source
        self.text = text
        self.blocks = blocks
        self.revealedSource = revealedSource
        self.aiCitations = aiCitations
        hasRenderedMath = blocks.contains { $0.runs.contains { $0.formula?.expression != nil } }
    }

    func projectingAICitations(from revision: ReaderNoteRevision?) -> Self {
        guard let revision, let answers = revision.aiAnswerBlocks, !answers.isEmpty else { return self }
        let citations = ReaderAINoteInlineCitations(document: self, revision: revision, answers: answers)
        guard !citations.markers.isEmpty else {
            return Self(source: source, text: text, blocks: blocks, revealedSource: revealedSource, aiCitations: citations)
        }
        var markers = citations.markers[...]
        let original = text as NSString
        var projected = ""
        var copied = 0
        var shift = 0
        func copyText(upTo end: Int) {
            projected += original.substring(with: NSRange(copied..<end))
            copied = end
        }
        let newBlocks = blocks.map { block -> Block in
            guard let first = markers.first, first.display.lowerBound < block.range.upperBound else {
                return block.shiftingDisplay(by: shift)
            }
            let start = block.range.lowerBound + shift
            let displayStart = block.displayRange.lowerBound + shift
            let task = block.task.map {
                TaskMarker(stateRange: $0.stateRange, displayOffset: $0.displayOffset + shift, state: $0.state)
            }
            let runs = block.runs.flatMap { run -> [Run] in
                var parts: [Run] = []
                var lower = run.range.lowerBound
                func appendText(upTo end: Int) {
                    guard lower < end else { return }
                    parts.append(run.slice(lower..<end, shiftingDisplayBy: shift))
                }
                while let marker = markers.first, run.range.contains(marker.display.lowerBound) {
                    appendText(upTo: marker.display.lowerBound)
                    copyText(upTo: marker.display.lowerBound)
                    let label = marker.link.label
                    projected += label
                    let labelStart = marker.display.lowerBound + shift
                    let labelRange = labelStart..<(labelStart + label.utf16.count)
                    parts.append(.init(range: labelRange, sourceRange: marker.source, exact: false,
                                       style: run.style, link: marker.link.url, formula: nil, noteImage: nil))
                    lower = marker.display.upperBound
                    copied = lower
                    shift += labelRange.count - marker.display.count
                    markers.removeFirst()
                }
                appendText(upTo: run.range.upperBound)
                return parts
            }
            return .init(range: start..<(block.range.upperBound + shift),
                         displayRange: displayStart..<(block.displayRange.upperBound + shift),
                         kind: block.kind, quoted: block.quoted, task: task, runs: runs,
                         table: block.table, mermaid: block.mermaid, code: block.code, embed: block.embed)
        }
        copyText(upTo: original.length)
        return Self(source: source, text: projected, blocks: newBlocks, revealedSource: revealedSource,
                    aiCitations: citations)
    }

    func aiCitation(for run: Run) -> ReaderAINoteInlineCitations.Link? { aiCitations?.target(in: run) }

    func aiCitation(at offset: Int, url: URL? = nil) -> ReaderAINoteInlineCitations.Link? {
        guard let block = blocks.first(where: { $0.range.contains(offset) }),
              let run = block.runs.first(where: { $0.range.contains(offset) }),
              let target = aiCitation(for: run), url == nil || target.url == url else { return nil }
        return target
    }

    func hasSameAICitations(as other: Self) -> Bool { aiCitations == other.aiCitations }

    func aiCitationMarkers(in sourceRange: NSRange) -> [ReaderAINoteInlineCitations.Marker] {
        aiCitations?.markers.filter {
            sourceRange.location <= $0.source.lowerBound && $0.source.upperBound <= NSMaxRange(sourceRange)
        } ?? []
    }

    func previewWikiLinks() -> [ReaderNoteWikiLink.Match] {
        ReaderNoteWikiLink.matches(in: self, excludingAIAnswerRanges: aiCitations?.answerRanges ?? [])
    }

    private static func projectEmbeds(_ embeds: [ReaderNoteEmbed], in document: Self) -> (String, [Block]) {
        let display = document.text as NSString
        let source = document.source as NSString
        var text = ""
        var blocks: [Block] = []
        var offset = 0
        var remaining = embeds[...]

        func append(_ value: String, block: Block) {
            if !blocks.isEmpty {
                text += "\n"
                offset += 1
            }
            blocks.append(block.shiftingDisplay(by: offset - block.displayRange.lowerBound))
            text += value
            offset += value.utf16.count
        }

        for block in document.blocks {
            let matches = remaining.prefix { $0.match.display.location < block.range.upperBound }
            guard !matches.isEmpty else {
                append(display.substring(with: NSRange(block.displayRange)), block: block)
                continue
            }
            remaining.removeFirst(matches.count)
            var start = block.displayRange.lowerBound
            var after: ReaderNoteEmbed?
            func appendProse(to end: Int, before next: ReaderNoteEmbed?) {
                guard start < end else { return }
                let displayRange = start..<end
                let value = display.substring(with: NSRange(displayRange))
                guard !value.allSatisfy(\.isWhitespace) else { return }
                let runs = block.runs.compactMap { run -> Run? in
                    guard run.range.overlaps(displayRange) else { return nil }
                    let piece = run.range.clamped(to: displayRange)
                    guard let raw = run.sourceRange, piece != run.range else { return run }
                    let lower = piece.lowerBound == run.range.lowerBound ? raw.lowerBound : after.map { NSMaxRange($0.match.source) } ?? raw.lowerBound
                    let upper = piece.upperBound == run.range.upperBound ? raw.upperBound : next?.match.source.location ?? raw.upperBound
                    guard lower < upper else { return nil }
                    let mapped = lower..<upper
                    let exact = source.substring(with: NSRange(mapped)).utf8.elementsEqual(display.substring(with: NSRange(piece)).utf8)
                    return .init(range: piece, sourceRange: mapped, exact: exact, style: run.style, link: run.link,
                                 formula: run.formula, noteImage: run.noteImage)
                }
                let content = max(start, block.range.lowerBound)..<end
                let task = block.task.flatMap { displayRange.contains($0.displayOffset) ? $0 : nil }
                append(value, block: .init(range: content, displayRange: displayRange, kind: block.kind, quoted: block.quoted,
                                           task: task, runs: runs))
            }
            for embed in matches {
                appendProse(to: embed.match.display.location, before: embed)
                let span = 0..<1
                let run = Run(range: span, sourceRange: Range(embed.match.source), exact: false,
                              style: [], link: nil, formula: nil, noteImage: nil)
                append("\u{FFFC}", block: .init(range: span, displayRange: span, kind: .paragraph,
                                                 quoted: false, task: nil, runs: [run], embed: embed))
                start = NSMaxRange(embed.match.display)
                after = embed
            }
            appendProse(to: block.displayRange.upperBound, before: nil)
        }
        return (text, blocks)
    }

    private static func projectTables(_ tables: [MarkdownTable], from text: String,
                                      blocks: [Block]) -> (String, [Block]) {
        let display = text as NSString
        var projected = ""
        var result: [Block] = []
        var consumed = Set<Int>()
        var offset = 0
        func separator() {
            if !result.isEmpty { projected += "\n"; offset += 1 }
        }
        func appendTable(_ table: MarkdownTable) {
            guard consumed.insert(table.id).inserted else { return }
            separator()
            let span = offset..<(offset + 1)
            let anchor = Run(range: span, sourceRange: Range(table.sourceRange), exact: false,
                             style: [], link: nil, formula: nil, noteImage: nil)
            result.append(Block(range: span, displayRange: span, kind: .tableHeaderRow, quoted: false,
                                task: nil, runs: [anchor], table: table))
            projected += "\u{FFFC}"
            offset += 1
        }
        var nextTable = 0
        for block in blocks {
            let start = block.runs.compactMap(\.sourceRange?.lowerBound).min()
            if let start {
                while nextTable < tables.count, NSMaxRange(tables[nextTable].sourceRange) <= start {
                    appendTable(tables[nextTable])
                    nextTable += 1
                }
            }
            switch block.kind {
            case .tableHeaderRow, .tableRow:
                if let start, nextTable < tables.count, NSLocationInRange(start, tables[nextTable].sourceRange) {
                    appendTable(tables[nextTable])
                    continue
                }
            default: break
            }
            separator()
            result.append(block.shiftingDisplay(by: offset - block.displayRange.lowerBound))
            projected += display.substring(with: NSRange(block.displayRange))
            offset += block.displayRange.count
        }
        for table in tables.dropFirst(nextTable) { appendTable(table) }
        return (projected, result)
    }

    private static func projectCodeBlocks(in source: String, from text: String, blocks: [Block],
                                          rendered: Set<Data>) -> (String, [Block]) {
        let display = text as NSString
        let raw = source as NSString
        var omitted = MarkdownParser.emptyFences(in: raw, occupied: blocks.flatMap(\.runs).compactMap(\.sourceRange))[...]
        var annotated = blocks
        var blankBlocks: [Int: EmptyFence] = [:]
        for index in annotated.indices {
            let block = annotated[index]
            guard let edit = editableCode(block, in: source), let fenced = edit.text(in: source) else { continue }
            let body = display.substring(with: NSRange(block.range))
            if body.allSatisfy(\.isWhitespace), MarkdownParser.openingFence(in: fenced) != nil {
                blankBlocks[index] = EmptyFence(range: edit.sourceRange.location..<NSMaxRange(edit.sourceRange),
                                                kind: block.kind, quoted: block.quoted)
            } else if edit.kind == .diagram, MarkdownParser.isClosedFence(fenced) {
                let bytes = Data(body.utf8)
                annotated[index].mermaid = Mermaid(source: bytes, edit: edit, rendered: rendered.contains(bytes))
            }
        }
        guard !omitted.isEmpty || !blankBlocks.isEmpty || annotated.contains(where: { $0.mermaid?.rendered == true })
        else { return (text, annotated) }
        var result = ""
        var projected: [Block] = []
        var offset = 0
        func separate() {
            if !projected.isEmpty { result += "\n"; offset += 1 }
        }
        func appendLiteral(_ fence: EmptyFence) {
            separate()
            let span = offset..<(offset + fence.range.count)
            let run = Run(range: span, sourceRange: fence.range, exact: true,
                          style: [], link: nil, formula: nil, noteImage: nil)
            projected.append(Block(range: span, displayRange: span, kind: fence.kind,
                                   quoted: fence.quoted, task: nil, runs: [run]))
            result += raw.substring(with: NSRange(fence.range))
            offset = span.upperBound
        }
        for index in annotated.indices {
            let block = annotated[index]
            if let start = block.runs.compactMap(\.sourceRange?.lowerBound).min() {
                while let fence = omitted.first, fence.range.upperBound <= start {
                    appendLiteral(fence)
                    omitted.removeFirst()
                }
            }
            if let fence = blankBlocks[index] {
                appendLiteral(fence)
                continue
            }
            separate()
            if let diagram = block.mermaid, diagram.rendered {
                let prefix = block.displayRange.lowerBound..<block.range.lowerBound
                result += display.substring(with: NSRange(prefix)) + "\u{FFFC}"
                let span = (offset + prefix.count)..<(offset + prefix.count + 1)
                let run = Run(range: span, sourceRange: Range(diagram.edit.sourceRange), exact: false,
                              style: [], link: nil, formula: nil, noteImage: nil)
                projected.append(Block(range: span, displayRange: offset..<span.upperBound, kind: block.kind,
                                       quoted: block.quoted, task: nil, runs: [run], mermaid: diagram))
                offset = span.upperBound
            } else {
                projected.append(block.shiftingDisplay(by: offset - block.displayRange.lowerBound))
                result += display.substring(with: NSRange(block.displayRange))
                offset += block.displayRange.count
            }
        }
        for fence in omitted { appendLiteral(fence) }
        return (result, projected)
    }

    func validRange(_ range: NSRange) -> Range<Int>? {
        let length = text.utf16.count
        guard range.location >= 0, range.length > 0, range.location <= length, range.length <= length - range.location else { return nil }
        let graphemes = (text as NSString).rangeOfComposedCharacterSequences(for: range)
        return graphemes.location..<NSMaxRange(graphemes)
    }

    func characterStart(at offset: Int) -> Int? {
        let source = text as NSString
        guard (0..<source.length).contains(offset) else { return nil }
        return source.rangeOfComposedCharacterSequence(at: offset).location
    }

    func editableBlock(at offset: Int) -> EditableBlock? {
        if let embed = blocks.first(where: { $0.range.contains(offset) })?.embed {
            return EditableBlock(kind: .embed, sourceRange: embed.match.source)
        }
        guard let block = blocks.first(where: { $0.range.contains(offset) }) else { return nil }
        if let formula = block.runs.first(where: { $0.range.contains(offset) })?.formula {
            return EditableBlock(kind: .formula, sourceRange: NSRange(formula.range))
        }
        return block.mermaid?.edit ?? Self.editableCode(block, in: source)
    }

    private static func editableCode(_ block: Block, in source: String) -> EditableBlock? {
        guard case .codeBlock(let language) = block.kind else { return nil }
        let ranges = block.runs.compactMap(\.sourceRange)
        guard let first = ranges.first, let last = ranges.last else { return nil }
        let range = NSRange(first.lowerBound..<last.upperBound)
        guard Range(range, in: source) != nil else { return nil }
        return EditableBlock(kind: language?.lowercased() == "mermaid" ? .diagram : .code, sourceRange: range)
    }

    func chineseWord(at offset: Int) -> NSRange? {
        guard let paragraph = blocks.first(where: { $0.range.contains(offset) }),
              let word = ReaderWordSelection.chineseWord(in: text, paragraph: paragraph.range, at: offset)
        else { return nil }
        return NSRange(word)
    }

    func narrationWord(at offset: Int) -> NSRange? {
        guard let paragraph = blocks.first(where: { $0.range.contains(offset) }),
              let word = ReaderWordSelection.word(in: text, paragraph: paragraph.range, at: offset) else { return nil }
        return NSRange(word)
    }

    func isReadableNarrationCharacter(at offset: Int) -> Bool {
        blocks.contains { $0.range.contains(offset) && $0.kind != .thematicBreak }
    }

    func translation(in range: NSRange) -> String {
        guard let selection = validRange(range) else { return "" }
        return blocks.compactMap { block -> String? in
            guard block.range.overlaps(selection) else { return nil }
            let part = block.range.clamped(to: selection)
            let value: String
            if case .codeBlock = block.kind {
                value = readableText(in: part, blocks: CollectionOfOne(block))
                    .replacingOccurrences(of: "\r\n", with: "\n")
                    .replacingOccurrences(of: "\r", with: "\n")
                    .trimmingCharacters(in: .newlines)
            } else {
                let prose = readableText(in: part, blocks: CollectionOfOne(block))
                value = ReaderTranslationText.text(prose, paragraphs: [0..<prose.utf16.count])
            }
            return value.isEmpty ? nil : value
        }.joined(separator: "\n")
    }

    func narration(from start: Int, to end: Int? = nil) -> SpeechReadingStream {
        SpeechReadingStream(start: .init(section: 0, offset: start)) { position in
            let source = text as NSString
            let limit = min(end ?? source.length, source.length)
            guard position.offset >= 0, position.offset < limit else { return nil }
            for block in blocks where block.range.upperBound > position.offset && block.range.lowerBound < limit {
                let lower = max(block.range.lowerBound, position.offset)
                let upper = min(block.range.upperBound, limit)
                guard lower < upper else { continue }
                let range = lower..<upper
                let prose = readableText(in: range, blocks: CollectionOfOne(block))
                let spoken = ReaderTranslationText.text(prose, paragraphs: [0..<prose.utf16.count])
                guard !spoken.isEmpty else { continue }
                return .init(text: spoken, language: nil, start: .init(section: 0, offset: lower),
                             end: .init(section: 0, offset: upper))
            }
            return nil
        }
    }

    func copyWithFormulas(in range: NSRange) -> String? {
        guard let selection = validRange(range),
              blocks.contains(where: { block in
                  block.range.overlaps(selection) && (block.table != nil || block.kind == .thematicBreak
                      || block.code != nil
                      || block.mermaid?.rendered == true
                      || block.runs.contains { $0.formula?.expression != nil && $0.range.overlaps(selection) })
              }) else { return nil }
        return readableText(in: selection, blocks: blocks)
    }

    struct ListSummary: Sendable {
        let leading: AttributedString
        let followingRule: AttributedString?
    }

    @concurrent
    static func listSummary(for source: Data) async -> ListSummary {
        guard !Task.isCancelled else { return ListSummary(leading: AttributedString(), followingRule: nil) }
        let document = Self(String(decoding: source, as: UTF8.self), inlineNoteImages: true)
        return document.listSummary()
    }

    private func listSummary() -> ListSummary {
        let preview = text as NSString
        let inlineStyles: InlinePresentationIntent = [.stronglyEmphasized, .emphasized, .code, .strikethrough]
        let limit = 240
        var remaining = limit
        var needsSpace = false
        var summary = AttributedString()
        var beforeRule: AttributedString?

        func append(_ text: String, style: InlinePresentationIntent = []) {
            var piece = ""
            for character in text {
                guard remaining > 0 else { break }
                if character.isWhitespace {
                    needsSpace = true
                    continue
                }
                if needsSpace, !summary.characters.isEmpty || !piece.isEmpty {
                    guard remaining > 1 else { remaining = 0; break }
                    piece.append(" ")
                    remaining -= 1
                }
                needsSpace = false
                piece.append(character)
                remaining -= 1
            }
            guard !piece.isEmpty else { return }
            var formatted = AttributedString(piece)
            if !style.isEmpty { formatted.inlinePresentationIntent = style }
            summary.append(formatted)
        }

        for block in blocks where remaining > 0 {
            if block.kind == .thematicBreak {
                if beforeRule == nil {
                    beforeRule = summary
                    summary = AttributedString()
                }
                continue
            }
            needsSpace = true
            append(preview.substring(with: NSRange(block.displayRange.lowerBound..<block.range.lowerBound)))
            let blockStyle: InlinePresentationIntent
            switch block.kind {
            case .header, .tableHeaderRow: blockStyle = .stronglyEmphasized
            case .codeBlock: blockStyle = .code
            default: blockStyle = []
            }
            for run in block.runs where remaining > 0 {
                let content = run.formula?.expression?.linearText ?? run.noteImage?.filename
                    ?? preview.substring(with: NSRange(run.range))
                append(content, style: run.style.intersection(inlineStyles).union(blockStyle))
            }
        }
        if let beforeRule { return ListSummary(leading: beforeRule, followingRule: summary) }
        return ListSummary(leading: summary, followingRule: nil)
    }

    private func readableText(in range: Range<Int>, blocks: some Sequence<Block>) -> String {
        let string = text as NSString
        var output = ""
        var offset = range.lowerBound
        for block in blocks where block.range.overlaps(range) {
            if block.kind == .thematicBreak || block.mermaid?.rendered == true {
                output += string.substring(with: NSRange(offset..<block.range.lowerBound))
                if let diagram = block.mermaid {
                    output += String(decoding: diagram.source, as: UTF8.self)
                }
                offset = block.range.upperBound
                continue
            }
            if let table = block.table {
                output += string.substring(with: NSRange(offset..<block.range.lowerBound))
                output += table.rows.indices.map { row in
                    (0..<table.columns).map { column in
                        String(MarkdownTable.displayCell(table.cellSource(row: row, column: column, in: source)).characters)
                    }.joined(separator: "\t")
                }.joined(separator: "\n")
                offset = block.range.upperBound
                continue
            }
            for run in block.runs where run.range.overlaps(range) {
                guard let replacement = run.formula?.expression?.linearText ?? run.noteImage?.filename else { continue }
                output += string.substring(with: NSRange(offset..<run.range.lowerBound))
                output += replacement
                offset = run.range.upperBound
            }
        }
        output += string.substring(with: NSRange(offset..<range.upperBound))
        return output
    }

    func sourceRanges(in range: NSRange) -> [Range<Int>]? {
        guard let selection = validRange(range) else { return nil }
        var result: [Range<Int>] = []
        for block in blocks where block.range.overlaps(selection) {
            for run in block.runs where run.range.overlaps(selection) {
                guard let source = run.sourceRange else { continue }
                let part = run.range.clamped(to: selection)
                if run.exact {
                    let lower = source.lowerBound + part.lowerBound - run.range.lowerBound
                    let upper = source.lowerBound + part.upperBound - run.range.lowerBound
                    result.append(lower..<upper)
                } else if part == run.range {
                    result.append(source)
                } else {
                    return nil
                }
            }
        }
        return result.isEmpty ? nil : result
    }

    func visibleRange(overlapping source: NSRange) -> NSRange? {
        guard let target = Range(source), !target.isEmpty else { return nil }
        var lower: Int?
        var upper: Int?
        for run in blocks.lazy.flatMap(\.runs) {
            guard let rawRange = run.sourceRange, rawRange.overlaps(target) else { continue }
            let overlap = rawRange.clamped(to: target)
            let visible = run.exact
                ? (run.range.lowerBound + overlap.lowerBound - rawRange.lowerBound)..<(run.range.lowerBound + overlap.upperBound - rawRange.lowerBound)
                : run.range
            lower = min(lower ?? visible.lowerBound, visible.lowerBound)
            upper = max(upper ?? visible.upperBound, visible.upperBound)
        }
        guard let lower, let upper, lower < upper else { return nil }
        return NSRange(lower..<upper)
    }
    private struct Builder {
        private static let listMarker = try! NSRegularExpression(pattern: #"^[\t >]*(?:[-+*]|[0-9]{1,9}[.)])[\t ]+$"#)
        let source: NSString
        let coordinates: SourceCoordinates
        let math: MarkdownMath?
        var text = ""
        var blocks: [Block] = []
        private var offset = 0
        private var current: PresentationIntent.IntentType?
        private var currentCell: Int?
        private var contentsStart = 0
        private var displayStart = 0
        private var quoted = false
        private var task: TaskMarker?
        private var runs: [Run] = []
        private var code: MarkdownCode?
        private var afterHTMLLineBreak = false

        init(source: String, math: MarkdownMath?) {
            self.source = source as NSString
            self.math = math
            self.coordinates = SourceCoordinates(math?.projected ?? source)
        }

        mutating func append(_ raw: String, presentation: PresentationIntent?, style: InlinePresentationIntent,
                             link: URL?, position: AttributedString.MarkdownSourcePosition?, noteImage: ReaderNoteAttachmentReference?) {
            let components = presentation?.components ?? []
            let row = components.first { component in
                switch component.kind {
                case .tableHeaderRow, .tableRow: true
                default: false
                }
            }
            let cell = components.first { if case .tableCell = $0.kind { true } else { false } }
            let intent = row ?? components.first ?? PresentationIntent(.paragraph, identity: 0).components[0]
            let followsHTMLLineBreak = afterHTMLLineBreak
            afterHTMLLineBreak = false
            if followsHTMLLineBreak, current == intent, style.contains(.softBreak) { return }
            let isRule = intent.kind == .thematicBreak
            var value = isRule || noteImage != nil ? "\u{FFFC}" : (style.contains(.softBreak) ? "\n" : raw)
            var projected = position.flatMap { coordinates.range(for: $0) }
            if !style.intersection([.inlineHTML, .blockHTML]).isEmpty, MarkdownParser.isHTMLLineBreak(raw) {
                if style.contains(.blockHTML) {
                    finishBlock()
                    if !blocks.isEmpty { appendText("\n") }
                    let span = offset..<offset
                    let sourceRange = projected.map { math?.sourceRange(for: $0) ?? $0 }
                    let run = Run(range: span, sourceRange: sourceRange, exact: false, style: [], link: nil,
                                  formula: nil, noteImage: nil)
                    blocks.append(Block(range: span, displayRange: span, kind: .paragraph,
                                        quoted: components.contains { $0.kind == .blockQuote }, task: nil, runs: [run]))
                    return
                }
                value = "\n"
                afterHTMLLineBreak = true
            }
            if current != intent {
                finishBlock()
                if !blocks.isEmpty { appendText("\n") }
                current = intent
                displayStart = offset
                quoted = components.contains { $0.kind == .blockQuote }
                if !isRule, let list = components.first(where: { if case .listItem = $0.kind { true } else { false } }),
                   case .listItem(let ordinal) = list.kind {
                    let ordered = components.drop(while: { $0 != list }).dropFirst().first?.kind == .orderedList
                    if ordered { appendText("\(ordinal).  ") }
                    if let range = projected, let marker = taskMarker(in: value, projected: range) {
                        task = marker
                        appendText(marker.isChecked ? "☑  " : "☐  ")
                        let length = value.utf16.count
                        value = String(value.dropFirst(3).drop(while: { $0 == " " || $0 == "\t" }))
                        projected = min(range.lowerBound + length - value.utf16.count, range.upperBound)..<range.upperBound
                    } else if !ordered {
                        appendText("•  ")
                    }
                }
                contentsStart = offset
            } else if let cell, currentCell != cell.identity {
                appendText("\t")
            }
            currentCell = cell?.identity
            // Preserve a break inside its paragraph. The translation joiner
            // can then reconnect Chinese across a Markdown soft break as well.
            guard !value.isEmpty else { return }
            let sourceRange = projected.map { math?.sourceRange(for: $0) ?? $0 }
            if case .codeBlock(let language) = intent.kind, let sourceRange {
                let body = MarkdownCode(parsedBody: value, languageHint: language, source: source, range: sourceRange)
                code = body
                appendRun(body.text, style: style, link: link, sourceRange: sourceRange)
                return
            }
            if let math, value.contains(math.marker) {
                let string = value as NSString
                let exactProjection = projected.map {
                    (math.projected as NSString).substring(with: NSRange($0)).utf8.elementsEqual(value.utf8)
                } ?? false
                func sourceForPiece(_ part: Range<Int>) -> Range<Int>? {
                    guard let projected, exactProjection else { return nil }
                    return math.sourceRange(for: (projected.lowerBound + part.lowerBound)..<(projected.lowerBound + part.upperBound))
                }
                var cursor = 0
                while cursor < string.length {
                    let opening = string.range(of: math.marker, range: NSRange(cursor..<string.length))
                    guard opening.location != NSNotFound else { break }
                    let close = string.range(of: math.marker, range: NSRange(NSMaxRange(opening)..<string.length))
                    guard close.location != NSNotFound,
                          let index = Int(string.substring(with: NSRange(NSMaxRange(opening)..<close.location))),
                          math.formulas.indices.contains(index) else { break }
                    let part = cursor..<opening.location
                    appendRun(string.substring(with: NSRange(part)), style: style, link: link, sourceRange: sourceForPiece(part))
                    let formula = math.formulas[index]
                    appendRun(formula.expression == nil ? formula.source : "\u{FFFC}",
                              style: style, link: link, sourceRange: formula.range, formula: formula)
                    cursor = NSMaxRange(close)
                }
                let rest = cursor..<string.length
                appendRun(string.substring(with: NSRange(rest)), style: style, link: link, sourceRange: sourceForPiece(rest))
                return
            }
            appendRun(value, style: style, link: link, sourceRange: sourceRange, noteImage: noteImage)
        }

        private func taskMarker(in text: String, projected: Range<Int>) -> TaskMarker? {
            let marker = String(text.prefix(3))
            guard marker == "[ ]" || marker == "[x]" || marker == "[X]",
                  text.dropFirst(3).first.map({ $0 == " " || $0 == "\t" }) ?? true else { return nil }
            let range = math?.sourceRange(for: projected) ?? projected
            guard range.count >= 3, range.upperBound <= source.length,
                  source.substring(with: NSRange(location: range.lowerBound, length: 3)) == marker else { return nil }
            let line = source.lineRange(for: NSRange(location: range.lowerBound, length: 0))
            let prefix = source.substring(with: NSRange(line.location..<range.lowerBound))
            guard Self.listMarker.firstMatch(in: prefix, range: NSRange(location: 0, length: prefix.utf16.count)) != nil else { return nil }
            return TaskMarker(stateRange: NSRange(location: range.lowerBound + 1, length: 1),
                              displayOffset: offset, state: String(marker.dropFirst().prefix(1)))
        }

        private mutating func appendRun(_ value: String, style: InlinePresentationIntent, link: URL?,
                                        sourceRange: Range<Int>?, formula: MarkdownMath.Formula? = nil,
                                        noteImage: ReaderNoteAttachmentReference? = nil) {
            guard !value.isEmpty else { return }
            let start = offset
            appendText(value)
            let exact = sourceRange.map { source.substring(with: NSRange($0)).utf8.elementsEqual(value.utf8) } ?? false
            runs.append(Run(range: start..<offset, sourceRange: sourceRange, exact: exact, style: style, link: link,
                            formula: formula, noteImage: noteImage))
        }

        mutating func finishBlock() {
            guard let current else { return }
            blocks.append(Block(range: contentsStart..<offset, displayRange: displayStart..<offset,
                                kind: current.kind, quoted: quoted, task: task, runs: runs, code: code))
            runs.removeAll(keepingCapacity: true)
            code = nil
            task = nil
            self.current = nil
        }

        private mutating func appendText(_ value: String) {
            text += value
            offset += value.utf16.count
        }
    }

    static func sourceLineStarts(in bytes: [UInt8]) -> [Int] {
        MarkdownParser.sourceLineStarts(in: bytes)
    }
}

extension ReaderMarkdownDocument {
    struct ProseEdit {
        let original: String
        let markdown: String
        let caret: Int
    }

    /// Reveal the source of the active paragraph while leaving the rest of the note laid out.
    func revealingProse(at caret: Int) -> Self {
        let raw = source as NSString
        guard (0...raw.length).contains(caret) else { return self }
        let line = Self.sourceLines(in: raw, covering: NSRange(location: caret, length: 0))
        let ranges = sourceLineRanges(in: raw)
        let selected = ranges.firstIndex { range in
            guard let range else { return false }
            return caret >= range.location && caret <= NSMaxRange(range)
        }
        let insertion = selected ?? ranges.firstIndex { ($0?.location ?? raw.length) > caret } ?? blocks.count
        let active = selected.flatMap { ranges[$0] } ?? line
        if let selected {
            guard blocks[selected].isProse,
                  !ranges.indices.contains(where: { index in
                      index != selected && ranges[index].map { NSIntersectionRange($0, active).length > 0 } == true
                  }) else { return self }
        }
        // Markdown omits blank lines from its parsed blocks. Keep the ones next to the active source
        // so every inserted line break has a distinct caret position, even at the end of the note.
        let previousEnd = ranges[..<insertion].compactMap { $0 }.map(NSMaxRange).max() ?? 0
        var start = active.location
        while start > previousEnd {
            let previous = raw.lineRange(for: NSRange(location: start - 1, length: 0))
            guard previous.location < start, previous.location >= previousEnd, NSMaxRange(previous) == start,
                  raw.substring(with: previous).allSatisfy({ $0 == " " || $0 == "\t" || $0.isNewline }) else { break }
            start = previous.location
        }
        if selected != nil, previousEnd > 0, start < active.location {
            start = NSMaxRange(raw.lineRange(for: NSRange(location: start, length: 0)))
        }
        let revealed = NSRange(start..<NSMaxRange(active))
        var rendered = ""
        var projected: [Block] = []
        var offset = 0
        let display = text as NSString
        func separate() {
            if !projected.isEmpty {
                rendered += "\n"
                offset += 1
            }
        }
        for index in 0...blocks.count {
            if index == insertion {
                separate()
                let value = raw.substring(with: revealed)
                let span = offset..<(offset + value.utf16.count)
                let run = Run(range: span, sourceRange: Range(revealed), exact: true, style: [], link: nil,
                              formula: nil, noteImage: nil)
                let block = selected.map { blocks[$0] }
                projected.append(Block(range: span, displayRange: span, kind: block?.kind ?? .paragraph,
                                       quoted: block?.quoted ?? false, task: nil, runs: [run]))
                rendered += value
                offset = span.upperBound
            }
            guard index < blocks.count, index != selected else { continue }
            let block = blocks[index]
            separate()
            projected.append(block.shiftingDisplay(by: offset - block.displayRange.lowerBound))
            rendered += display.substring(with: NSRange(block.displayRange))
            offset += block.displayRange.count
        }
        return Self(source: source, text: rendered, blocks: projected, revealedSource: revealed, aiCitations: aiCitations)
    }

    func sourceSelection(for display: NSRange) -> NSRange? {
        guard Range(display, in: text) != nil else { return nil }
        if display.length == 0 {
            return insertionOffset(at: display.location).map { NSRange(location: $0, length: 0) }
        }
        let first = display.location
        let last = NSMaxRange(display)
        guard let start = insertionOffset(at: first, preferFollowing: true),
              let end = insertionOffset(at: last, preferFollowing: false), start <= end else { return nil }
        return NSRange(start..<end)
    }

    func displayCaret(for caret: Int) -> Int? {
        guard (0...source.utf16.count).contains(caret) else { return nil }
        if let revealedSource, (revealedSource.location...NSMaxRange(revealedSource)).contains(caret),
           let run = blocks.lazy.flatMap(\.runs).first(where: { $0.exact && $0.sourceRange == Range(revealedSource) }) {
            return run.range.lowerBound + caret - revealedSource.location
        }
        var nearest: (distance: Int, position: Int)?
        for run in blocks.lazy.flatMap(\.runs) {
            guard let range = run.sourceRange else { continue }
            if run.exact, caret >= range.lowerBound, caret <= range.upperBound {
                return run.range.lowerBound + caret - range.lowerBound
            }
            let before = caret < range.lowerBound
            let source = before ? range.lowerBound : range.upperBound
            let position = before ? run.range.lowerBound : run.range.upperBound
            let distance = abs(caret - source)
            if nearest.map({ distance < $0.distance }) ?? true { nearest = (distance, position) }
        }
        return nearest?.position ?? (text.isEmpty ? 0 : nil)
    }

    /// The first visible glyph follows the source, including across collapsed Markdown syntax and attachments.
    func sourceViewportOffset(at display: Int) -> Int {
        Self.transferOffset(display, in: modeSegments, from: \.display, to: \.source, following: true)
    }

    func displayViewportOffset(at source: Int) -> Int {
        Self.transferOffset(source, in: modeSegments, from: \.source, to: \.display, following: true)
    }

    func sourceSelectionForModeSwitch(_ range: NSRange) -> NSRange? {
        guard Range(range, in: text) != nil else { return nil }
        if range.length == 0, let editable = sourceSelection(for: range) { return editable }
        return transferSelection(range, from: \.display, to: \.source)
    }

    func displaySelectionForModeSwitch(_ range: NSRange) -> NSRange? {
        guard Range(range, in: source) != nil else { return nil }
        if range.length == 0, let revealedSource, (revealedSource.location...NSMaxRange(revealedSource)).contains(range.location),
           let caret = displayCaret(for: range.location) {
            return NSRange(location: caret, length: 0)
        }
        return transferSelection(range, from: \.source, to: \.display)
    }

    private struct ModeSegment {
        let display: Range<Int>
        let source: Range<Int>
        let exact: Bool
    }

    private var modeSegments: [ModeSegment] {
        blocks.flatMap { block in
            if let code = block.code, !code.lines.isEmpty {
                let start = block.range.lowerBound
                return code.lines.map { line in
                    ModeSegment(display: (start + line.body.lowerBound)..<(start + line.body.upperBound),
                                source: line.source, exact: true)
                }
            }
            return block.runs.compactMap { run in
                run.sourceRange.map { ModeSegment(display: run.range, source: $0, exact: run.exact) }
            }
        }
    }

    private func transferSelection(_ range: NSRange, from: KeyPath<ModeSegment, Range<Int>>,
                                   to: KeyPath<ModeSegment, Range<Int>>) -> NSRange {
        let segments = modeSegments
        let start = Self.transferOffset(range.location, in: segments, from: from, to: to, following: true)
        let end = range.length == 0 ? start
            : Self.transferOffset(NSMaxRange(range), in: segments, from: from, to: to, following: false)
        return NSRange(start..<max(start, end))
    }

    private static func transferOffset(_ offset: Int, in segments: [ModeSegment],
                                       from: KeyPath<ModeSegment, Range<Int>>, to: KeyPath<ModeSegment, Range<Int>>,
                                       following: Bool) -> Int {
        var previous: (input: Int, output: Int)?
        var next: (input: Int, output: Int)?
        for segment in segments {
            let input = segment[keyPath: from]
            let output = segment[keyPath: to]
            if input.contains(offset), following || offset > input.lowerBound {
                if segment.exact { return output.lowerBound + offset - input.lowerBound }
                return following ? output.lowerBound : output.upperBound
            }
            if input.upperBound <= offset, previous.map({ $0.input <= input.upperBound }) ?? true {
                previous = (input.upperBound, output.upperBound)
            }
            if input.lowerBound >= offset, next.map({ $0.input > input.lowerBound }) ?? true {
                next = (input.lowerBound, output.lowerBound)
            }
        }
        if following { return next?.output ?? previous?.output ?? 0 }
        return previous?.output ?? next?.output ?? 0
    }

    func editingProse(in display: NSRange, replacement: String, addingHTMLBreakAtLineEdge: Bool = false) -> ProseEdit? {
        guard let selection = Range(display, in: text) else { return nil }
        let selected = text[selection]
        if replacement.isEmpty, selected.count == 1, selected.first?.isNewline == true {
            let completeBreak = Self.completingCRLF(display, in: text as NSString)
            guard let range = deletedLineBreak(at: completeBreak) else { return nil }
            return ProseEdit(original: source, markdown: source.replacingCharacters(in: range, with: ""),
                             caret: NSRange(range, in: source).location)
        }
        guard let sourceRange = sourceSelection(for: display), let range = Range(sourceRange, in: source) else { return nil }
        if display.length > 0 {
            let original = String(source[range])
            if !original.utf8.elementsEqual(selected.utf8) {
                // An implicit line break may represent a blank line or CRLF in the Markdown.
                // Other gaps can contain syntax or media and cannot safely be replaced here.
                func fold(_ value: some StringProtocol) -> String {
                    value.split(whereSeparator: \.isWhitespace).joined(separator: " ")
                }
                guard fold(original).utf8.elementsEqual(fold(selected).utf8),
                      original.contains(where: \.isNewline) || selected.contains(where: \.isNewline) else { return nil }
            }
        }
        guard !replacement.contains("\u{FFFC}") else { return nil }
        let newline = source.contains("\r\n") ? "\r\n" : "\n"
        var insertion = replacement.replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n").replacingOccurrences(of: "\n", with: newline)
        if addingHTMLBreakAtLineEdge, sourceRange.length == 0, insertion == newline {
            var start = 0
            var end = 0
            (source as NSString).getLineStart(&start, end: nil, contentsEnd: &end, for: sourceRange)
            if sourceRange.location == start || sourceRange.location == end { insertion += "<br>" }
        }
        let updated = source.replacingCharacters(in: range, with: insertion)
        return ProseEdit(original: source, markdown: updated, caret: sourceRange.location + insertion.utf16.count)
    }

    private func deletedLineBreak(at display: NSRange) -> Range<String.Index>? {
        let start = display.location
        let end = NSMaxRange(display)
        var previous: Int?
        var following: Int?
        for block in blocks where block.isProse && block.displayRange.lowerBound <= end && block.displayRange.upperBound >= start {
            for run in block.runs where run.formula == nil && run.noteImage == nil {
                guard let span = run.sourceRange else { continue }
                if run.range == start..<end || (run.range.isEmpty && run.range.lowerBound == start) {
                    if let range = Range(NSRange(span), in: source), MarkdownParser.isHTMLLineBreak(source[range]) {
                        // A standalone tag owns its source line. An inline tag owns only the tag.
                        if run.range.isEmpty {
                            return Range((source as NSString).lineRange(for: NSRange(span)), in: source)
                        }
                        // Return at a source line edge inserts a newline followed by the tag.
                        if range.lowerBound > source.startIndex, range.upperBound == source.endIndex ||
                            !source[range.upperBound].isNewline {
                            let preceding = source.index(before: range.lowerBound)
                            if source[preceding].isNewline { return preceding..<range.upperBound }
                        }
                        return range
                    }
                }
                if run.range.upperBound == start { previous = span.upperBound }
                if run.range.lowerBound == end, following == nil { following = span.lowerBound }
            }
        }

        let gap = sourceSelection(for: display) ?? {
            guard let previous, let following, previous < following else { return nil }
            return NSRange(previous..<following)
        }()
        guard let gap, gap.length > 0,
              let range = Range(Self.completingCRLF(gap, in: source as NSString), in: source) else { return nil }
        let original = source[range]
        guard let first = original.firstIndex(where: \.isNewline),
              let last = original.lastIndex(where: \.isNewline) else { return nil }
        // The active source can expose the literal tag inserted by Return on this line.
        if revealedSource != nil, original.count == 1, source[range.upperBound...].hasPrefix("<br>") {
            let tagEnd = source.index(range.upperBound, offsetBy: "<br>".count)
            if tagEnd == source.endIndex || !source[tagEnd].isNewline { return range.lowerBound..<tagEnd }
        }
        let afterLast = source.index(after: last)
        // Hidden closing/opening delimiters can flank a projected newline. Keep them in the source.
        guard source[first..<afterLast].allSatisfy(\.isWhitespace) else { return nil }
        let escapes = source[..<first].reversed().prefix(while: { $0 == "\\" }).count
        if !escapes.isMultiple(of: 2) { return source.index(before: first)..<afterLast }
        if original.allSatisfy(\.isWhitespace) { return range }
        return first..<afterLast
    }

    private static func completingCRLF(_ range: NSRange, in text: NSString) -> NSRange {
        // A native edit or a parsed source span can end inside a CRLF pair.
        var start = range.location
        var end = NSMaxRange(range)
        if start > 0, text.character(at: start) == 10, text.character(at: start - 1) == 13 { start -= 1 }
        if end < text.length, text.character(at: end - 1) == 13, text.character(at: end) == 10 { end += 1 }
        return NSRange(start..<end)
    }

    private func insertionOffset(at location: Int, preferFollowing: Bool? = nil) -> Int? {
        var previous: (position: Int, plain: Bool)?
        var following: (position: Int, plain: Bool)?
        for block in blocks where location >= block.displayRange.lowerBound && location <= block.displayRange.upperBound {
            guard block.isProse else { continue }
            for run in block.runs where run.exact && run.formula == nil && run.noteImage == nil {
                guard let range = run.sourceRange else { continue }
                if run.range.contains(location), location > run.range.lowerBound {
                    return range.lowerBound + location - run.range.lowerBound
                }
                let plain = run.style.isEmpty && run.link == nil
                if location == run.range.lowerBound { following = (range.lowerBound, plain) }
                if location == run.range.upperBound { previous = (range.upperBound, plain) }
            }
        }
        if let preferFollowing { return preferFollowing ? following?.position ?? previous?.position : previous?.position ?? following?.position }
        if let previous, let following { return following.plain && !previous.plain ? following.position : previous.position }
        if let offset = previous?.position ?? following?.position { return offset }
        return blocks.isEmpty ? source.utf16.count : nil
    }

    private static func sourceLines(in text: NSString, covering source: NSRange) -> NSRange {
        guard text.length > 0 else { return source }
        if source.location == text.length {
            let previous = text.character(at: text.length - 1)
            if previous == 10 || previous == 13 { return source }
        }
        var first = 0
        var last = 0
        let start = min(source.location, text.length - 1)
        text.getLineStart(&first, end: nil, contentsEnd: nil, for: NSRange(location: start, length: 0))
        let tail = max(start, NSMaxRange(source) - 1)
        text.getLineStart(nil, end: nil, contentsEnd: &last, for: NSRange(location: tail, length: 0))
        return NSRange(first..<last)
    }

    private func sourceLineRanges(in raw: NSString) -> [NSRange?] {
        blocks.map { block in
            let ranges = block.runs.compactMap(\.sourceRange)
            guard let first = ranges.map(\.lowerBound).min(), let last = ranges.map(\.upperBound).max() else { return nil }
            return Self.sourceLines(in: raw, covering: NSRange(first..<last))
        }
    }
}

private extension ReaderMarkdownDocument.Run {
    func slice(_ display: Range<Int>, shiftingDisplayBy shift: Int) -> Self {
        let source = sourceRange.map { source in
            guard exact else { return source }
            let start = source.lowerBound + display.lowerBound - range.lowerBound
            return start..<(start + display.count)
        }
        let range = (display.lowerBound + shift)..<(display.upperBound + shift)
        return .init(range: range, sourceRange: source, exact: exact, style: style, link: link,
                     formula: formula, noteImage: noteImage)
    }
}

private extension ReaderMarkdownDocument.Block {
    var isProse: Bool {
        if embed != nil { return false }
        return switch kind {
        case .paragraph, .header: true
        default: false
        }
    }

    func shiftingDisplay(by delta: Int) -> Self {
        func shift(_ range: Range<Int>) -> Range<Int> { (range.lowerBound + delta)..<(range.upperBound + delta) }
        return .init(range: shift(range), displayRange: shift(displayRange), kind: kind, quoted: quoted,
                     task: task.map { .init(stateRange: $0.stateRange, displayOffset: $0.displayOffset + delta, state: $0.state) },
                     runs: runs.map {
            .init(range: shift($0.range), sourceRange: $0.sourceRange, exact: $0.exact, style: $0.style,
                  link: $0.link, formula: $0.formula, noteImage: $0.noteImage)
        }, table: table, mermaid: mermaid, code: code, embed: embed)
    }
}
