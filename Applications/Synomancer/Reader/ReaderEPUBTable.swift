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

    let element: ReaderEPUBChapter.Element
    let caption: ReaderEPUBChapter.Element?
    let rows: [ReaderEPUBChapter.Element]
    let cells: [Cell]
    let rowCount: Int
    let columnCount: Int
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

/// An edge belongs to a complete span of tracks until another edge ends or begins along that span.
struct ReaderEPUBTableBorders {
    enum Side: String, CaseIterable { case top, right, bottom, left }

    struct Insets {
        var top: CGFloat = 0
        var right: CGFloat = 0
        var bottom: CGFloat = 0
        var left: CGFloat = 0
    }

    private enum Style: String, CaseIterable {
        case none, inset, groove, outset, ridge, dotted, dashed, solid, double, hidden
        var priority: Int { Self.allCases.firstIndex(of: self)! }
    }

    private struct Border: Equatable {
        let width: CGFloat
        let style: Style
        let color: CGColor

        var visibleWidth: CGFloat { style == .hidden ? 0 : width }
    }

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

    private enum Component: String, CaseIterable { case width, style, color }

    private static let shorthandKeys: [String: [String]] = {
        var values: [String: [String]] = [:]
        for component in Component.allCases {
            values["border-\(component.rawValue)"] = Side.allCases.map { key($0, component) }
        }
        for side in Side.allCases {
            values["border-\(side.rawValue)"] = Component.allCases.map { key(side, $0) }
        }
        values["border"] = Side.allCases.flatMap { side in Component.allCases.map { key(side, $0) } }
        return values
    }()

    static let properties = Set(shorthandKeys.keys).union(shorthandKeys.values.joined())

    private static func key(_ side: Side, _ component: Component) -> String {
        "border-\(side.rawValue)-\(component.rawValue)"
    }

    static func isShorthand(_ property: String) -> Bool { shorthandKeys[property] != nil }

    static func expand(_ property: String, value: String) -> [String: String]? {
        guard let keys = shorthandKeys[property] else { return nil }
        if value.lowercased().contains("var(") || ["inherit", "initial", "unset", "revert", "revert-layer"].contains(value.lowercased()) {
            return Dictionary(uniqueKeysWithValues: keys.map { ($0, value) })
        }
        let tokens = ReaderEPUBCSS.words(in: value[...]).map { $0.lowercased() }
        func valid(_ token: String, as component: Component) -> Bool {
            switch component {
            case .width: return !token.hasSuffix("%") && width(token, em: 16) != nil
            case .style: return Style(rawValue: token) != nil
            case .color: return token == "currentcolor" || ReaderEPUBCSSGradient.resolvedColor(token) != nil
            }
        }
        if let component = Component(rawValue: String(property.dropFirst("border-".count))) {
            guard (1...4).contains(tokens.count), tokens.allSatisfy({ valid($0, as: component) }) else { return [:] }
            let values = [tokens[0], tokens.count > 1 ? tokens[1] : tokens[0],
                          tokens.count > 2 ? tokens[2] : tokens[0], tokens.count > 3 ? tokens[3] : tokens[tokens.count > 1 ? 1 : 0]]
            return Dictionary(uniqueKeysWithValues: zip(keys, values))
        }
        var values: [Component: String] = [:]
        for token in tokens {
            guard let component = Component.allCases.first(where: { valid(token, as: $0) }),
                  values[component] == nil else { return [:] }
            values[component] = token
        }
        let sides = keys.count == 3 ? [String(property.dropFirst("border-".count))] : Side.allCases.map(\.rawValue)
        return Dictionary(uniqueKeysWithValues: sides.flatMap { side in
            [("border-\(side)-width", values[.width] ?? "medium"),
             ("border-\(side)-style", values[.style] ?? "none"),
             ("border-\(side)-color", values[.color] ?? "currentcolor")]
        })
    }

    private static func width(_ token: String, em: CGFloat) -> CGFloat? {
        switch token.lowercased() {
        case "thin": return 1
        case "medium": return 3
        case "thick": return 5
        default:
            return ReaderEPUBFixedPage.length(token, em: em).flatMap { $0 >= 0 && !token.hasSuffix("%") ? $0 : nil }
        }
    }

    let collapses: Bool
    let rightToLeft: Bool
    let spacing: CGSize
    private let table: ReaderEPUBTable
    private let outer: [Side: Border]
    private let cellBorders: [[Int]: [Side: Border]]
    private let horizontal: [Int: [Candidate]]
    private let vertical: [Int: [Candidate]]

    init(table: ReaderEPUBTable, children: [[Int]: [ReaderEPUBChapter.Element]], css: ReaderEPUBCSS,
         collapses: Bool, rightToLeft: Bool, spacing: CGSize,
         typography: (ReaderEPUBChapter.Element) -> (em: CGFloat, color: CGColor?)) {
        self.table = table
        self.collapses = collapses
        self.rightToLeft = rightToLeft
        self.spacing = collapses ? .zero : spacing
        let legacy = table.element.attributes["border"].flatMap { value in
            value.isEmpty ? 1 : Self.width(value, em: 16)
        } ?? 0
        func borders(_ element: ReaderEPUBChapter.Element, fallback: CGFloat = 0) -> [Side: Border] {
            let style = css.declarations(for: element)
            guard style["display"] != "none", style["visibility"] != "hidden" else { return [:] }
            var metrics: (em: CGFloat, color: CGColor?)?
            var result: [Side: Border] = [:]
            for side in Side.allCases {
                let authored = style[Self.key(side, .style)].flatMap { Style(rawValue: $0.lowercased()) }
                let lineStyle = authored ?? (fallback > 0 ? .solid : .none)
                guard lineStyle != .none else { continue }
                if metrics == nil { metrics = typography(element) }
                let width = style[Self.key(side, .width)].flatMap { Self.width($0, em: metrics?.em ?? 16) }
                    ?? (authored == nil && fallback > 0 ? fallback : 3)
                guard width > 0 || lineStyle == .hidden else { continue }
                let color = ReaderEPUBCSSGradient.resolvedColor(style[Self.key(side, .color)])
                    ?? metrics?.color ?? CGColor(gray: 0, alpha: 1)
                result[side] = Border(width: width, style: lineStyle, color: color)
            }
            return result
        }
        outer = borders(table.element, fallback: legacy)
        cellBorders = Dictionary(uniqueKeysWithValues: table.cells.map {
            ($0.element.path, borders($0.element, fallback: legacy > 0 ? 1 : 0))
        })
        guard collapses else { horizontal = [:]; vertical = [:]; return }
        var across: [Int: [Candidate]] = [:]
        var down: [Int: [Candidate]] = [:]
        func add(_ sides: [Side: Border], rows: Range<Int>, columns: Range<Int>, origin: Int) {
            for (side, border) in sides {
                let candidate = Candidate(span: side == .top || side == .bottom ? columns : rows, border: border,
                                          origin: origin, row: rows.lowerBound, column: columns.lowerBound)
                switch side {
                case .top: across[rows.lowerBound, default: []].append(candidate)
                case .bottom: across[rows.upperBound, default: []].append(candidate)
                case .left: down[rightToLeft ? columns.upperBound : columns.lowerBound, default: []].append(candidate)
                case .right: down[rightToLeft ? columns.lowerBound : columns.upperBound, default: []].append(candidate)
                }
            }
        }
        let allRows = 0..<table.rowCount
        let allColumns = 0..<table.columnCount
        add(outer, rows: allRows, columns: allColumns, origin: 0)
        var columnIndex = 0
        func addColumn(_ element: ReaderEPUBChapter.Element) {
            let end = columnIndex + min(allColumns.upperBound - columnIndex, max(1, Int(element.attributes["span"] ?? "") ?? 1))
            if end > columnIndex {
                add(borders(element), rows: allRows, columns: columnIndex..<end, origin: element.name == "col" ? 2 : 1)
                columnIndex = end
            }
        }
        for column in children[table.element.path, default: []] where column.name == "col" || column.name == "colgroup" {
            let columns = children[column.path, default: []].filter { $0.name == "col" }
            if columns.isEmpty { addColumn(column); continue }
            let start = columnIndex
            for child in columns { addColumn(child) }
            if start < columnIndex { add(borders(column), rows: allRows, columns: start..<columnIndex, origin: 1) }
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
        horizontal = Dictionary(uniqueKeysWithValues: across.map { ($0, Self.resolve($1, gaps: horizontalGaps[$0] ?? [])) })
        vertical = Dictionary(uniqueKeysWithValues: down.map { ($0, Self.resolve($1, gaps: verticalGaps[$0] ?? [])) })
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
            return Insets(top: half(horizontal[rows.lowerBound], across: columns),
                          right: half(vertical[rightToLeft ? columns.lowerBound : columns.upperBound], across: rows),
                          bottom: half(horizontal[rows.upperBound], across: columns),
                          left: half(vertical[rightToLeft ? columns.upperBound : columns.lowerBound], across: rows))
        }
        return Insets(top: own[.top]?.visibleWidth ?? 0, right: own[.right]?.visibleWidth ?? 0,
                      bottom: own[.bottom]?.visibleWidth ?? 0, left: own[.left]?.visibleWidth ?? 0)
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

    func collapsedPaints(columns: [CGFloat], rows: [CGFloat], origin: CGPoint) -> [Paint] {
        guard collapses else { return [] }
        func x(_ index: Int) -> CGFloat {
            origin.x + (rightToLeft ? columns.last! - columns[index] : columns[index])
        }
        var edges: [(edge: Candidate, line: Int, horizontal: Bool)] = []
        for (line, list) in horizontal { edges += list.map { ($0, line, true) } }
        for (line, list) in vertical { edges += list.map { ($0, line, false) } }
        return edges.sorted {
            if $0.edge.priority != $1.edge.priority { return $0.edge.priority < $1.edge.priority }
            return ($0.horizontal ? 1 : 0, $0.line, $0.edge.span.lowerBound) < ($1.horizontal ? 1 : 0, $1.line, $1.edge.span.lowerBound)
        }.flatMap { edge, line, horizontal in
            let start = edge.span.lowerBound
            let end = edge.span.upperBound
            if horizontal {
                // Only the outside corners need an overhang. Internal ends meet at the track intersection.
                let adjacent = max(0, line - 1)..<min(table.rowCount, line + 1)
                let left = rightToLeft ? end : start
                let right = rightToLeft ? start : end
                let overhangLeft = left == (rightToLeft ? table.columnCount : 0) ? half(vertical[left], across: adjacent) : 0
                let overhangRight = right == (rightToLeft ? 0 : table.columnCount) ? half(vertical[right], across: adjacent) : 0
                let span = (x(left) - overhangLeft)..<(x(right) + overhangRight)
                return Self.paint(edge.border, along: span, at: origin.y + rows[line], horizontal: true)
            }
            return Self.paint(edge.border, along: (origin.y + rows[start])..<(origin.y + rows[end]),
                              at: x(line), horizontal: false)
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
            func shade(_ fraction: CGFloat) -> CGColor {
                guard let values = border.color.converted(to: CGColorSpace(name: CGColorSpace.sRGB)!,
                                                           intent: .defaultIntent, options: nil)?.components else { return border.color }
                func mix(_ value: CGFloat) -> CGFloat { fraction > 0 ? value + (1 - value) * fraction : value * (1 + fraction) }
                return CGColor(srgbRed: mix(values[0]), green: mix(values[1]), blue: mix(values[2]), alpha: border.color.alpha)
            }
            let first = shade(light ? 0.28 : -0.28)
            let last = shade(light ? -0.28 : 0.28)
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
    private let cells: [PlacedCell]
    private let rowEdges: [CGFloat]
    private let captionHeight: CGFloat
    let width: CGFloat
    private let height: CGFloat
    private let tallestLine: CGFloat
    private let padding: CGFloat = 7

    var whole: Fragment { Fragment(cells: cells, width: width, height: height, source: table.element.range) }

    init(table: ReaderEPUBTable, text: NSAttributedString, chapter: ReaderEPUBChapter, css: ReaderEPUBCSS,
         width available: CGFloat, fitColumn: Bool, layoutRange: (Range<Int>) -> Range<Int>) throws {
        self.table = table
        let typesetter = CTTypesetterCreateWithAttributedString(text)
        let string = text.string as NSString
        let reading = chapter.text.string as NSString
        let padding = self.padding
        let x = try Self.columnEdges(for: table, text: text, css: css, available: available, fitColumn: fitColumn,
                                     layoutRange: layoutRange) { _ in 2 * padding }
        width = x.last!
        var captionLines: [ReaderEPUBLayout.Line] = []
        if let caption = table.caption {
            captionLines = try Self.lines(in: layoutRange(caption.range), using: typesetter, string: string,
                                         width: width - 2 * padding, text: text, alignment: 0)
        }
        captionHeight = captionLines.last.map { $0.bounds.maxY + 2 * padding } ?? 0
        var measured: [[ReaderEPUBLayout.Line]] = []
        var tallest: CGFloat = 1
        for cell in table.cells {
            let style = css.declarations(for: cell.element)
            let alignment: CGFloat = switch style["text-align"] {
            case "right": 1
            case "center": 0.5
            case "left", "start": 0
            default: cell.header ? 0.5 : 0
            }
            let available = x[cell.columns.upperBound] - x[cell.column] - 2 * padding
            let lines = try Self.lines(in: layoutRange(cell.element.range), using: typesetter,
                                       string: string, width: available, text: text, alignment: alignment)
            tallest = max(tallest, lines.map { $0.bounds.height }.max() ?? 0)
            measured.append(lines)
        }
        let rowHeights = [CGFloat](repeating: 2 * padding + 5, count: table.rowCount)
        let heights = measured.map { $0.last.map { $0.bounds.maxY + 2 * padding } ?? 0 }
        let y = Self.rowEdges(for: table, startingAt: captionHeight, requested: rowHeights, cellHeights: heights)
        rowEdges = Array(y.dropFirst())
        height = y.last!
        tallestLine = max(tallest, captionLines.map { $0.bounds.height }.max() ?? 0)
        var placements: [PlacedCell] = []
        if let caption = table.caption, captionHeight > 0 {
            placements.append(PlacedCell(source: caption, rect: CGRect(x: 0, y: 0, width: width, height: captionHeight),
                                         lines: captionLines.map { $0.translated(x: padding, y: padding) },
                                         header: false, repeatHeading: false, caption: true, headings: []))
        }
        for (cell, lines) in zip(table.cells, measured) {
            let rect = CGRect(x: x[cell.column], y: y[cell.row], width: x[cell.columns.upperBound] - x[cell.column],
                              height: y[cell.rows.upperBound] - y[cell.row])
            let headings = table.headings(for: cell).filter { !$0.element.range.isEmpty }
                .map { reading.substring(with: NSRange($0.element.range)) }
            placements.append(PlacedCell(source: cell.element, rect: rect,
                                         lines: lines.map { $0.translated(x: rect.minX + padding, y: rect.minY + padding) },
                                         header: cell.header, repeatHeading: false, caption: false, headings: headings))
        }
        cells = placements
    }

    static func columnEdges(for table: ReaderEPUBTable, text: NSAttributedString, css: ReaderEPUBCSS,
                            available: CGFloat, fitColumn: Bool, fixed: Bool = false, authoredWidth: CGFloat? = nil,
                            layoutRange: (Range<Int>) -> Range<Int>,
                            mediaWidth: (ReaderEPUBChapter.Element) -> CGFloat = { _ in 0 },
                            horizontalPadding: (ReaderEPUBTable.Cell) -> CGFloat) throws -> [CGFloat] {
        let string = text.string as NSString
        let minimumTrack: CGFloat = fixed ? 1 : 44
        var minimum = [CGFloat](repeating: minimumTrack, count: table.columnCount)
        var preferred = minimum
        for cell in table.cells {
            try Task.checkCancellation()
            let style = css.declarations(for: cell.element)
            let padding = horizontalPadding(cell)
            let metrics = measure(layoutRange(cell.element.range), text: text, string: string,
                                  minimumTrack: minimumTrack, padding: padding)
            let declared = width(style["width"] ?? cell.element.attributes["width"], available: available) ?? 0
            let minWidth = width(style["min-width"], available: available) ?? 0
            let requested = fixed && style["box-sizing"] != "border-box" && declared > 0 ? declared + padding : declared
            let media = mediaWidth(cell.element) + (fixed ? padding : 0)
            extend(&minimum, in: cell.columns, to: max(metrics.minimum, media, minWidth, fitColumn ? 0 : requested))
            extend(&preferred, in: cell.columns, to: max(metrics.preferred, media, minWidth, requested))
        }
        for index in preferred.indices { preferred[index] = max(minimum[index], preferred[index]) }
        let base = minimum.reduce(0, +)
        let natural = preferred.reduce(0, +)
        let style = css.declarations(for: table.element)
        let requested = authoredWidth ?? width(style["width"] ?? table.element.attributes["width"], available: available)
        let floor = width(style["min-width"], available: available) ?? 0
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
        let headerEnd = table.headerCount > 0 ? rowEdges[table.headerCount - 1] : captionHeight
        let headerHeight = headerEnd - captionHeight
        let repeatable = headerHeight > 0 && headerHeight <= available * 0.4
        let continuationCapacity = available - (repeatable ? headerHeight : 0)
        let lineEnds = cells.flatMap(\.lines).map { $0.bounds.maxY }.sorted()
        var nextLine = 0
        var start: CGFloat = 0
        var fragments: [Fragment] = []
        while start < height {
            try Task.checkCancellation()
            let repeatHeader = start >= headerEnd && repeatable
            let headerSpace = repeatHeader ? headerHeight : 0
            let capacity = max(1, available - headerSpace)
            let reserve = min(tallestLine, max(0, capacity - 1))
            let limit = min(height, start + capacity - reserve)
            let breaks = ([captionHeight] + rowEdges).last { $0 > start && $0 <= limit }
            var end = breaks ?? limit
            // A row that will need several pages can start in the space left on this one.
            if let boundary = breaks, let next = rowEdges.first(where: { $0 > boundary }), next - boundary > continuationCapacity {
                end = limit
            }
            while nextLine < lineEnds.count, lineEnds[nextLine] <= start { nextLine += 1 }
            if nextLine < lineEnds.count, lineEnds[nextLine] > end {
                end = min(height, max(end, min(lineEnds[nextLine], start + capacity)))
            }
            let expanded = strip(start..<end, top: headerSpace, capacity: capacity, repeated: false)
            let headers = repeatHeader ? strip(captionHeight..<headerEnd, top: 0, capacity: headerHeight, repeated: true) : []
            let source = table.element.range
            let bottom = max(headerSpace + end - start, expanded.map { $0.rect.maxY }.max() ?? 0)
            fragments.append(Fragment(cells: headers + expanded, width: width, height: min(available, bottom), source: source))
            start = end
            if fragments.count > 4096 { throw ReaderEPUBError.resourceLimit }
        }
        return fragments
    }

    private func strip(_ band: Range<CGFloat>, top: CGFloat, capacity: CGFloat, repeated: Bool) -> [PlacedCell] {
        cells.prefix(while: { $0.rect.minY < band.upperBound }).compactMap { cell in
            let first = max(band.lowerBound, cell.rect.minY)
            let last = min(band.upperBound, cell.rect.maxY)
            guard first < last else { return nil }
            let owned = cell.lines.filter { $0.bounds.maxY > band.lowerBound && $0.bounds.maxY <= band.upperBound }
            let shift = owned.first.map { max(0, first - $0.bounds.minY) } ?? 0
            let move = top - band.lowerBound
            let lines = owned.map { $0.translated(x: 0, y: move + shift) }
            let bottom = min(top + capacity, max(last + move, lines.last?.bounds.maxY ?? 0))
            let rect = CGRect(x: cell.rect.minX, y: first + move, width: cell.rect.width, height: max(0, bottom - first - move))
            return PlacedCell(source: cell.source, rect: rect, lines: lines, header: cell.header,
                              repeatHeading: repeated, caption: cell.caption, headings: cell.headings)
        }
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
