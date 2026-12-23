import Foundation
import SwiftMarkdown

extension ReaderMarkdownTable {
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
