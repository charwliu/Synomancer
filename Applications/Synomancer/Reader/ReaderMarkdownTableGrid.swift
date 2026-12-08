import CoreText
import SwiftUI

struct ReaderMarkdownTableGrid: View {
    private struct Cell: Hashable {
        let row: Int
        let column: Int
    }

    let table: ReaderMarkdownTable
    let source: String
    let bodySize: CGFloat
    let citationCells: [NSRange: ReaderMarkdownTable.CitationCell]
    let openCitation: (ReaderAINoteInlineCitations.Link) -> Void
    var allowsEdits = true
    var editCell: ((Int, Int) -> Void)? = nil
    let change: (ReaderMarkdownTable.Mutation) -> Bool

    @State private var selected = Cell(row: 0, column: 0)
    @State private var editing: Cell?
    @State private var draft = ""
    @FocusState private var focused: Cell?

    static func rowHeight(for bodySize: CGFloat) -> CGFloat { ceil(max(38, bodySize * 1.85)) }

    static func height(for table: ReaderMarkdownTable, bodySize: CGFloat) -> CGFloat {
        rowHeight(for: bodySize) * CGFloat(table.rows.count + 1)
    }

    private var rowHeight: CGFloat { Self.rowHeight(for: bodySize) }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Menu("Table", systemImage: "tablecells") {
                    Button("Insert Row Below") { apply(.insertRow(after: selected.row)) }
                    Button("Delete Row", role: .destructive) { apply(.removeRow(selected.row)) }
                        .disabled(selected.row == 0)
                    Divider()
                    Button("Insert Column to the Right") { apply(.insertColumn(after: selected.column)) }
                    Button("Delete Column", role: .destructive) { apply(.removeColumn(selected.column)) }
                        .disabled(table.columns == 1)
                    Divider()
                    Menu("Column Alignment") {
                        Button("Align Left") { apply(.alignColumn(selected.column, .left)) }
                        Button("Align Center") { apply(.alignColumn(selected.column, .center)) }
                        Button("Align Right") { apply(.alignColumn(selected.column, .right)) }
                    }
                }
                .accessibilityIdentifier("MarkdownTableActions")
                .disabled(!allowsEdits || editing != nil)
                Spacer()
                if editing != nil {
                    Button("Cancel") { cancelCell() }
                        .keyboardShortcut(.cancelAction)
                    Button("Done") { finishCell() }
                }
            }
            .buttonStyle(.borderless)
            .padding(.horizontal, 8)
            .frame(height: rowHeight)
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
        }
        #if os(macOS)
        .background(Color(nsColor: .textBackgroundColor))
        #else
        .background(Color(uiColor: .systemBackground))
        #endif
        .overlay { RoundedRectangle(cornerRadius: 6).strokeBorder(.quaternary) }
        .clipShape(RoundedRectangle(cornerRadius: 6))
        .onChange(of: focused) { previous, current in
            if previous != nil, current == nil { finishCell() }
        }
        .onChange(of: allowsEdits) { if !allowsEdits { finishCell() } }
        .onChange(of: table) {
            selected = Cell(row: min(selected.row, table.rows.count - 1), column: min(selected.column, table.columns - 1))
        }
        .onDisappear { finishCell() }
    }

    @ViewBuilder
    private func cellView(_ cell: Cell) -> some View {
        if editing == cell {
            TextField("Cell Markdown", text: $draft)
                .textFieldStyle(.plain)
                .font(.system(size: bodySize, design: .monospaced))
                .autocorrectionDisabled()
                .focused($focused, equals: cell)
                .onSubmit(finishCell)
                .padding(.horizontal, 7)
                .accessibilityIdentifier("MarkdownTableCellEditor")
        } else if let presentation = citationCell(cell) {
            HStack(spacing: 3) {
                Text(presentation.text)
                    .font(cellFont(cell))
                    .lineLimit(1)
                    .frame(maxWidth: .infinity, alignment: alignment(cell.column))
                    .environment(\.openURL, OpenURLAction { url in
                        guard let link = presentation.links[url] else { return .discarded }
                        openCitation(link)
                        return .handled
                    })
                if allowsEdits {
                    Button { beginEditing(cell) } label: {
                        Image(systemName: "pencil")
                            .frame(width: 28, height: rowHeight)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Edit Cell")
                    .accessibilityIdentifier("MarkdownTableCell-\(cell.row)-\(cell.column)")
                }
            }
            .padding(.horizontal, 7)
            .background(selected == cell ? Color.accentColor.opacity(0.08) : .clear)
        } else {
            Button {
                beginEditing(cell)
            } label: {
                Text(ReaderMarkdownTable.displayCell(cellText(cell)))
                    .font(cellFont(cell))
                    .lineLimit(1)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: alignment(cell.column))
                    .padding(.horizontal, 7)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(!allowsEdits)
            .background(selected == cell ? Color.accentColor.opacity(0.08) : .clear)
            .accessibilityLabel(cellText(cell).isEmpty ? Text("Empty Cell") : Text(ReaderMarkdownTable.displayCell(cellText(cell))))
            .accessibilityIdentifier("MarkdownTableCell-\(cell.row)-\(cell.column)")
        }
    }

    private func beginEditing(_ cell: Cell) {
        guard allowsEdits else { return }
        finishCell()
        selected = cell
        if let editCell {
            editCell(cell.row, cell.column)
            return
        }
        draft = cellText(cell)
        editing = cell
        Task { @MainActor in
            if editing == cell { focused = cell }
        }
    }

    private func cancelCell() {
        editing = nil
        focused = nil
    }

    private func finishCell() {
        guard let cell = editing else { return }
        let value = draft
        cancelCell()
        if value != cellText(cell) { _ = change(.cell(row: cell.row, column: cell.column, value: value)) }
    }

    private func apply(_ mutation: ReaderMarkdownTable.Mutation) { _ = change(mutation) }

    private func cellText(_ cell: Cell) -> String { table.cellSource(row: cell.row, column: cell.column, in: source) }

    private func citationCell(_ cell: Cell) -> ReaderMarkdownTable.CitationCell? {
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
                let display = citation?.text ?? ReaderMarkdownTable.displayCell(cellText(cell))
                let line = CTLineCreateWithAttributedString(
                    NSAttributedString(string: String(display.characters), attributes: [fontKey: font])
                )
                return CTLineGetTypographicBounds(line, nil, nil, nil) + (citation == nil ? 0 : 31)
            }.max() ?? 0
            return max(88, ceil(widest * 1.12) + 22)
        }
    }
}

#if os(iOS)
struct ReaderMarkdownTableCellEditor: View {
    private let original: String
    let commit: (String) -> Bool

    @Environment(\.dismiss) private var dismiss
    @State private var markdown: String
    @State private var showsConflict = false
    @FocusState private var isFocused: Bool

    init(markdown: String, commit: @escaping (String) -> Bool) {
        original = markdown
        _markdown = State(initialValue: markdown)
        self.commit = commit
    }

    var body: some View {
        NavigationStack {
            Form {
                TextField("Cell Markdown", text: $markdown)
                    .font(.body.monospaced())
                    .autocorrectionDisabled()
                    .focused($isFocused)
                    .submitLabel(.done)
                    .onSubmit(finish)
                    .accessibilityIdentifier("MarkdownTableCellEditor")
            }
            .navigationTitle("Edit Cell")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) { Button("Done", action: finish) }
            }
            .alert("The note changed", isPresented: $showsConflict) {
                Button("OK", role: .cancel) {}
            } message: {
                Text(ReaderNoteError.versionsChanged.localizedDescription)
            }
        }
        .task { isFocused = true }
    }

    private func finish() {
        if markdown.utf8.elementsEqual(original.utf8) || commit(markdown) { dismiss() }
        else { showsConflict = true }
    }
}
#endif
