import Foundation
internal import Markdown

/// Projects the upstream syntax tree onto the Foundation attributes used by the editors.
struct MarkdownProjection {
    private let source: [UInt8]
    private let lineStarts: [Int]
    private var output = AttributedString()
    private var identity = 0

    static func parse(_ source: String) -> AttributedString? {
        let bytes = Array(source.utf8)
        var projection = Self(source: bytes, lineStarts: MarkdownParser.sourceLineStarts(in: bytes))
        let document = Document(parsing: source, options: [.disableSmartOpts])
        for child in document.children {
            guard projection.block(child, in: nil) else { return nil }
        }
        return projection.output
    }

    private mutating func intent(_ kind: PresentationIntent.Kind, in parent: PresentationIntent?) -> PresentationIntent {
        identity += 1
        return PresentationIntent(kind, identity: identity, parent: parent)
    }

    private mutating func append(_ text: String, in presentation: PresentationIntent?,
                                 style: InlinePresentationIntent = [], link: URL? = nil, image: URL? = nil,
                                 range: SourceRange? = nil) {
        guard !text.isEmpty else { return }
        var run = AttributedString(text)
        run.presentationIntent = presentation
        if !style.isEmpty { run.inlinePresentationIntent = style }
        run.link = link
        run.imageURL = image
        if let range, range.lowerBound < range.upperBound {
            run.markdownSourcePosition = .init(startLine: range.lowerBound.line, startColumn: range.lowerBound.column,
                                               endLine: range.upperBound.line, endColumn: range.upperBound.column - 1)
        }
        output += run
    }

    private mutating func block(_ node: Markup, in parent: PresentationIntent?) -> Bool {
        switch node {
        case let heading as Heading:
            let context = intent(.header(level: heading.level), in: parent)
            return inlines(heading, in: context)
        case let paragraph as Paragraph:
            let context = intent(.paragraph, in: parent)
            return inlines(paragraph, in: context)
        case let code as CodeBlock:
            let context = intent(.codeBlock(languageHint: code.language), in: parent)
            append(code.code, in: context, range: code.range)
        case let html as HTMLBlock:
            append(html.rawHTML, in: parent, style: .blockHTML, range: html.range)
        case is ThematicBreak:
            let context = intent(.thematicBreak, in: parent)
            append("⸻", in: context)
        case is BlockQuote:
            let context = intent(.blockQuote, in: parent)
            for child in node.children where !block(child, in: context) { return false }
        case let list as OrderedList:
            guard let start = Int(exactly: list.startIndex) else { return false }
            return items(list, start: start, in: intent(.orderedList, in: parent))
        case let list as UnorderedList:
            return items(list, start: 1, in: intent(.unorderedList, in: parent))
        case let table as Table:
            return tableRows(table, in: parent)
        default:
            return false
        }
        return true
    }

    private mutating func items(_ list: Markup, start: Int, in parent: PresentationIntent) -> Bool {
        for (index, child) in list.children.enumerated() {
            guard let item = child as? ListItem, item.checkbox == nil, start <= Int.max - index else { return false }
            let context = intent(.listItem(ordinal: start + index), in: parent)
            for blockNode in item.children where !block(blockNode, in: context) { return false }
        }
        return true
    }

    private mutating func tableRows(_ table: Table, in parent: PresentationIntent?) -> Bool {
        let columns = table.columnAlignments.map {
            let alignment: PresentationIntent.TableColumn.Alignment = switch $0 {
            case .center: .center
            case .right: .right
            default: .left
            }
            return PresentationIntent.TableColumn(alignment: alignment)
        }
        let context = intent(.table(columns: columns), in: parent)
        let header = intent(.tableHeaderRow, in: context)
        guard cells(table.head, in: header) else { return false }
        for (index, row) in table.body.children.enumerated() {
            let rowIntent = intent(.tableRow(rowIndex: index + 1), in: context)
            guard cells(row, in: rowIntent) else { return false }
        }
        return true
    }

    private mutating func cells(_ row: Markup, in parent: PresentationIntent) -> Bool {
        for (index, cell) in row.children.enumerated() {
            let context = intent(.tableCell(columnIndex: index), in: parent)
            guard inlines(cell, in: context) else { return false }
        }
        return true
    }

    private func codeBodyRange(_ range: SourceRange) -> SourceRange? {
        var lower = range.lowerBound
        var upper = range.upperBound
        guard lineStarts.indices.contains(lower.line - 1), lower.column > 0 else { return nil }
        let start = lineStarts[lower.line - 1] + lower.column - 1
        guard source.indices.contains(start) else { return nil }
        let delimiter = source[start...].prefix(while: { $0 == 0x60 }).count
        guard delimiter > 0, upper.column > delimiter else { return nil }
        lower.column += delimiter
        upper.column -= delimiter
        return lower < upper ? lower..<upper : nil
    }

    private mutating func inlines(_ node: Markup, in parent: PresentationIntent,
                                  style: InlinePresentationIntent = [], link: URL? = nil, image: URL? = nil) -> Bool {
        for child in node.children {
            switch child {
            case let text as Text:
                guard text.range != nil else { return false }
                // Foundation links bare addresses while this upstream parser does
                // not. Incomplete link destinations can also contain such text.
                if link == nil, image == nil,
                   text.string.contains("://") || text.string.localizedCaseInsensitiveContains("www.") || text.string.contains("@") {
                    return false
                }
                append(text.string, in: parent, style: style, link: link, image: image, range: text.range)
            case let code as InlineCode:
                guard let range = code.range, let body = codeBodyRange(range) else { return false }
                append(code.code, in: parent, style: style.union(.code), link: link, image: image, range: body)
            case let html as InlineHTML:
                append(html.rawHTML, in: parent, style: style.union(.inlineHTML), link: link, image: image, range: html.range)
            case is SoftBreak:
                append(" ", in: parent, style: style.union(.softBreak), link: link, image: image)
            case is LineBreak:
                append("\n", in: parent, style: style.union(.lineBreak), link: link, image: image)
            case is Emphasis:
                guard inlines(child, in: parent, style: style.union(.emphasized), link: link, image: image) else { return false }
            case is Strong:
                guard inlines(child, in: parent, style: style.union(.stronglyEmphasized), link: link, image: image) else { return false }
            case is Strikethrough:
                guard inlines(child, in: parent, style: style.union(.strikethrough), link: link, image: image) else { return false }
            case let target as Link:
                guard inlines(child, in: parent, style: style, link: target.destination.flatMap { URL(string: $0) }, image: image) else { return false }
            case let target as Image:
                guard inlines(child, in: parent, style: style, link: link, image: target.source.flatMap { URL(string: $0) }) else { return false }
            default:
                return false
            }
        }
        return true
    }
}
