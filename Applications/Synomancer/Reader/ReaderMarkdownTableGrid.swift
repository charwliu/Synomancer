import CoreText
import SwiftUI

struct ReaderMarkdownTableGrid: View {
    private struct Cell: Hashable {
        let row: Int
        let column: Int
    }

    let table: MarkdownTable
    let source: String
    let bodySize: CGFloat
    let citationCells: [NSRange: MarkdownTable.CitationCell]
    var openCitation: ((ReaderAINoteInlineCitations.Link) -> Void)? = nil
    static func rowHeight(for bodySize: CGFloat) -> CGFloat { ceil(max(38, bodySize * 1.85)) }

    static func height(for table: MarkdownTable, bodySize: CGFloat) -> CGFloat {
        rowHeight(for: bodySize) * CGFloat(table.rows.count)
    }

    private var rowHeight: CGFloat { Self.rowHeight(for: bodySize) }

    var body: some View {
        ScrollView(.horizontal) {
            let widths = columnWidths()
            VStack(spacing: 0) {
                ForEach(table.rows.indices, id: \.self) { row in
                    HStack(spacing: 0) {
                        ForEach(0..<table.columns, id: \.self) { column in
                            let cell = Cell(row: row, column: column)
                            cellView(cell)
                                .frame(width: widths[column], height: rowHeight)
                                .background(row == 0 ? Color.primary.opacity(0.06) : .clear)
                                .overlay(alignment: .trailing) { Rectangle().fill(.quaternary).frame(width: 1) }
                                .overlay(alignment: .bottom) { Rectangle().fill(.quaternary).frame(height: 1) }
                        }
                    }
                }
            }
        }
        .accessibilityIdentifier("MarkdownTableHorizontalScroll")
        #if os(macOS)
        .background(Color(nsColor: .textBackgroundColor))
        #else
        .background(Color(uiColor: .systemBackground))
        #endif
        .overlay { RoundedRectangle(cornerRadius: 6).strokeBorder(.quaternary) }
        .clipShape(RoundedRectangle(cornerRadius: 6))
    }

    private func cellView(_ cell: Cell) -> some View {
        let presentation = citationCell(cell)
        let display = presentation?.text ?? MarkdownTable.displayCell(cellText(cell))
        return Text(display)
            .font(cellFont(cell))
            .lineLimit(1)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: alignment(cell.column))
            .padding(.horizontal, 7)
            .environment(\.openURL, OpenURLAction { url in
                guard let presentation else { return .systemAction }
                guard let link = presentation.links[url], let openCitation else { return .discarded }
                openCitation(link)
                return .handled
            })
            .accessibilityIdentifier("MarkdownTableCell-\(cell.row)-\(cell.column)")
    }

    private func cellText(_ cell: Cell) -> String { table.cellSource(row: cell.row, column: cell.column, in: source) }

    private func citationCell(_ cell: Cell) -> MarkdownTable.CitationCell? {
        let contents = table.rows[cell.row].contents
        guard contents.indices.contains(cell.column) else { return nil }
        return citationCells[contents[cell.column]]
    }

    private func cellFont(_ cell: Cell) -> Font {
        .system(size: bodySize, weight: cell.row == 0 ? .semibold : .regular)
    }

    private func alignment(_ column: Int) -> SwiftUI.Alignment {
        switch table.alignments[column] {
        case .left: .leading
        case .center: .center
        case .right: .trailing
        }
    }

    private func columnWidths() -> [CGFloat] {
        let font = CTFontCreateUIFontForLanguage(.system, bodySize, nil) ?? CTFontCreateWithName("Helvetica" as CFString, bodySize, nil)
        let fontKey = NSAttributedString.Key(rawValue: kCTFontAttributeName as String)
        return (0..<table.columns).map { column in
            let widest = table.rows.indices.map { row in
                let cell = Cell(row: row, column: column)
                let citation = citationCell(cell)
                let display = citation?.text ?? MarkdownTable.displayCell(cellText(cell))
                let line = CTLineCreateWithAttributedString(
                    NSAttributedString(string: String(display.characters), attributes: [fontKey: font])
                )
                return CTLineGetTypographicBounds(line, nil, nil, nil)
            }.max() ?? 0
            return max(88, ceil(widest * 1.12) + 22)
        }
    }
}
