import SwiftUI

struct NativeMarkdownView: View {
    let content: String
    @ScaledMetric(relativeTo: .body) private var bodySize: CGFloat = 17
    @State private var document = ReaderMarkdownDocument("", inlineTables: true)

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            ForEach(sections(in: document), id: \.lowerBound) { range in
                let block = document.blocks[range.lowerBound]
                if let table = block.table {
                    ReaderMarkdownTableGrid(table: table, source: document.source, bodySize: bodySize, citationCells: [:])
                        .frame(height: ReaderMarkdownTableGrid.height(for: table, bodySize: bodySize))
                } else if let code = block.code {
                    CodeBlockView(code: code.text, language: code.language)
                } else {
                    ReaderMarkdownAnswerView(document: document.fragment(document.blocks[range]))
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .textSelection(.enabled)
        .onChange(of: Data(content.utf8), initial: true) { _, _ in
            document = ReaderMarkdownDocument(content, inlineTables: true)
        }
    }

    private func sections(in document: ReaderMarkdownDocument) -> [Range<Int>] {
        var sections: [Range<Int>] = []
        var start = 0
        for (index, block) in document.blocks.enumerated() where block.table != nil || block.code != nil {
            if start < index { sections.append(start..<index) }
            sections.append(index..<(index + 1))
            start = index + 1
        }
        if start < document.blocks.count { sections.append(start..<document.blocks.count) }
        return sections
    }
}
