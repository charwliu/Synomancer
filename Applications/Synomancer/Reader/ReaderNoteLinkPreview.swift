import Foundation

struct ReaderNoteLinkPreview {
    struct Target: Identifiable {
        let destination: ReaderNoteWikiLink.Destination
        let revision: ReaderNoteRevision
        let anchor: ReaderNoteWikiLink.Anchor?

        var id: ReaderNoteWikiLink.Destination.ID { destination.id }

        /// The preview uses saved source bytes, including the original heading marker and list syntax.
        func excerpt() -> Excerpt {
            let markdown = revision.markdown
            let source = markdown as NSString
            let span = excerptRange(in: markdown, source: source)
            let text = source.substring(with: span)[...]
            let limit = text.index(text.startIndex, offsetBy: 2_400, limitedBy: text.endIndex) ?? text.endIndex
            return .init(markdown: String(text[..<limit]), truncated: limit != text.endIndex)
        }

        var sourceSpan: NSRange {
            let markdown = revision.markdown
            return excerptRange(in: markdown, source: markdown as NSString)
        }

        private func excerptRange(in markdown: String, source: NSString) -> NSRange {
            let bodyStart = ReaderNoteLinkIndex.bodyStart(in: markdown)
            guard let bytes = destination.id.sourceBytes, bytes.lowerBound >= 0, bytes.upperBound <= revision.sourceLength,
                  let selection = ReaderCitedNote(revision: revision, sourceBytes: bytes).sourceRange else {
                return NSRange(bodyStart..<source.length)
            }
            let lines = source.lineRange(for: selection)
            guard case .heading = anchor else { return lines }
            let document = ReaderMarkdownDocument(markdown)
            guard let heading = document.blocks.firstIndex(where: { block in
                if case .header = block.kind {
                    return block.runs.contains { $0.sourceRange?.overlaps(Range(selection) ?? 0..<0) == true }
                }
                return false
            }), case .header(let level) = document.blocks[heading].kind else { return lines }
            for next in document.blocks.dropFirst(heading + 1) {
                guard case .header(let nextLevel) = next.kind, nextLevel <= level,
                      let offset = next.runs.compactMap(\.sourceRange?.lowerBound).min() else { continue }
                let end = source.lineRange(for: NSRange(location: offset, length: 0)).location
                if end >= NSMaxRange(lines) { return NSRange(lines.location..<end) }
            }
            return NSRange(lines.location..<source.length)
        }
    }

    struct Excerpt {
        let markdown: String
        let truncated: Bool
    }

    let targets: [Target]

    init(resolution: ReaderNoteWikiLink.Resolution, anchor: ReaderNoteWikiLink.Anchor?,
         notes: [ReaderPersonalNote], isPrivate: Bool) {
        targets = resolution.destinations.compactMap { destination in
            guard let note = notes.first(where: { $0.id == destination.noteID }),
                  note.current.id == destination.id.revision, note.current.isPrivate == isPrivate else { return nil }
            return Target(destination: destination, revision: note.current, anchor: anchor)
        }
    }
}
