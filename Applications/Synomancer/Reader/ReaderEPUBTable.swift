import CoreText
import Foundation

struct ReaderEPUBTable {
    struct Cell {
        let element: ReaderEPUBChapter.Element
        let row: Int
        let column: Int
        let rowSpan: Int
        let columnSpan: Int
        let group: Int
        let header: Bool

        var rows: Range<Int> { row..<row + rowSpan }
        var columns: Range<Int> { column..<column + columnSpan }
    }

    struct ColumnDeclaration {
        let element: ReaderEPUBChapter.Element
        let span: Range<Int>
    }

    let element: ReaderEPUBChapter.Element
    let caption: ReaderEPUBChapter.Element?
    let rows: [ReaderEPUBChapter.Element]
    let cells: [Cell]
    let rowCount: Int
    let columnCount: Int
    let columns: [ColumnDeclaration]
    let headerCount: Int
    private let headingCells: [Cell]

    static func read(_ chapter: ReaderEPUBChapter) -> [Self] {
        let roots = chapter.elements.filter { $0.name == "table" }
        guard !roots.isEmpty else { return [] }
        let children = Dictionary(grouping: chapter.elements.dropFirst()) { Array($0.path.dropLast()) }
        var paths: Set<[Int]> = []
        return roots.compactMap { root in
            var ancestor = root.path
            while !ancestor.isEmpty {
                ancestor.removeLast()
                if paths.contains(ancestor) { return nil }
            }
            guard let table = Self(element: root, children: children) else { return nil }
            paths.insert(root.path)
            return table
        }
    }

    init?(element: ReaderEPUBChapter.Element, children: [[Int]: [ReaderEPUBChapter.Element]]) {
        let direct = children[element.path, default: []]
        self.element = element
        caption = direct.first { $0.name == "caption" }
        var groups: [(rows: [ReaderEPUBChapter.Element], heading: Bool)] = []
        var implicit: [ReaderEPUBChapter.Element] = []
        for child in direct {
            if child.name == "tr" { implicit.append(child) }
            if ["thead", "tbody", "tfoot"].contains(child.name) {
                if !implicit.isEmpty { groups.append((implicit, false)); implicit.removeAll() }
                groups.append((children[child.path, default: []].filter { $0.name == "tr" }, child.name == "thead"))
            }
        }
        if !implicit.isEmpty { groups.append((implicit, false)) }
        rows = groups.flatMap(\.rows)
        rowCount = rows.count
        guard (1...4096).contains(rowCount) else { return nil }

        let maxColumns = 128
        var occupied = [Int](repeating: 0, count: maxColumns)
        var cells: [Cell] = []
        var row = 0
        var columnCount = 0
        var headerCount = 0
        let explicitHead = groups.contains { $0.heading }
        for (section, group) in groups.enumerated() {
            for (position, entry) in group.rows.enumerated() {
                let elements = children[entry.path, default: []].filter { $0.name == "td" || $0.name == "th" }
                let header = group.heading || (!explicitHead && !elements.isEmpty && elements.allSatisfy { $0.name == "th" })
                if header, headerCount == row { headerCount += 1 }
                var column = 0
                for cell in elements {
                    let across = max(1, Int(cell.attributes["colspan"] ?? "") ?? 1)
                    let value = Int(cell.attributes["rowspan"] ?? "") ?? 1
                    let remaining = group.rows.count - position
                    let down = value == 0 ? remaining : min(remaining, max(1, value))
                    guard across <= maxColumns else { return nil }
                    while column <= maxColumns - across,
                          let conflict = (column..<column + across).first(where: { occupied[$0] > row }) {
                        column = conflict + 1
                    }
                    guard column <= maxColumns - across, cells.count < 8192 else { return nil }
                    let headerCell = cell.name == "th" || group.heading
                    cells.append(Cell(element: cell, row: row, column: column, rowSpan: down, columnSpan: across,
                                      group: section, header: headerCell))
                    for index in column..<column + across { occupied[index] = row + down }
                    column += across
                    columnCount = max(columnCount, column)
                }
                row += 1
            }
        }
        guard !cells.isEmpty else { return nil }
        self.cells = cells
        headingCells = cells.filter(\.header)
        self.columnCount = columnCount
        self.headerCount = headerCount
        var track = 0
        var columns: [ColumnDeclaration] = []
        func addColumn(_ element: ReaderEPUBChapter.Element) {
            let end = track + min(columnCount - track, max(1, Int(element.attributes["span"] ?? "") ?? 1))
            if end > track { columns.append(ColumnDeclaration(element: element, span: track..<end)) }
            track = end
        }
        for column in direct where column.name == "col" || column.name == "colgroup" {
            let children = children[column.path, default: []].filter { $0.name == "col" }
            if children.isEmpty { addColumn(column); continue }
            let first = track
            for child in children { addColumn(child) }
            if first < track { columns.append(ColumnDeclaration(element: column, span: first..<track)) }
        }
        self.columns = columns
    }

    func headings(for cell: Cell) -> [Cell] {
        guard !cell.header else { return [] }
        let ids = cell.element.attributes["headers"]?.split(whereSeparator: \.isWhitespace).map(String.init)
        return headingCells.filter { head in
            if let ids { return head.element.id.map(ids.contains) ?? false }
            let above = head.row < cell.row && head.columns.overlaps(cell.columns)
            let beside = head.column < cell.column && head.rows.overlaps(cell.rows)
            switch head.element.attributes["scope"] {
            case "row": return beside
            case "rowgroup": return head.group == cell.group && head.column < cell.column
            case "col", "colgroup": return above
            default: return head.row < headerCount ? above : beside
            }
        }
    }
}

/// Grid coordinates have columns on the inline axis and rows on the block axis.
struct ReaderEPUBTableAxes {
    enum Edge {
        case inlineStart, inlineEnd, blockStart, blockEnd
    }

    let mode: ReaderEPUBWritingMode
    let rightToLeft: Bool

    var vertical: Bool { mode != .horizontal }

    /// The same transpose maps sizes in either direction.
    func transpose(_ size: CGSize) -> CGSize {
        vertical ? CGSize(width: size.height, height: size.width) : size
    }

    func physical(_ rect: CGRect, in logicalSize: CGSize, at origin: CGPoint) -> CGRect {
        let inline = rightToLeft ? logicalSize.width - rect.maxX : rect.minX
        let block = mode == .verticalRightToLeft ? logicalSize.height - rect.maxY : rect.minY
        return CGRect(x: origin.x + (vertical ? block : inline), y: origin.y + (vertical ? inline : block),
                      width: vertical ? rect.height : rect.width, height: vertical ? rect.width : rect.height)
    }

    func logical(_ rect: CGRect, in logicalSize: CGSize, at origin: CGPoint) -> CGRect {
        let x = rect.minX - origin.x
        let y = rect.minY - origin.y
        let size = transpose(rect.size)
        let inline = vertical ? y : x
        let block = vertical ? x : y
        return CGRect(x: rightToLeft ? logicalSize.width - inline - size.width : inline,
                      y: mode == .verticalRightToLeft ? logicalSize.height - block - size.height : block,
                      width: size.width, height: size.height)
    }

    func logical(_ side: ReaderEPUBBoxBorder.Side) -> Edge {
        switch (mode, side) {
        case (.horizontal, .left), (.verticalLeftToRight, .top), (.verticalRightToLeft, .top):
            return rightToLeft ? .inlineEnd : .inlineStart
        case (.horizontal, .right), (.verticalLeftToRight, .bottom), (.verticalRightToLeft, .bottom):
            return rightToLeft ? .inlineStart : .inlineEnd
        case (.horizontal, .top), (.verticalLeftToRight, .left), (.verticalRightToLeft, .right):
            return .blockStart
        case (.horizontal, .bottom), (.verticalLeftToRight, .right), (.verticalRightToLeft, .left):
            return .blockEnd
        }
    }

    func physicalInsets(_ value: (Edge) -> CGFloat) -> ReaderEPUBBoxInsets {
        ReaderEPUBBoxInsets(top: value(logical(.top)), right: value(logical(.right)),
                            bottom: value(logical(.bottom)), left: value(logical(.left)))
    }

    func inlineStart(_ insets: ReaderEPUBBoxInsets) -> CGFloat {
        vertical ? (rightToLeft ? insets.bottom : insets.top) : (rightToLeft ? insets.right : insets.left)
    }

    func blockStart(_ insets: ReaderEPUBBoxInsets) -> CGFloat {
        switch mode {
        case .horizontal: return insets.top
        case .verticalLeftToRight: return insets.left
        case .verticalRightToLeft: return insets.right
        }
    }

    func dimensions(_ insets: ReaderEPUBBoxInsets) -> CGSize {
        transpose(CGSize(width: insets.left + insets.right, height: insets.top + insets.bottom))
    }
}

/// An edge belongs to a complete span of tracks until another edge ends or begins along that span.
struct ReaderEPUBTableBorders {
    private typealias Side = ReaderEPUBBoxBorder.Side
    private typealias Border = ReaderEPUBBoxBorder
    typealias Insets = ReaderEPUBBoxInsets

    private struct Candidate {
        var span: Range<Int>
        let border: Border
        let origin: Int
        let row: Int
        let column: Int

        var priority: (Int, CGFloat, Int, Int, Int, Int) {
            (border.style == .hidden ? 1 : 0, border.width, border.style.priority, origin, -row, -column)
        }
    }

    let collapses: Bool
    let axes: ReaderEPUBTableAxes
    /// Inline and block gaps. The CSS pair itself is in physical order.
    let spacing: CGSize
    private let table: ReaderEPUBTable
    private let outer: [Side: Border]
    private let cellBorders: [[Int]: [Side: Border]]
    private let blockEdges: [Int: [Candidate]]
    private let inlineEdges: [Int: [Candidate]]

    init(table: ReaderEPUBTable, children: [[Int]: [ReaderEPUBChapter.Element]], css: ReaderEPUBCSS,
         collapses: Bool, axes: ReaderEPUBTableAxes, spacing: CGSize,
         typography: (ReaderEPUBChapter.Element) -> (em: CGFloat, color: CGColor?)) {
        self.table = table
        self.collapses = collapses
        self.axes = axes
        self.spacing = collapses ? .zero : axes.transpose(spacing)
        let legacy = table.element.attributes["border"].flatMap { value in
            value.isEmpty ? 1 : Border.width(value, em: 16)
        } ?? 0
        func borders(_ element: ReaderEPUBChapter.Element, fallback: CGFloat = 0) -> [Side: Border] {
            Border.resolve(css.declarations(for: element), fallback: fallback) { typography(element) }
        }
        outer = borders(table.element, fallback: legacy)
        cellBorders = Dictionary(uniqueKeysWithValues: table.cells.map {
            ($0.element.path, borders($0.element, fallback: legacy > 0 ? 1 : 0))
        })
        guard collapses else { blockEdges = [:]; inlineEdges = [:]; return }
        var across: [Int: [Candidate]] = [:]
        var down: [Int: [Candidate]] = [:]
        func add(_ sides: [Side: Border], rows: Range<Int>, columns: Range<Int>, origin: Int) {
            for (side, border) in sides {
                let side = axes.logical(side)
                let candidate = Candidate(span: side == .blockStart || side == .blockEnd ? columns : rows, border: border,
                                          origin: origin, row: rows.lowerBound, column: columns.lowerBound)
                switch side {
                case .blockStart: across[rows.lowerBound, default: []].append(candidate)
                case .blockEnd: across[rows.upperBound, default: []].append(candidate)
                case .inlineStart: down[columns.lowerBound, default: []].append(candidate)
                case .inlineEnd: down[columns.upperBound, default: []].append(candidate)
                }
            }
        }
        let allRows = 0..<table.rowCount
        let allColumns = 0..<table.columnCount
        add(outer, rows: allRows, columns: allColumns, origin: 0)
        for column in table.columns {
            add(borders(column.element), rows: allRows, columns: column.span, origin: column.element.name == "col" ? 2 : 1)
        }
        let rowGroups = Dictionary(grouping: allRows) { Array(table.rows[$0].path.dropLast()) }
        for group in children[table.element.path, default: []] {
            if let indices = rowGroups[group.path], let first = indices.first, let last = indices.last {
                add(borders(group), rows: first..<last + 1, columns: allColumns, origin: 3)
            }
        }
        for (index, row) in table.rows.enumerated() {
            add(borders(row), rows: index..<index + 1, columns: allColumns, origin: 4)
        }
        for cell in table.cells {
            add(cellBorders[cell.element.path] ?? [:], rows: cell.rows, columns: cell.columns, origin: 5)
        }
        var horizontalGaps: [Int: [Range<Int>]] = [:]
        var verticalGaps: [Int: [Range<Int>]] = [:]
        for cell in table.cells {
            for line in cell.rows.dropFirst() where across[line] != nil {
                horizontalGaps[line, default: []].append(cell.columns)
            }
            for line in cell.columns.dropFirst() where down[line] != nil {
                verticalGaps[line, default: []].append(cell.rows)
            }
        }
        blockEdges = Dictionary(uniqueKeysWithValues: across.map { ($0, Self.resolve($1, gaps: horizontalGaps[$0] ?? [])) })
        inlineEdges = Dictionary(uniqueKeysWithValues: down.map { ($0, Self.resolve($1, gaps: verticalGaps[$0] ?? [])) })
    }

    private static func resolve(_ edges: [Candidate], gaps: [Range<Int>]) -> [Candidate] {
        let starts = edges.sorted { $0.span.lowerBound < $1.span.lowerBound }
        let holes = gaps.sorted { $0.lowerBound < $1.lowerBound }
        let boundaries = Set((edges.map(\.span) + gaps).flatMap { [$0.lowerBound, $0.upperBound] }).sorted()
        var active: [Candidate] = []
        var next = 0
        var gap = 0
        var result: [Candidate] = []
        for (lower, upper) in zip(boundaries, boundaries.dropFirst()) {
            active.removeAll { $0.span.upperBound <= lower }
            while next < starts.count, starts[next].span.lowerBound == lower {
                active.append(starts[next])
                next += 1
            }
            while gap < holes.count, holes[gap].upperBound <= lower { gap += 1 }
            if gap < holes.count, holes[gap].contains(lower) { continue }
            guard var winner = active.max(by: { $0.priority < $1.priority }), winner.border.visibleWidth > 0 else { continue }
            if let previous = result.last, previous.span.upperBound == lower,
               previous.border == winner.border, previous.origin == winner.origin {
                result[result.count - 1].span = previous.span.lowerBound..<upper
            } else {
                winner.span = lower..<upper
                result.append(winner)
            }
        }
        return result
    }

    var tableInsets: Insets { insets(rows: 0..<table.rowCount, columns: 0..<table.columnCount, own: outer) }

    func insets(for cell: ReaderEPUBTable.Cell) -> Insets {
        insets(rows: cell.rows, columns: cell.columns, own: cellBorders[cell.element.path] ?? [:])
    }

    private func half(_ edges: [Candidate]?, across span: Range<Int>) -> CGFloat {
        guard let edges else { return 0 }
        var first = 0
        var end = edges.count
        while first < end {
            let middle = first + (end - first) / 2
            if edges[middle].span.upperBound <= span.lowerBound { first = middle + 1 }
            else { end = middle }
        }
        let visible = edges[first...].lazy.prefix { $0.span.lowerBound < span.upperBound }
        return (visible.map(\.border.width).max() ?? 0) / 2
    }

    private func insets(rows: Range<Int>, columns: Range<Int>, own: [Side: Border]) -> Insets {
        if collapses {
            return axes.physicalInsets { edge in
                switch edge {
                case .blockStart: half(blockEdges[rows.lowerBound], across: columns)
                case .blockEnd: half(blockEdges[rows.upperBound], across: columns)
                case .inlineStart: half(inlineEdges[columns.lowerBound], across: rows)
                case .inlineEnd: half(inlineEdges[columns.upperBound], across: rows)
                }
            }
        }
        return Border.insets(for: own)
    }

    typealias Paint = (path: CGPath, color: CGColor)

    func separatePaints(in rect: CGRect, cell: ReaderEPUBTable.Cell? = nil) -> [Paint] {
        guard !collapses else { return [] }
        let borders = cell.map { cellBorders[$0.element.path] ?? [:] } ?? outer
        return Side.allCases.flatMap { side -> [Paint] in
            guard let border = borders[side], border.visibleWidth > 0 else { return [] }
            let half = border.width / 2
            let top = rect.minY + (borders[.top]?.visibleWidth ?? 0)
            let bottom = rect.maxY - (borders[.bottom]?.visibleWidth ?? 0)
            return switch side {
            case .top: Self.paint(border, along: rect.minX..<rect.maxX, at: rect.minY + half, horizontal: true)
            case .bottom: Self.paint(border, along: rect.minX..<rect.maxX, at: rect.maxY - half, horizontal: true)
            case .left: Self.paint(border, along: top..<max(top, bottom), at: rect.minX + half, horizontal: false)
            case .right: Self.paint(border, along: top..<max(top, bottom), at: rect.maxX - half, horizontal: false)
            }
        }
    }

    func collapsedPaints(columns: [CGFloat], rows: [CGFloat], logicalSize: CGSize, origin: CGPoint) -> [Paint] {
        guard collapses else { return [] }
        var edges: [(edge: Candidate, line: Int, alongInline: Bool)] = []
        for (line, list) in blockEdges { edges += list.map { ($0, line, true) } }
        for (line, list) in inlineEdges { edges += list.map { ($0, line, false) } }
        return edges.sorted {
            if $0.edge.priority != $1.edge.priority { return $0.edge.priority < $1.edge.priority }
            return ($0.alongInline ? 1 : 0, $0.line, $0.edge.span.lowerBound) < ($1.alongInline ? 1 : 0, $1.line, $1.edge.span.lowerBound)
        }.flatMap { edge, line, alongInline in
            let start = edge.span.lowerBound
            let end = edge.span.upperBound
            let local: CGRect
            if alongInline {
                // Only the outside corners need an overhang. Internal ends meet at the track intersection.
                let adjacent = max(0, line - 1)..<min(table.rowCount, line + 1)
                let first = columns[start] - (start == 0 ? half(inlineEdges[start], across: adjacent) : 0)
                let last = columns[end] + (end == table.columnCount ? half(inlineEdges[end], across: adjacent) : 0)
                local = CGRect(x: first, y: rows[line], width: last - first, height: 0)
            } else {
                local = CGRect(x: columns[line], y: rows[start], width: 0, height: rows[end] - rows[start])
            }
            let segment = axes.physical(local, in: logicalSize, at: origin)
            let horizontal = alongInline != axes.vertical
            return Self.paint(edge.border, along: horizontal ? segment.minX..<segment.maxX : segment.minY..<segment.maxY,
                              at: horizontal ? segment.minY : segment.minX, horizontal: horizontal)
        }
    }

    private static func paint(_ border: Border, along span: Range<CGFloat>, at position: CGFloat,
                              horizontal: Bool) -> [Paint] {
        guard !span.isEmpty, border.color.alpha > 0 else { return [] }
        let width = border.width
        func stroke(_ thickness: CGFloat, offset: CGFloat = 0, cap: CGLineCap = .butt, dashes: [CGFloat] = []) -> CGPath {
            let line = CGMutablePath()
            let cross = position + offset
            line.move(to: horizontal ? CGPoint(x: span.lowerBound, y: cross) : CGPoint(x: cross, y: span.lowerBound))
            line.addLine(to: horizontal ? CGPoint(x: span.upperBound, y: cross) : CGPoint(x: cross, y: span.upperBound))
            let dashed = dashes.isEmpty ? line : line.copy(dashingWithPhase: 0, lengths: dashes)
            return dashed.copy(strokingWithWidth: thickness, lineCap: cap, lineJoin: .miter, miterLimit: 2)
        }
        switch border.style {
        case .none, .hidden: return []
        case .solid: return [(stroke(width), border.color)]
        case .dashed, .dotted:
            let dotted = border.style == .dotted
            let dashes: [CGFloat] = dotted ? [width * 0.01, 2 * width] : [3 * width, 2 * width]
            // Solid coverage avoids creating an unbounded path for an extremely small dash period.
            let pattern = (span.upperBound - span.lowerBound) / (dashes[0] + dashes[1]) <= 1024 ? dashes : []
            return [(stroke(width, cap: dotted ? .round : .butt, dashes: pattern), border.color)]
        case .double:
            return [(-width / 3), width / 3].map { (stroke(width / 3, offset: $0), border.color) }
        case .inset, .outset, .groove, .ridge:
            let light = border.style == .ridge || border.style == .outset
            let first = border.shade(light ? 0.28 : -0.28)
            let last = border.shade(light ? -0.28 : 0.28)
            return [(stroke(width / 2, offset: -width / 4), first),
                    (stroke(width / 2, offset: width / 4), last)]
        }
    }
}

/// A table is typeset once in its own coordinate space. Fragments own complete source lines.
struct ReaderEPUBTableLayout {
    struct PlacedCell {
        let source: ReaderEPUBChapter.Element
        let rect: CGRect
        let lines: [ReaderEPUBLayout.Line]
        let header: Bool
        let repeatHeading: Bool
        let caption: Bool
        let headings: [String]
    }

    struct Fragment {
        let cells: [PlacedCell]
        let width: CGFloat
        let height: CGFloat
        let source: Range<Int>

        var readingRanges: [Range<Int>] {
            cells.filter { !$0.repeatHeading }.flatMap { $0.lines.map(\.layoutRange) }.sorted { $0.lowerBound < $1.lowerBound }
        }
    }

    private struct CellMeasure {
        let minimum: CGFloat
        let preferred: CGFloat
    }

    private let table: ReaderEPUBTable
    private let axes: ReaderEPUBTableAxes
    private let cells: [PlacedCell]
    private let rowEdges: [CGFloat]
    private let captionBlock: CGFloat
    private let logicalSize: CGSize
    private let tallestLine: CGFloat
    private let padding: CGFloat = 7

    var whole: Fragment { fragment(cells, block: logicalSize.height) }

    init(table: ReaderEPUBTable, text: NSAttributedString, chapter: ReaderEPUBChapter, css: ReaderEPUBCSS,
         width available: CGFloat, fitColumn: Bool,
         axes: ReaderEPUBTableAxes = .init(mode: .horizontal, rightToLeft: false),
         layoutRange: (Range<Int>) -> Range<Int>) throws {
        self.table = table
        self.axes = axes
        let typesetter = CTTypesetterCreateWithAttributedString(text)
        let verticalSetter = axes.vertical ? CTFramesetterCreateWithAttributedString(text) : nil
        let string = text.string as NSString
        let reading = chapter.text.string as NSString
        let padding = self.padding
        let x = try Self.columnEdges(for: table, text: text, css: css, available: available, fitColumn: fitColumn,
                                     vertical: axes.vertical, layoutRange: layoutRange) { _ in 2 * padding }
        let inline = x.last!
        func lines(_ element: ReaderEPUBChapter.Element, extent: CGFloat, alignment: CGFloat) throws
            -> (lines: [ReaderEPUBLayout.Line], block: CGFloat) {
            let range = layoutRange(element.range)
            if let verticalSetter {
                return try ReaderEPUBLayout.verticalTableLines(verticalSetter, text: string, range: range,
                                                               inline: max(1, extent - 2 * padding), mode: axes.mode)
            }
            let laidOut = try Self.lines(in: range, using: typesetter, string: string,
                                         width: extent - 2 * padding, text: text, alignment: alignment)
            return (laidOut, laidOut.last?.bounds.maxY ?? 0)
        }
        let caption = try table.caption.map { try lines($0, extent: inline, alignment: 0) }
        captionBlock = caption.map { $0.block > 0 ? $0.block + 2 * padding : 0 } ?? 0
        var measured: [(lines: [ReaderEPUBLayout.Line], block: CGFloat)] = []
        var tallest: CGFloat = 1
        for cell in table.cells {
            let style = css.declarations(for: cell.element)
            let alignment: CGFloat = switch style["text-align"] {
            case "right": 1
            case "center": 0.5
            case "left", "start": 0
            default: cell.header ? 0.5 : 0
            }
            let extent = x[cell.columns.upperBound] - x[cell.column]
            let content = try lines(cell.element, extent: extent, alignment: alignment)
            tallest = max(tallest, content.lines.map { axes.vertical ? $0.bounds.width : $0.bounds.height }.max() ?? 0)
            measured.append(content)
        }
        let rowHeights = [CGFloat](repeating: 2 * padding + 5, count: table.rowCount)
        let heights = measured.map { $0.block > 0 ? $0.block + 2 * padding : 0 }
        let y = Self.rowEdges(for: table, startingAt: captionBlock, requested: rowHeights, cellHeights: heights)
        rowEdges = Array(y.dropFirst())
        logicalSize = CGSize(width: inline, height: y.last!)
        tallestLine = max(tallest, caption?.lines.map { axes.vertical ? $0.bounds.width : $0.bounds.height }.max() ?? 0)

        func position(_ content: (lines: [ReaderEPUBLayout.Line], block: CGFloat), in rect: CGRect) -> [ReaderEPUBLayout.Line] {
            let x = axes.mode == .verticalRightToLeft ? rect.maxX - padding - content.block : rect.minX + padding
            return content.lines.map { $0.translated(x: x, y: rect.minY + padding) }
        }
        var placements: [PlacedCell] = []
        if let source = table.caption, let caption, captionBlock > 0 {
            let rect = axes.physical(CGRect(x: 0, y: 0, width: inline, height: captionBlock), in: logicalSize, at: .zero)
            placements.append(PlacedCell(source: source, rect: rect, lines: position(caption, in: rect),
                                         header: false, repeatHeading: false, caption: true, headings: []))
        }
        for (cell, content) in zip(table.cells, measured) {
            let rect = axes.physical(CGRect(x: x[cell.column], y: y[cell.row],
                width: x[cell.columns.upperBound] - x[cell.column], height: y[cell.rows.upperBound] - y[cell.row]),
                in: logicalSize, at: .zero)
            let headings = table.headings(for: cell).filter { !$0.element.range.isEmpty }
                .map { reading.substring(with: NSRange($0.element.range)) }
            placements.append(PlacedCell(source: cell.element, rect: rect, lines: position(content, in: rect),
                                         header: cell.header, repeatHeading: false, caption: false, headings: headings))
        }
        cells = placements
    }

    private func fragment(_ cells: [PlacedCell], block: CGFloat) -> Fragment {
        let size = axes.transpose(CGSize(width: logicalSize.width, height: block))
        return Fragment(cells: cells, width: size.width, height: size.height, source: table.element.range)
    }

    static func columnEdges(for table: ReaderEPUBTable, text: NSAttributedString, css: ReaderEPUBCSS,
                            available: CGFloat, fitColumn: Bool, fixed: Bool = false, vertical: Bool = false,
                            authoredWidth: CGFloat? = nil, inlineSpacing: CGFloat = 0,
                            layoutRange: (Range<Int>) -> Range<Int>,
                            mediaWidth: (ReaderEPUBChapter.Element) -> CGFloat = { _ in 0 },
                            horizontalPadding: (ReaderEPUBTable.Cell) -> CGFloat) throws -> [CGFloat] {
        let string = text.string as NSString
        let minimumTrack: CGFloat = fixed ? 1 : 44
        let dimension = vertical ? "height" : "width"
        let minDimension = vertical ? "min-height" : "min-width"
        var minimum = [CGFloat](repeating: minimumTrack, count: table.columnCount)
        if vertical {
            // Column group dimensions supply the default for their individual tracks.
            for column in table.columns.reversed() {
                let style = css.declarations(for: column.element)
                if let size = width(style[dimension] ?? style["inline-size"] ?? column.element.attributes[dimension], available: available) {
                    for track in column.span { minimum[track] = max(minimumTrack, size) }
                }
            }
        }
        var preferred = minimum
        for cell in table.cells {
            try Task.checkCancellation()
            let style = css.declarations(for: cell.element)
            let padding = horizontalPadding(cell)
            let range = layoutRange(cell.element.range)
            let metrics = measure(range, text: text, string: string,
                                  minimumTrack: minimumTrack, padding: padding)
            let minimumGlyph: CGFloat
            if vertical, !range.isEmpty,
               let font = text.attribute(.init(kCTFontAttributeName as String), at: range.lowerBound, effectiveRange: nil) {
                minimumGlyph = ceil(CTFontGetSize(font as! CTFont)) + padding
            } else { minimumGlyph = 0 }
            let declared = width(style[dimension] ?? style["inline-size"] ?? cell.element.attributes[dimension], available: available) ?? 0
            let minWidth = width(style[minDimension] ?? style["min-inline-size"], available: available) ?? 0
            let requested = fixed && style["box-sizing"] != "border-box" && declared > 0 ? declared + padding : declared
            let media = mediaWidth(cell.element) + (fixed ? padding : 0)
            let spannedGaps = CGFloat(cell.columnSpan - 1) * inlineSpacing
            extend(&minimum, in: cell.columns, to: max(metrics.minimum, minimumGlyph, media, minWidth, fitColumn ? 0 : requested) - spannedGaps)
            extend(&preferred, in: cell.columns, to: max(metrics.preferred, media, minWidth, requested) - spannedGaps)
        }
        for index in preferred.indices { preferred[index] = max(minimum[index], preferred[index]) }
        let base = minimum.reduce(0, +)
        let natural = preferred.reduce(0, +)
        let style = css.declarations(for: table.element)
        let requested = authoredWidth ?? width(style[dimension] ?? style["inline-size"] ?? table.element.attributes[dimension], available: available)
        let floor = width(style[minDimension] ?? style["min-inline-size"], available: available) ?? 0
        let preferredWidth = requested ?? min(available, natural)
        let total = max(base, floor, fitColumn ? min(available, preferredWidth) : preferredWidth)
        let room = total - base
        let desire = natural - base
        let widths = minimum.indices.map { index in
            minimum[index] + (desire > 0 ? (preferred[index] - minimum[index]) * min(room, desire) / desire : 0)
                + max(0, room - desire) / CGFloat(minimum.count)
        }
        return widths.reduce(into: [CGFloat(0)]) { $0.append($0.last! + $1) }
    }

    static func rowEdges(for table: ReaderEPUBTable, startingAt top: CGFloat, requested: [CGFloat],
                         cellHeights: [CGFloat]) -> [CGFloat] {
        var heights = requested
        for (cell, height) in zip(table.cells, cellHeights) where cell.rowSpan == 1 {
            heights[cell.row] = max(heights[cell.row], height)
        }
        for (cell, height) in zip(table.cells, cellHeights) where cell.rowSpan > 1 {
            extend(&heights, in: cell.rows, to: height)
        }
        return heights.reduce(into: [top]) { $0.append($0.last! + $1) }
    }

    func fragments(height available: CGFloat) throws -> [Fragment] {
        let headerEnd = table.headerCount > 0 ? rowEdges[table.headerCount - 1] : captionBlock
        let headerExtent = headerEnd - captionBlock
        let repeatable = headerExtent > 0 && headerExtent <= available * 0.4
        let continuationCapacity = available - (repeatable ? headerExtent : 0)
        let lineEnds = cells.flatMap(\.lines).map { blockBounds(of: $0.bounds).upperBound }.sorted()
        let tableEnd = logicalSize.height
        var nextLine = 0
        var start: CGFloat = 0
        var fragments: [Fragment] = []
        while start < tableEnd {
            try Task.checkCancellation()
            let repeatHeader = start >= headerEnd && repeatable
            let headerSpace = repeatHeader ? headerExtent : 0
            let capacity = max(1, available - headerSpace)
            let reserve = min(tallestLine, max(0, capacity - 1))
            let limit = min(tableEnd, start + capacity - reserve)
            let breaks = ([captionBlock] + rowEdges).last { $0 > start && $0 <= limit }
            var end = breaks ?? limit
            // A row that will need several pages can start in the space left on this one.
            if let boundary = breaks, let next = rowEdges.first(where: { $0 > boundary }), next - boundary > continuationCapacity {
                end = limit
            }
            while nextLine < lineEnds.count, lineEnds[nextLine] <= start { nextLine += 1 }
            if nextLine < lineEnds.count, lineEnds[nextLine] > end {
                end = min(tableEnd, max(end, min(lineEnds[nextLine], start + capacity)))
            }
            let body = strip(start..<end, top: headerSpace, capacity: capacity, repeated: false)
            let headings = repeatHeader
                ? strip(captionBlock..<headerEnd, top: 0, capacity: headerExtent, repeated: true) : []
            let extent = min(available, max(headerSpace + end - start, body.map(\.block.upperBound).max() ?? 0))
            fragments.append(fragment((headings + body).map { materialize($0, extent: extent) }, block: extent))
            start = end
            if fragments.count > 4096 { throw ReaderEPUBError.resourceLimit }
        }
        return fragments
    }

    private struct CellSlice {
        let cell: PlacedCell
        let block: Range<CGFloat>
        let lines: [ReaderEPUBLayout.Line]
        let move: CGFloat
        let repeated: Bool
    }

    private func blockBounds(of rect: CGRect) -> Range<CGFloat> {
        switch axes.mode {
        case .horizontal: return rect.minY..<rect.maxY
        case .verticalLeftToRight: return rect.minX..<rect.maxX
        case .verticalRightToLeft: return (logicalSize.height - rect.maxX)..<(logicalSize.height - rect.minX)
        }
    }

    private func strip(_ band: Range<CGFloat>, top: CGFloat, capacity: CGFloat, repeated: Bool) -> [CellSlice] {
        cells.prefix(while: { blockBounds(of: $0.rect).lowerBound < band.upperBound }).compactMap { cell in
            let bounds = blockBounds(of: cell.rect)
            let first = max(band.lowerBound, bounds.lowerBound)
            let last = min(band.upperBound, bounds.upperBound)
            guard first < last else { return nil }
            let owned = cell.lines.filter {
                let end = blockBounds(of: $0.bounds).upperBound
                return end > band.lowerBound && end <= band.upperBound
            }
            let shift = owned.first.map { max(0, first - blockBounds(of: $0.bounds).lowerBound) } ?? 0
            let move = top - band.lowerBound
            let bottom = min(top + capacity,
                             max(last + move, owned.last.map { blockBounds(of: $0.bounds).upperBound + move + shift } ?? 0))
            return CellSlice(cell: cell, block: (first + move)..<max(first + move, bottom),
                             lines: owned, move: move + shift, repeated: repeated)
        }
    }

    private func materialize(_ slice: CellSlice, extent: CGFloat) -> PlacedCell {
        let cell = slice.cell
        let rect: CGRect
        let move: CGPoint
        switch axes.mode {
        case .horizontal:
            rect = CGRect(x: cell.rect.minX, y: slice.block.lowerBound, width: cell.rect.width, height: slice.block.upperBound - slice.block.lowerBound)
            move = CGPoint(x: 0, y: slice.move)
        case .verticalLeftToRight:
            rect = CGRect(x: slice.block.lowerBound, y: cell.rect.minY, width: slice.block.upperBound - slice.block.lowerBound, height: cell.rect.height)
            move = CGPoint(x: slice.move, y: 0)
        case .verticalRightToLeft:
            rect = CGRect(x: extent - slice.block.upperBound, y: cell.rect.minY,
                          width: slice.block.upperBound - slice.block.lowerBound, height: cell.rect.height)
            move = CGPoint(x: extent - logicalSize.height - slice.move, y: 0)
        }
        return PlacedCell(source: cell.source, rect: rect, lines: slice.lines.map { $0.translated(x: move.x, y: move.y) },
                          header: cell.header, repeatHeading: slice.repeated, caption: cell.caption, headings: cell.headings)
    }

    private static func width(_ value: String?, available: CGFloat) -> CGFloat? {
        guard let value = value?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() else { return nil }
        let number = value.hasSuffix("%") ? Double(value.dropLast()).map { $0 * available / 100 }
            : Double(value.hasSuffix("px") ? String(value.dropLast(2)) : value)
        guard let number, number.isFinite, number > 0 else { return nil }
        return min(4096, number)
    }

    private static func extend(_ values: inout [CGFloat], in range: Range<Int>, to extent: CGFloat) {
        let extra = max(0, extent - values[range].reduce(0, +)) / CGFloat(range.count)
        for index in range { values[index] += extra }
    }

    private static func measure(_ range: Range<Int>, text: NSAttributedString, string: NSString,
                                minimumTrack: CGFloat, padding: CGFloat) -> CellMeasure {
        guard !range.isEmpty else { return CellMeasure(minimum: minimumTrack, preferred: minimumTrack) }
        let value = string.substring(with: NSRange(range))
        let sample = String(value.prefix(512))
        let attributes = text.attributes(at: range.lowerBound, effectiveRange: nil)
        let clean = attributes.filter { $0.key.rawValue != kCTRunDelegateAttributeName as String }
        func measure(_ value: String) -> CGFloat {
            let line = CTLineCreateWithAttributedString(NSAttributedString(string: value, attributes: clean))
            return CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil))
        }
        let tokens = sample.split(whereSeparator: { character in
            character.isWhitespace || character.unicodeScalars.contains { (0x2e80...0x9fff).contains($0.value) }
        })
        let widest = tokens.map { measure(String($0.prefix(48))) }.max() ?? 0
        let natural = sample.split(separator: "\n").map { measure(String($0)) }.max() ?? 0
        let minimum = max(minimumTrack, min(220, widest + padding))
        return CellMeasure(minimum: minimum, preferred: max(minimum, min(260, natural + padding)))
    }

    private static func lines(in range: Range<Int>, using typesetter: CTTypesetter, string: NSString,
                              width: CGFloat, text: NSAttributedString, alignment: CGFloat) throws -> [ReaderEPUBLayout.Line] {
        var offset = range.lowerBound
        var top: CGFloat = 0
        var lines: [ReaderEPUBLayout.Line] = []
        while offset < range.upperBound {
            try Task.checkCancellation()
            let proposed = CTTypesetterSuggestLineBreak(typesetter, offset, max(1, width))
            let count = min(range.upperBound - offset, proposed > 0 ? proposed :
                NSMaxRange(string.rangeOfComposedCharacterSequence(at: offset)) - offset)
            let line = CTTypesetterCreateLine(typesetter, CFRange(location: offset, length: count))
            var ascent: CGFloat = 0
            CTLineGetTypographicBounds(line, &ascent, nil, nil)
            let pen = CTLineGetPenOffsetForFlush(line, alignment, width)
            let laidOut = ReaderEPUBLayout.makeLine(line, baseline: CGPoint(x: max(0, pen), y: top + ascent), mode: .horizontal)
            lines.append(laidOut)
            var leading: CGFloat = 0
            if let style = text.attribute(.init(kCTParagraphStyleAttributeName as String), at: offset, effectiveRange: nil) {
                CTParagraphStyleGetValueForSpecifier(style as! CTParagraphStyle, .lineSpacingAdjustment, MemoryLayout<CGFloat>.size, &leading)
            }
            top = laidOut.bounds.maxY + max(2, leading)
            offset += count
        }
        return lines
    }
}
