import Foundation

/// One immutable projection of a Markdown revision into selectable UTF-16 text.
struct ReaderMarkdownDocument {
    struct Run {
        let range: Range<Int>
        let sourceRange: Range<Int>?
        let exact: Bool
        let style: InlinePresentationIntent
        let link: URL?
    }

    struct Block {
        let range: Range<Int>
        let displayRange: Range<Int>
        let kind: PresentationIntent.Kind
        let quoted: Bool
        let runs: [Run]
    }

    let source: String
    let text: String
    let blocks: [Block]

    init(_ source: String) {
        self.source = source
        let parsed = (try? AttributedString(markdown: source,
            options: .init(failurePolicy: .returnPartiallyParsedIfPossible, appliesSourcePositionAttributes: true)))
            ?? AttributedString(source)
        var builder = Builder(source: source)
        for run in parsed.runs {
            builder.append(String(parsed[run.range].characters), presentation: run.presentationIntent,
                           style: run.inlinePresentationIntent ?? [], link: run.link, position: run.markdownSourcePosition)
        }
        builder.finishBlock()
        text = builder.text
        blocks = builder.blocks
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

    func translation(in range: NSRange) -> String {
        guard let selection = validRange(range) else { return "" }
        return blocks.compactMap { block -> String? in
            guard block.range.overlaps(selection) else { return nil }
            let part = block.range.clamped(to: selection)
            let value: String
            if case .codeBlock = block.kind {
                value = (text as NSString).substring(with: NSRange(part)).trimmingCharacters(in: .newlines)
            } else {
                value = ReaderTranslationText.text(text, paragraphs: [part])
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
                let spoken = ReaderTranslationText.text(text, paragraphs: [range])
                guard !spoken.isEmpty else { continue }
                return .init(text: spoken, language: nil, start: .init(section: 0, offset: lower),
                             end: .init(section: 0, offset: upper))
            }
            return nil
        }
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

    private struct Builder {
        let source: NSString
        let coordinates: SourceCoordinates
        var text = ""
        var blocks: [Block] = []
        private var offset = 0
        private var current: PresentationIntent.IntentType?
        private var currentCell: Int?
        private var contentsStart = 0
        private var displayStart = 0
        private var quoted = false
        private var runs: [Run] = []

        init(source: String) {
            self.source = source as NSString
            self.coordinates = SourceCoordinates(source)
        }

        mutating func append(_ raw: String, presentation: PresentationIntent?, style: InlinePresentationIntent,
                             link: URL?, position: AttributedString.MarkdownSourcePosition?) {
            let components = presentation?.components ?? []
            let row = components.first { component in
                switch component.kind {
                case .tableHeaderRow, .tableRow: true
                default: false
                }
            }
            let cell = components.first { if case .tableCell = $0.kind { true } else { false } }
            let intent = row ?? components.first ?? PresentationIntent(.paragraph, identity: 0).components[0]
            if current != intent {
                finishBlock()
                if offset > 0 { appendText("\n") }
                current = intent
                displayStart = offset
                quoted = components.contains { $0.kind == .blockQuote }
                if let list = components.first(where: { if case .listItem = $0.kind { true } else { false } }),
                   case .listItem(let ordinal) = list.kind {
                    appendText(components.contains { $0.kind == .orderedList } ? "\(ordinal).  " : "•  ")
                }
                contentsStart = offset
            } else if let cell, currentCell != cell.identity {
                appendText("\t")
            }
            currentCell = cell?.identity
            // Preserve a break inside its paragraph. The translation joiner
            // can then reconnect Chinese across a Markdown soft break as well.
            let value = style.contains(.softBreak) ? "\n" : raw
            guard !value.isEmpty else { return }
            let start = offset
            appendText(value)
            var sourceRange: Range<Int>?
            var exact = false
            if let position, let range = coordinates.range(for: position) {
                sourceRange = range
                exact = source.substring(with: NSRange(range)).utf8.elementsEqual(value.utf8)
            }
            runs.append(Run(range: start..<offset, sourceRange: sourceRange, exact: exact, style: style, link: link))
        }

        mutating func finishBlock() {
            guard let current else { return }
            blocks.append(Block(range: contentsStart..<offset, displayRange: displayStart..<offset,
                                kind: current.kind, quoted: quoted, runs: runs))
            runs.removeAll(keepingCapacity: true)
            self.current = nil
        }

        private mutating func appendText(_ value: String) {
            text += value
            offset += value.utf16.count
        }
    }

    private struct SourceCoordinates {
        let lines: [Int]
        let utf16: [Int]

        init(_ source: String) {
            let bytes = Array(source.utf8)
            var lines = [0]
            for index in bytes.indices {
                if bytes[index] == 10 || (bytes[index] == 13 && (index + 1 == bytes.count || bytes[index + 1] != 10)) {
                    lines.append(index + 1)
                }
            }
            self.lines = lines
            var offsets: [Int] = []
            offsets.reserveCapacity(bytes.count + 1)
            var offset = 0
            for scalar in source.unicodeScalars {
                offsets.append(contentsOf: repeatElement(offset, count: scalar.utf8.count))
                offset += scalar.value > 0xffff ? 2 : 1
            }
            offsets.append(offset)
            utf16 = offsets
        }

        func range(for position: AttributedString.MarkdownSourcePosition) -> Range<Int>? {
            // Foundation's parser reports one-based UTF-8 columns, with an
            // inclusive end. Match them against the original line terminators.
            guard position.startLine > 0, position.endLine >= position.startLine, position.endLine <= lines.count,
                  position.startColumn > 0, position.endColumn > 0 else { return nil }
            let firstLine = lines[position.startLine - 1]
            let lastLine = lines[position.endLine - 1]
            guard position.startColumn < utf16.count - firstLine, position.endColumn < utf16.count - lastLine else { return nil }
            let lower = firstLine + position.startColumn - 1
            var upper = lastLine + position.endColumn
            guard lower < upper else { return nil }
            let last = utf16[upper - 1]
            while upper < utf16.count - 1, utf16[upper] == last { upper += 1 }
            return utf16[lower]..<utf16[upper]
        }
    }
}
