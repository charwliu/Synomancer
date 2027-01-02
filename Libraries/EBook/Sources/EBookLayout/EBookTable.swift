import enum GraphicsCore.PathElement2D
import struct GraphicsCore.RGBColor
import enum GraphicsCore.LineCap
import struct GraphicsCore.Point2D
import struct GraphicsCore.Size2D
import struct GraphicsCore.Rect2D
/**
 * @file EBookTable.swift
 * @brief 实现 HTML 表格结构解析、书写模式逻辑轴映射、分离与合并边框解析绘制以及表格分页排版。
 */

import PublicationCore
import EBookStyles
import Foundation

extension EBookLayout {
    package enum TableGridPaint {
        case fill(RGBColor, Rect2D)
        case border(RGBColor, [PathElement2D])
    }

    /// Emits grid paint in the same fragment-local order for native drawing and page capture.
    package func tableGridPaints(_ fragment: EBookTableLayout.Fragment, visible: Rect2D,
                                paint: (TableGridPaint) throws -> Void) rethrows {
        let dark = configuration.appearance.theme == .dark
        let bounds = Rect2D(x: 0, y: 0, width: fragment.width, height: fragment.height)
        let header = RGBColor(grayGamma18: dark ? 0.19 : 0.86, alpha: 0.48)
        func edges(_ borders: [EBookBoxBorder.Side: EBookBoxBorder], in rect: Rect2D) throws {
            guard !borders.isEmpty else { return }
            for (path, color) in FlowBoxFragment(rect: rect, background: nil, borders: borders).borderPaints {
                try paint(.border(color, path.elements))
            }
        }
        try paint(.fill(EBookTypography.background(configuration.appearance.theme), bounds))
        for cell in fragment.cells where !cell.caption && cell.rect.intersects(visible) {
            if cell.header { try paint(.fill(header, cell.rect)) }
            try edges(cell.borders, in: cell.rect)
        }
        try edges(fragment.borders, in: bounds)
    }
}

/**
 * @brief 从章节元素树中解析出的逻辑 HTML 表格模型。
 *
 * 负责展开 `rowspan`/`colspan` 单元格占位、识别表头分组及 `<col>`/`<colgroup>` 列声明，
 * 并为数据单元格解析关联的表头列表。
 */
struct EBookTable {
    /**
     * @brief 表格中已完成行列定位的单个逻辑单元格。
     */
    struct Cell {
        /// @brief 对应的原始 `<td>` 或 `<th>` 章节元素。
        let element: EBookChapter.Element
        /// @brief 起始零基行索引。
        let row: Int
        /// @brief 起始零基列索引。
        let column: Int
        /// @brief 跨越的行数（已按所在行组边界裁剪）。
        let rowSpan: Int
        /// @brief 跨越的列数。
        let columnSpan: Int
        /// @brief 所属行组（`thead`/`tbody`/`tfoot` 或隐式行组）的顺序编号。
        let group: Int
        /// @brief 是否作为表头单元格（自身为 `<th>` 或位于 `<thead>` 内）。
        let header: Bool

        /// @brief 单元格覆盖的零基行索引范围。
        var rows: Range<Int> { row..<row + rowSpan }
        /// @brief 单元格覆盖的零基列索引范围。
        var columns: Range<Int> { column..<column + columnSpan }
    }

    /**
     * @brief 表格的 `<col>` 或 `<colgroup>` 列样式声明及其覆盖的列范围。
     */
    struct ColumnDeclaration {
        /// @brief 对应的 `<col>` 或 `<colgroup>` 元素。
        let element: EBookChapter.Element
        /// @brief 该声明覆盖的零基列索引范围。
        let span: Range<Int>
    }

    /// @brief 对应的顶层 `<table>` 章节元素。
    let element: EBookChapter.Element
    /// @brief 可选的直接子元素 `<caption>` 标题元素。
    let caption: EBookChapter.Element?
    /// @brief 按行组顺序展平后的全部 `<tr>` 行元素列表。
    let rows: [EBookChapter.Element]
    /// @brief 表格内所有已定位的逻辑单元格列表。
    let cells: [Cell]
    /// @brief 表格总行数。
    let rowCount: Int
    /// @brief 表格总列数。
    let columnCount: Int
    /// @brief 解析得到的列与列组声明列表。
    let columns: [ColumnDeclaration]
    /// @brief 位于表格顶部、分页时可重复显示的连续表头行数。
    let headerCount: Int
    /// @brief 预筛选出的全部表头单元格缓存，用于快速查询单元格关联表头。
    private let headingCells: [Cell]

    /**
     * @brief 从章节元素树中提取所有非嵌套的顶层有效表格。
     *
     * @param chapter 待提取表格的章节对象。
     * @return 解析成功的 `EBookTable` 数组（跳过位于其他已识别表格内部的子表）。
     */
    static func read(_ chapter: EBookChapter) -> [Self] {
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

    /**
     * @brief 从指定 `<table>` 元素及其子树索引构建逻辑表格模型。
     *
     * @param element 表格根元素。
     * @param children 父路径到直接子元素列表的映射表。
     * @note 当表格为空、行数超过 4096、列数超过 128 或单元格总数超过 8192 时初始化失败并返回 `nil`。
     */
    init?(element: EBookChapter.Element, children: [[Int]: [EBookChapter.Element]]) {
        let direct = children[element.path, default: []]
        self.element = element
        caption = direct.first { $0.name == "caption" }
        var groups: [(rows: [EBookChapter.Element], heading: Bool)] = []
        var implicit: [EBookChapter.Element] = []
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
        func addColumn(_ element: EBookChapter.Element) {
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

    /**
     * @brief 解析与指定数据单元格关联的表头单元格列表（支持 `headers` 属性、`scope` 属性及默认行列归属规则）。
     *
     * @param cell 待查询表头的单元格。
     * @return 关联的表头单元格数组；若目标本身即为表头单元格则返回空数组。
     */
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

/**
 * @brief 书写模式相关的逻辑坐标轴与物理页面坐标系双向映射工具。
 *
 * 约定在网格逻辑坐标系中，列沿行内轴（`x`/`width`）排列，行沿块轴（`y`/`height`）排列。
 */
struct EBookTableAxes {
    /**
     * @brief 盒模型的四条 CSS 逻辑边标识。
     */
    enum Edge {
        /// @brief 行内起始边。
        case inlineStart
        /// @brief 行内结束边。
        case inlineEnd
        /// @brief 块起始边。
        case blockStart
        /// @brief 块结束边。
        case blockEnd
    }

    /// @brief 当前容器的书写模式。
    let mode: EBookWritingMode
    /// @brief 行内方向是否为从右到左（RTL）。
    let rightToLeft: Bool

    /// @brief 当前书写模式是否为直排（非水平书写模式）。
    var vertical: Bool { mode != .horizontal }

    /**
     * @brief 在逻辑尺寸与物理尺寸之间进行转置。
     *
     * 由于转置操作自反，同一方法可用于两个方向的尺寸映射。
     *
     * @param size 待转置的尺寸。
     * @return 直排时交换宽高，横排时原样返回。
     */
    func transpose(_ size: Size2D) -> Size2D {
        vertical ? Size2D(width: size.height, height: size.width) : size
    }

    /**
     * @brief 将逻辑坐标系下的矩形转换为物理页面坐标系下的矩形。
     *
     * @param rect 逻辑坐标系下的局部矩形（`x`/`width` 为行内轴，`y`/`height` 为块轴）。
     * @param logicalSize 所在容器的逻辑总尺寸。
     * @param origin 容器在物理坐标系下的原点位置。
     * @return 对应的物理坐标系矩形。
     */
    func physical(_ rect: Rect2D, in logicalSize: Size2D, at origin: Point2D) -> Rect2D {
        let inline = rightToLeft ? logicalSize.width - rect.maxX : rect.minX
        let block = mode == .verticalRightToLeft ? logicalSize.height - rect.maxY : rect.minY
        return Rect2D(x: origin.x + (vertical ? block : inline), y: origin.y + (vertical ? inline : block),
                      width: vertical ? rect.height : rect.width, height: vertical ? rect.width : rect.height)
    }

    /**
     * @brief 将物理页面坐标系下的矩形逆映射回逻辑坐标系。
     *
     * @param rect 物理坐标系下的矩形。
     * @param logicalSize 所在容器的逻辑总尺寸。
     * @param origin 容器在物理坐标系下的原点位置。
     * @return 对应的逻辑坐标系矩形。
     */
    func logical(_ rect: Rect2D, in logicalSize: Size2D, at origin: Point2D) -> Rect2D {
        let x = rect.minX - origin.x
        let y = rect.minY - origin.y
        let size = transpose(rect.size)
        let inline = vertical ? y : x
        let block = vertical ? x : y
        return Rect2D(x: rightToLeft ? logicalSize.width - inline - size.width : inline,
                      y: mode == .verticalRightToLeft ? logicalSize.height - block - size.height : block,
                      width: size.width, height: size.height)
    }

    /**
     * @brief 将物理边方向转换为当前书写模式与文本方向对应的逻辑边。
     *
     * @param side 物理边（上、右、下、左）。
     * @return 对应的逻辑边枚举值。
     */
    func logical(_ side: EBookBoxBorder.Side) -> Edge {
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

    /**
     * @brief 根据逻辑边取值回调构造物理四边内边距/边框厚度对象。
     *
     * @param value 按逻辑边返回对应厚度的闭包。
     * @return 物理坐标系下的 `EBookBoxInsets`。
     */
    func physicalInsets(_ value: (Edge) -> Double) -> EBookBoxInsets {
        EBookBoxInsets(top: value(logical(.top)), right: value(logical(.right)),
                            bottom: value(logical(.bottom)), left: value(logical(.left)))
    }

    /**
     * @brief 提取物理边距中对应于行内起始边的厚度。
     *
     * @param insets 物理四边边距对象。
     * @return 行内起始边厚度。
     */
    func inlineStart(_ insets: EBookBoxInsets) -> Double {
        vertical ? (rightToLeft ? insets.bottom : insets.top) : (rightToLeft ? insets.right : insets.left)
    }

    /**
     * @brief 提取物理边距中对应于块起始边的厚度。
     *
     * @param insets 物理四边边距对象。
     * @return 块起始边厚度。
     */
    func blockStart(_ insets: EBookBoxInsets) -> Double {
        switch mode {
        case .horizontal: return insets.top
        case .verticalLeftToRight: return insets.left
        case .verticalRightToLeft: return insets.right
        }
    }

    /**
     * @brief 计算物理边距在逻辑行内轴与块轴上的总占位尺寸。
     *
     * @param insets 物理四边边距对象。
     * @return `width` 为行内总占位、`height` 为块总占位的 `Size2D`。
     */
    func dimensions(_ insets: EBookBoxInsets) -> Size2D {
        transpose(Size2D(width: insets.left + insets.right, height: insets.top + insets.bottom))
    }
}

/**
 * @brief CSS 表格边框解析与绘制路径生成器（支持分离边框与合并边框两种模型）。
 *
 * 在合并边框（`border-collapse: collapse`）模式下，每条有效边框覆盖一段连续的网格轨道，
 * 直到遇到优先级变更或单元格合并造成的缺口为止。
 */
struct EBookTableBorders {
    /// @brief 盒边框物理边类型别名。
    private typealias Side = EBookBoxBorder.Side
    /// @brief 盒边框样式类型别名。
    private typealias Border = EBookBoxBorder
    /// @brief 盒四边厚度类型别名。
    typealias Insets = EBookBoxInsets

    /**
     * @brief 参与合并边框冲突仲裁的候选边段。
     */
    private struct Candidate {
        /// @brief 边段沿对应网格线覆盖的轨道索引范围。
        var span: Range<Int>
        /// @brief 边框样式、宽度与颜色。
        let border: Border
        /// @brief 边框来源层级（0=table，1=colgroup，2=col，3=行组，4=tr，5=单元格），值越大优先级越高。
        let origin: Int
        /// @brief 贡献该候选边框的起始行索引（用于同级冲突打破平局）。
        let row: Int
        /// @brief 贡献该候选边框的起始列索引（用于同级冲突打破平局）。
        let column: Int

        /// @brief 按 CSS 合并边框冲突解决规范构造的可比较优先级元组。
        var priority: (Int, Double, Int, Int, Int, Int) {
            (border.style == .hidden ? 1 : 0, border.width, border.style.priority, origin, -row, -column)
        }
    }

    /// @brief 是否采用合并边框模型（`border-collapse: collapse`）。
    let collapses: Bool
    /// @brief 表格使用的逻辑与物理坐标轴映射器。
    let axes: EBookTableAxes
    /// @brief 逻辑行内与块方向的单元格间距（原始 CSS `border-spacing` 为物理顺序，此处已转置；合并模式下为零）。
    let spacing: Size2D
    /// @brief 关联的逻辑表格模型。
    private let table: EBookTable
    /// @brief 表格根元素自身的外边框映射。
    private let outer: [Side: Border]
    /// @brief 各单元格路径到其自身边框映射的缓存表。
    private let cellBorders: [[Int]: [Side: Border]]
    /// @brief 合并模式下各水平逻辑行边界线（索引 `0...rowCount`）经冲突裁决后的边段列表。
    private let blockEdges: [Int: [Candidate]]
    /// @brief 合并模式下各垂直逻辑列边界线（索引 `0...columnCount`）经冲突裁决后的边段列表。
    private let inlineEdges: [Int: [Candidate]]

    /**
     * @brief 解析表格各层级元素（表格、列组、列、行组、行、单元格）的边框声明并完成冲突裁决。
     *
     * @param table 逻辑表格模型。
     * @param children 章节父路径到直接子元素的映射表。
     * @param css 章节样式表查询器。
     * @param collapses 是否启用合并边框模式。
     * @param axes 表格的逻辑坐标轴映射器。
     * @param spacing 物理顺序下的 `border-spacing` 间距。
     * @param typography 查询元素当前字号 `em` 与继承文本色的回调。
     */
    init(table: EBookTable, children: [[Int]: [EBookChapter.Element]], css: EBookCSS,
         collapses: Bool, axes: EBookTableAxes, spacing: Size2D,
         typography: (EBookChapter.Element) -> (em: Double, color: RGBColor?)) {
        self.table = table
        self.collapses = collapses
        self.axes = axes
        self.spacing = collapses ? .zero : axes.transpose(spacing)
        let legacy = table.element.attributes["border"].flatMap { value in
            value.isEmpty ? 1 : Border.width(value, em: 16)
        } ?? 0
        func borders(_ element: EBookChapter.Element, fallback: Double = 0) -> [Side: Border] {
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

    /**
     * @brief 使用扫描线对单条网格边界线上的候选边框执行优先级冲突裁决，并扣除跨行/跨列单元格形成的缺口。
     *
     * @param edges 该网格边界线上的全部候选边框段。
     * @param gaps 被合并单元格穿透、不可绘制边框的轨道区间列表。
     * @return 按轨道顺序排列且相邻同样式已合并的胜出边框段数组。
     */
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

    /// @brief 表格外框在物理四边上占据的边框厚度（合并模式下为最外圈胜出边框的一半）。
    var tableInsets: Insets { insets(rows: 0..<table.rowCount, columns: 0..<table.columnCount, own: outer) }

    /**
     * @brief 返回指定单元格在物理四边上占据的边框厚度。
     *
     * @param cell 目标逻辑单元格。
     * @return 单元格四边边框占位（合并模式下取相邻胜出边框宽度之半）。
     */
    func insets(for cell: EBookTable.Cell) -> Insets {
        insets(rows: cell.rows, columns: cell.columns, own: cellBorders[cell.element.path] ?? [:])
    }

    /**
     * @brief 通过二分查找计算指定边段列表中与目标轨道区间重叠的最大边框半宽。
     *
     * @param edges 按轨道区间排序且互不重叠的胜出边框段列表。
     * @param span 查询的轨道索引区间。
     * @return 重叠区间内最大边框宽度的二分之一；无可见边框时返回 `0`。
     */
    private func half(_ edges: [Candidate]?, across span: Range<Int>) -> Double {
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

    /**
     * @brief 计算给定行列区间对应的物理四边边框厚度。
     *
     * @param rows 覆盖的行索引区间。
     * @param columns 覆盖的列索引区间。
     * @param own 分离模式下元素自身声明的边框映射。
     * @return 物理四边边框厚度。
     */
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

    /// @brief 单条边框描边绘制指令（已转换为填充轮廓的 `BookPath` 与对应填充颜色）。
    typealias Paint = (path: BookPath, color: RGBColor)

    /**
     * @brief 生成分离边框模式下表格外框或单个单元格的边框绘制指令列表。
     *
     * @param rect 物理坐标系下表格外框或单元格边界矩形。
     * @param cell 目标单元格；为 `nil` 时绘制表格根元素的外边框。
     * @return 绘制指令数组；若当前为合并边框模式则返回空数组。
     */
    func separatePaints(in rect: Rect2D, cell: EBookTable.Cell? = nil) -> [Paint] {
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

    /**
     * @brief 按优先级从低到高生成合并边框模式下整张表格的全部边框绘制指令。
     *
     * @param columns 逻辑行内轴上各列边界坐标数组（长度为 `columnCount + 1`）。
     * @param rows 逻辑块轴上各行边界坐标数组（长度为 `rowCount + 1`）。
     * @param logicalSize 表格在逻辑坐标系下的总尺寸。
     * @param origin 表格在物理坐标系下的绘制原点。
     * @return 按绘制层次排序的边框绘制指令数组；非合并模式时返回空数组。
     */
    func collapsedPaints(columns: [Double], rows: [Double], logicalSize: Size2D, origin: Point2D) -> [Paint] {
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
            let local: Rect2D
            if alongInline {
                // Only the outside corners need an overhang. Internal ends meet at the track intersection.
                let adjacent = max(0, line - 1)..<min(table.rowCount, line + 1)
                let first = columns[start] - (start == 0 ? half(inlineEdges[start], across: adjacent) : 0)
                let last = columns[end] + (end == table.columnCount ? half(inlineEdges[end], across: adjacent) : 0)
                local = Rect2D(x: first, y: rows[line], width: last - first, height: 0)
            } else {
                local = Rect2D(x: columns[line], y: rows[start], width: 0, height: rows[end] - rows[start])
            }
            let segment = axes.physical(local, in: logicalSize, at: origin)
            let horizontal = alongInline != axes.vertical
            return Self.paint(edge.border, along: horizontal ? segment.minX..<segment.maxX : segment.minY..<segment.maxY,
                              at: horizontal ? segment.minY : segment.minX, horizontal: horizontal)
        }
    }

    /**
     * @brief 将单条边框样式渲染为一个或多个描边轮廓路径（支持实线、虚线、点线、双线及 3D 浮雕样式）。
     *
     * @param border 边框样式、宽度与基准颜色。
     * @param span 线段沿主方向的起止坐标区间。
     * @param position 线段在垂直方向上的中心线坐标。
     * @param horizontal 为 `true` 表示物理水平线段，为 `false` 表示物理垂直线段。
     * @return 生成的绘制指令数组。
     */
    private static func paint(_ border: Border, along span: Range<Double>, at position: Double,
                              horizontal: Bool) -> [Paint] {
        guard !span.isEmpty, border.color.alpha > 0 else { return [] }
        let width = border.width
        func stroke(_ thickness: Double, offset: Double = 0, cap: LineCap = .butt, dashes: [Double] = []) -> BookPath {
            let line = BookPath()
            let cross = position + offset
            line.move(to: horizontal ? Point2D(x: span.lowerBound, y: cross) : Point2D(x: cross, y: span.lowerBound))
            line.addLine(to: horizontal ? Point2D(x: span.upperBound, y: cross) : Point2D(x: cross, y: span.upperBound))
            let dashed = dashes.isEmpty ? line : line.copy(dashingWithPhase: 0, lengths: dashes)
            return dashed.copy(strokingWithWidth: thickness, lineCap: cap, lineJoin: .miter, miterLimit: 2)
        }
        switch border.style {
        case .none, .hidden: return []
        case .solid: return [(stroke(width), border.color)]
        case .dashed, .dotted:
            let dotted = border.style == .dotted
            let dashes: [Double] = dotted ? [width * 0.01, 2 * width] : [3 * width, 2 * width]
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

/**
 * @brief 表格独立排版与分页切片引擎。
 *
 * 表格会在自身的局部坐标系中一次性完成全部单元格排版，随后按页面高度切分为若干分页片段（`Fragment`），
 * 确保每个片段都完整持有所属源文本行，并按需在续页重复表头。
 */
public struct EBookTableLayout {
    /**
     * @brief 表格片段中已完成定位与文本行排版的单个单元格（或标题框）。
     */
    public struct PlacedCell {
        fileprivate let borders: [EBookBoxBorder.Side: EBookBoxBorder]
        /// @brief 对应的章节源元素（`<td>`、`<th>` 或 `<caption>`）。
        public let source: EBookChapter.Element
        /// @brief 单元格在所属表格片段局部物理坐标系下的矩形框。
        public let rect: Rect2D
        /// @brief 单元格内已完成位置偏移的排版文本行列表。
        public let lines: [EBookLayout.Line]
        /// @brief 是否为表头单元格。
        public let header: Bool
        /// @brief 是否为跨页续表时自动重复生成的表头副本（不计入正文阅读顺序）。
        public let repeatHeading: Bool
        /// @brief 是否为表格标题（`<caption>`）。
        public let caption: Bool
        /// @brief 与该单元格关联的表头纯文本列表，供辅助功能或语义读取使用。
        public let headings: [String]
    }

    /**
     * @brief 表格分页切分后落在单个页面上的可见切片。
     */
    public struct Fragment {
        fileprivate let borders: [EBookBoxBorder.Side: EBookBoxBorder]
        /// @brief 该分页片段包含的全部单元格（含可选的重复表头单元格）。
        public let cells: [PlacedCell]
        /// @brief 片段在物理坐标系下的总宽度。
        public let width: Double
        /// @brief 片段在物理坐标系下的总高度。
        public let height: Double
        /// @brief 对应整个 `<table>` 元素在章节文本中的 UTF-16 字符范围。
        public let source: Range<Int>

        /// @brief 片段内所有非重复表头单元格的文本行排版范围，按起始偏移升序排列。
        public var readingRanges: [Range<Int>] {
            cells.filter { !$0.repeatHeading }.flatMap { $0.lines.map(\.layoutRange) }.sorted { $0.lowerBound < $1.lowerBound }
        }
    }

    /**
     * @brief 单元格文本的固有宽度测算结果。
     */
    private struct CellMeasure {
        /// @brief 不拆分单个长词时的最小合理宽度（含内边距）。
        let minimum: Double
        /// @brief 按自然换行计算的首选宽度（含内边距）。
        let preferred: Double
    }

    /// @brief 源逻辑表格模型。
    private let table: EBookTable
    /// @brief 表格使用的逻辑与物理坐标轴映射器。
    private let axes: EBookTableAxes
    /// @brief 未切片前整张表格的所有已定位单元格列表。
    private let cells: [PlacedCell]
    private let borders: [EBookBoxBorder.Side: EBookBoxBorder]
    /// @brief 各逻辑行底边在块轴上的累计坐标数组（长度等于 `table.rowCount`）。
    private let rowEdges: [Double]
    /// @brief 表格标题在块轴方向占用的总高度（无标题或为空时为 `0`）。
    private let captionBlock: Double
    /// @brief 整张表格在逻辑坐标系下的总尺寸（`width` 为行内跨度，`height` 为块轴总长）。
    private let logicalSize: Size2D
    /// @brief 表格中单个文本行在块轴上的最大厚度，用于分页时预留安全切分余量。
    private let tallestLine: Double
    /// @brief 流式排版表格单元格的默认四边内边距。
    private let padding: Double = 7

    /// @brief 将整张未切分表格包装为单个完整 `Fragment`。
    var whole: Fragment { fragment(cells, block: logicalSize.height) }

    /**
     * @brief 对指定逻辑表格执行列宽分配、单元格文本排版、行高计算与坐标定位。
     *
     * @param table 逻辑表格模型。
     * @param text 章节排版用属性字符串。
     * @param chapter 所属章节对象（用于读取表头原始文本）。
     * @param css 章节样式表。
     * @param available 行内方向可用宽度（直排时为可用列高）。
     * @param fitColumn 是否强制限制表格行内总宽不超过可用栏宽。
     * @param axes 逻辑坐标轴映射器，默认水平从左到右。
     * @param layoutRange 将章节源 UTF-16 范围映射到当前排版文本范围的回调。
     * @throws 当排版任务被取消或底层文本排版出错时抛出异常。
     */
    init(table: EBookTable, text: NSAttributedString, chapter: EBookChapter, css: EBookCSS,
         width available: Double, fitColumn: Bool,
         axes: EBookTableAxes = .init(mode: .horizontal, rightToLeft: false),
         hb: EBookHBText? = nil, layoutRange: (Range<Int>) -> Range<Int>) throws {
        self.table = table
        self.axes = axes
        let legacy = table.element.attributes["border"].flatMap { $0.isEmpty ? 1 : EBookBoxBorder.width($0, em: 16) } ?? 0
        func fontSize(_ element: EBookChapter.Element) -> Double {
            element.range.first.flatMap { offset -> Double? in
                let index = layoutRange(offset..<(offset + 1)).lowerBound
                guard index < text.length else { return nil }
                return (text.attribute(.ebookHBFont, at: index, effectiveRange: nil) as? EBookHBFont)?.size
            } ?? 16
        }
        func resolve(_ element: EBookChapter.Element, fallback: Double) -> [EBookBoxBorder.Side: EBookBoxBorder] {
            let declarations = css.declarations(for: element)
            return EBookBoxBorder.resolve(declarations, fallback: fallback) {
                (fontSize(element), EBookCSSColor.resolve(declarations["color"]))
            }
        }
        borders = resolve(table.element, fallback: legacy)
        let reading = chapter.text.string as NSString
        // Resolve physical sides once. Track sizing and placement must use the same insets.
        let padding = self.padding
        let defaults = EBookBoxInsets(top: padding, right: padding, bottom: padding, left: padding)
        var insets: [[Int]: EBookBoxInsets] = [:]
        for cell in table.cells {
            let style = css.declarations(for: cell.element)
            guard style.keys.contains(where: { $0.hasPrefix("padding-") }) else { continue }
            let em = fontSize(cell.element)
            func side(_ name: String) -> Double {
                guard let value = style["padding-" + name] else { return padding }
                if value == "initial" || value == "unset" { return 0 }
                guard let length = EBookCSSMeasurement(value, nonnegative: true) else { return padding }
                let amount = length.resolve(relative: available, em: em, rem: 18)
                return amount.isFinite ? min(available, max(0, amount)) : padding
            }
            insets[cell.element.path] = EBookBoxInsets(top: side("top"), right: side("right"),
                                                      bottom: side("bottom"), left: side("left"))
        }
        func paddingSize(_ cell: EBookTable.Cell) -> Size2D {
            let edges = insets[cell.element.path] ?? defaults
            return axes.transpose(Size2D(width: edges.left + edges.right, height: edges.top + edges.bottom))
        }
        let x = try Self.columnEdges(for: table, text: text, css: css, available: available, fitColumn: fitColumn,
                                     vertical: axes.vertical, hb: hb, layoutRange: layoutRange) { paddingSize($0).width }
        let inline = x.last!
        func lines(_ element: EBookChapter.Element, extent: Double, alignment: Double) throws
            -> (lines: [EBookLayout.Line], block: Double) {
            let range = layoutRange(element.range)
            if let hb {
                return try EBookLayout.hbCell(hb, range: range, extent: max(1, extent),
                                             mode: axes.mode, alignment: alignment)
            }
            throw PublicationReadError.resourceLimit
        }
        let caption = try table.caption.map { try lines($0, extent: inline - 2 * padding, alignment: 0) }
        captionBlock = caption.map { $0.block > 0 ? $0.block + 2 * padding : 0 } ?? 0
        var measured: [(lines: [EBookLayout.Line], block: Double)] = []
        var tallest: Double = 1
        for cell in table.cells {
            let style = css.declarations(for: cell.element)
            let alignment: Double = switch style["text-align"] {
            case "right": 1
            case "center": 0.5
            case "left", "start": 0
            default: cell.header ? 0.5 : 0
            }
            let extent = x[cell.columns.upperBound] - x[cell.column]
            let content = try lines(cell.element, extent: extent - paddingSize(cell).width, alignment: alignment)
            tallest = max(tallest, content.lines.map { axes.vertical ? $0.bounds.width : $0.bounds.height }.max() ?? 0)
            measured.append(content)
        }
        let rowHeights = [Double](repeating: 5, count: table.rowCount)
        let heights = zip(table.cells, measured).map { cell, content in
            max(5, content.block) + paddingSize(cell).height
        }
        let y = Self.rowEdges(for: table, startingAt: captionBlock, requested: rowHeights, cellHeights: heights)
        rowEdges = Array(y.dropFirst())
        logicalSize = Size2D(width: inline, height: y.last!)
        tallestLine = max(tallest, caption?.lines.map { axes.vertical ? $0.bounds.width : $0.bounds.height }.max() ?? 0)

        func position(_ content: (lines: [EBookLayout.Line], block: Double), in rect: Rect2D,
                      edges: EBookBoxInsets) -> [EBookLayout.Line] {
            let x = axes.mode == .verticalRightToLeft ? rect.maxX - edges.right - content.block : rect.minX + edges.left
            return content.lines.map { $0.translated(x: x, y: rect.minY + edges.top) }
        }
        var placements: [PlacedCell] = []
        if let source = table.caption, let caption, captionBlock > 0 {
            let rect = axes.physical(Rect2D(x: 0, y: 0, width: inline, height: captionBlock), in: logicalSize, at: .zero)
            placements.append(PlacedCell(borders: [:], source: source, rect: rect, lines: position(caption, in: rect, edges: defaults),
                                         header: false, repeatHeading: false, caption: true, headings: []))
        }
        for (cell, content) in zip(table.cells, measured) {
            let rect = axes.physical(Rect2D(x: x[cell.column], y: y[cell.row],
                width: x[cell.columns.upperBound] - x[cell.column], height: y[cell.rows.upperBound] - y[cell.row]),
                in: logicalSize, at: .zero)
            let headings = table.headings(for: cell).filter { !$0.element.range.isEmpty }
                .map { reading.substring(with: NSRange($0.element.range)) }
            placements.append(PlacedCell(borders: resolve(cell.element, fallback: legacy > 0 ? 1 : 0),
                                         source: cell.element, rect: rect,
                                         lines: position(content, in: rect, edges: insets[cell.element.path] ?? defaults),
                                         header: cell.header, repeatHeading: false, caption: false, headings: headings))
        }
        cells = placements
    }

    /**
     * @brief 按当前书写模式转置逻辑尺寸，并组装表格分页片段。
     *
     * @param cells 片段内的已定位单元格数组。
     * @param block 片段在块轴上的跨度。
     * @return 对应的 `Fragment` 实例。
     */
    private func fragment(_ cells: [PlacedCell], block: Double) -> Fragment {
        let size = axes.transpose(Size2D(width: logicalSize.width, height: block))
        return Fragment(borders: borders, cells: cells, width: size.width, height: size.height, source: table.element.range)
    }

    /**
     * @brief 计算表格各列的累计边界坐标（长度为 `table.columnCount + 1`，首项为 `0`）。
     *
     * 综合考量列声明宽度、单元格最小词宽与自然内容宽度、嵌入媒体宽度、跨列合并间距以及表格声明宽度。
     *
     * @param table 逻辑表格模型。
     * @param text 章节属性字符串。
     * @param css 章节样式表。
     * @param available 行内方向可用参考宽度。
     * @param fitColumn 是否限制表格总宽尽量适应可用栏宽。
     * @param fixed 是否用于固定版式表格（使用更小的最小轨宽并计入 `box-sizing`）。
     * @param vertical 是否为直排表格（切换查询 `height` 与 `min-height` 属性）。
     * @param authoredWidth 外部已解析的显式表格行内宽度，默认为 `nil`。
     * @param inlineSpacing 相邻列之间的行内边框间距，默认为 `0`。
     * @param layoutRange 源范围到排版范围的映射回调。
     * @param mediaWidth 返回单元格内嵌入图像或媒体所需宽度的回调。
     * @param horizontalPadding 返回单个单元格行内方向内边距与边框总占位的回调。
     * @return 长度为 `columnCount + 1` 的列边界累计坐标数组。
     * @throws 当任务被取消时抛出 `CancellationError`。
     */
    static func columnEdges(for table: EBookTable, text: NSAttributedString, css: EBookCSS,
                            available: Double, fitColumn: Bool, fixed: Bool = false, vertical: Bool = false,
                            authoredWidth: Double? = nil, inlineSpacing: Double = 0, hb: EBookHBText? = nil,
                            layoutRange: (Range<Int>) -> Range<Int>,
                            mediaWidth: (EBookChapter.Element) -> Double = { _ in 0 },
                            horizontalPadding: (EBookTable.Cell) -> Double) throws -> [Double] {
        let string = text.string as NSString
        let minimumTrack: Double = fixed ? 1 : 44
        let dimension = vertical ? "height" : "width"
        let minDimension = vertical ? "min-height" : "min-width"
        var minimum = [Double](repeating: minimumTrack, count: table.columnCount)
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
            let metrics = try measure(range, text: text, string: string, hb: hb,
                                  minimumTrack: minimumTrack, padding: padding)
            let minimumGlyph: Double
            if vertical, !range.isEmpty,
               let font = EBookFont.read(text, at: range.lowerBound) {
                minimumGlyph = ceil(font.size) + padding
            } else { minimumGlyph = 0 }
            let declared = width(style[dimension] ?? style["inline-size"] ?? cell.element.attributes[dimension], available: available) ?? 0
            let minWidth = width(style[minDimension] ?? style["min-inline-size"], available: available) ?? 0
            let requested = fixed && style["box-sizing"] != "border-box" && declared > 0 ? declared + padding : declared
            let media = mediaWidth(cell.element) + (fixed ? padding : 0)
            let spannedGaps = Double(cell.columnSpan - 1) * inlineSpacing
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
                + max(0, room - desire) / Double(minimum.count)
        }
        return widths.reduce(into: [Double(0)]) { $0.append($0.last! + $1) }
    }

    /**
     * @brief 根据基础行高与各单元格测量高度计算逻辑行的累计边界坐标。
     *
     * 先满足单行单元格（`rowSpan == 1`）高度，再将跨行单元格超出的高度均摊到所跨各行。
     *
     * @param table 逻辑表格模型。
     * @param top 首行起始的块轴偏移（通常为标题高度）。
     * @param requested 各行的初始最小高度数组。
     * @param cellHeights 与 `table.cells` 一一对应的单元格测量高度数组。
     * @return 长度为 `rowCount + 1` 的行边界累计坐标数组。
     */
    static func rowEdges(for table: EBookTable, startingAt top: Double, requested: [Double],
                         cellHeights: [Double]) -> [Double] {
        var heights = requested
        for (cell, height) in zip(table.cells, cellHeights) where cell.rowSpan == 1 {
            heights[cell.row] = max(heights[cell.row], height)
        }
        for (cell, height) in zip(table.cells, cellHeights) where cell.rowSpan > 1 {
            extend(&heights, in: cell.rows, to: height)
        }
        return heights.reduce(into: [top]) { $0.append($0.last! + $1) }
    }

    /**
     * @brief 按指定的单页块轴可用高度将整张表格切分为多个分页片段。
     *
     * 优先在完整行边界处断开；若单行超高跨越多页则在完整文本行边界切分，
     * 且在表头高度不超过页高 40% 时自动为续页重复表头。
     *
     * @param available 每页块轴方向的最大可用尺寸。
     * @return 按阅读顺序排列的 `Fragment` 数组。
     * @throws 当任务被取消或分页片段数超过 4096 上限时抛出错误。
     */
    func fragments(height available: Double) throws -> [Fragment] {
        let headerEnd = table.headerCount > 0 ? rowEdges[table.headerCount - 1] : captionBlock
        let headerExtent = headerEnd - captionBlock
        let repeatable = headerExtent > 0 && headerExtent <= available * 0.4
        let continuationCapacity = available - (repeatable ? headerExtent : 0)
        let lineEnds = cells.flatMap(\.lines).map { blockBounds(of: $0.bounds).upperBound }.sorted()
        let tableEnd = logicalSize.height
        var nextLine = 0
        var start: Double = 0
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
            if fragments.count > 4096 { throw PublicationReadError.resourceLimit }
        }
        return fragments
    }

    /**
     * @brief 表格分页切片过程中单个单元格的中间块轴裁剪描述。
     */
    private struct CellSlice {
        /// @brief 对应的原始已定位单元格。
        let cell: PlacedCell
        /// @brief 单元格在当前片段内经平移与裁剪后的块轴区间。
        let block: Range<Double>
        /// @brief 归属于当前片段的完整文本行列表。
        let lines: [EBookLayout.Line]
        /// @brief 文本行沿块轴的累计平移量。
        let move: Double
        /// @brief 该切片是否为续页自动重复的表头单元格。
        let repeated: Bool
    }

    /**
     * @brief 将物理局部矩形转换为块轴阅读推进方向上的起止区间。
     *
     * @param rect 整张表格物理局部坐标系下的矩形。
     * @return 块轴方向上的坐标区间。
     */
    private func blockBounds(of rect: Rect2D) -> Range<Double> {
        switch axes.mode {
        case .horizontal: return rect.minY..<rect.maxY
        case .verticalLeftToRight: return rect.minX..<rect.maxX
        case .verticalRightToLeft: return (logicalSize.height - rect.maxX)..<(logicalSize.height - rect.minX)
        }
    }

    /**
     * @brief 从整张表格中提取落入指定块轴带状区间的单元格切片，并归属其中的完整文本行。
     *
     * @param band 块轴上的源切片起止范围。
     * @param top 切片放置到目标片段时的块轴起始偏移（正文切片紧接在重复表头之后）。
     * @param capacity 该带状区在目标片段中允许占用的最大块轴容量。
     * @param repeated 是否标记为重复表头切片。
     * @return 提取得到的中间 `CellSlice` 数组。
     */
    private func strip(_ band: Range<Double>, top: Double, capacity: Double, repeated: Bool) -> [CellSlice] {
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

    /**
     * @brief 将中间块轴切片具象化为目标片段物理坐标系下的 `PlacedCell`。
     *
     * @param slice 中间单元格切片描述。
     * @param extent 目标片段最终确定的块轴总跨度（用于 `vertical-rl` 镜像计算）。
     * @return 完成坐标变换后的 `PlacedCell`。
     */
    private func materialize(_ slice: CellSlice, extent: Double) -> PlacedCell {
        let cell = slice.cell
        let rect: Rect2D
        let move: Point2D
        switch axes.mode {
        case .horizontal:
            rect = Rect2D(x: cell.rect.minX, y: slice.block.lowerBound, width: cell.rect.width, height: slice.block.upperBound - slice.block.lowerBound)
            move = Point2D(x: 0, y: slice.move)
        case .verticalLeftToRight:
            rect = Rect2D(x: slice.block.lowerBound, y: cell.rect.minY, width: slice.block.upperBound - slice.block.lowerBound, height: cell.rect.height)
            move = Point2D(x: slice.move, y: 0)
        case .verticalRightToLeft:
            rect = Rect2D(x: extent - slice.block.upperBound, y: cell.rect.minY,
                          width: slice.block.upperBound - slice.block.lowerBound, height: cell.rect.height)
            move = Point2D(x: extent - logicalSize.height - slice.move, y: 0)
        }
        return PlacedCell(borders: cell.borders, source: cell.source, rect: rect, lines: slice.lines.map { $0.translated(x: move.x, y: move.y) },
                          header: cell.header, repeatHeading: slice.repeated, caption: cell.caption, headings: cell.headings)
    }

    /**
     * @brief 解析表格或单元格上声明的像素值、无单位数值或百分比宽度（上限裁剪为 4096）。
     *
     * @param value CSS 或 HTML 宽度属性值。
     * @param available 百分比换算所依据的可用基准宽度。
     * @return 解析得到的正有限宽度；无效或非正数时返回 `nil`。
     */
    private static func width(_ value: String?, available: Double) -> Double? {
        guard let value = value?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() else { return nil }
        let number = value.hasSuffix("%") ? Double(value.dropLast()).map { $0 * available / 100 }
            : Double(value.hasSuffix("px") ? String(value.dropLast(2)) : value)
        guard let number, number.isFinite, number > 0 else { return nil }
        return min(4096, number)
    }

    /**
     * @brief 若指定轨道区间当前尺寸之和小于目标跨度，将差额均匀分配到区间内每条轨道上。
     *
     * @param values 待原地更新的轨道尺寸数组。
     * @param range 跨列或跨行覆盖的轨道索引区间。
     * @param extent 目标总跨度。
     */
    private static func extend(_ values: inout [Double], in range: Range<Int>, to extent: Double) {
        let extra = max(0, extent - values[range].reduce(0, +)) / Double(range.count)
        for index in range { values[index] += extra }
    }

    /**
     * @brief 采样测算单个单元格文本的最小宽度与首选自然宽度。
     *
     * @param range 单元格文本在属性字符串中的 UTF-16 范围。
     * @param text 章节属性字符串。
     * @param string `text.string` 的 `NSString` 视图。
     * @param minimumTrack 列宽下限值。
     * @param padding 单元格行内方向的内边距与边框占位之和。
     * @return 包含最小宽度与首选宽度的 `CellMeasure`。
     */
    private static func measure(_ range: Range<Int>, text: NSAttributedString, string: NSString,
                                hb: EBookHBText?, minimumTrack: Double, padding: Double) throws -> CellMeasure {
        guard !range.isEmpty else { return CellMeasure(minimum: minimumTrack, preferred: minimumTrack) }
        let value = string.substring(with: NSRange(range))
        let sample = String(value.prefix(512))
        func measure(_ part: Substring) throws -> Double {
            if let hb {
                let start = range.lowerBound + part.startIndex.utf16Offset(in: sample)
                return try hb.measure(start..<(start + part.utf16.count), extent: 1_000_000).width
            }
            throw PublicationReadError.resourceLimit
        }
        let tokens = sample.split(whereSeparator: { character in
            character.isWhitespace || character.unicodeScalars.contains { (0x2e80...0x9fff).contains($0.value) }
        })
        let widest = try tokens.map { try measure($0.prefix(48)) }.max() ?? 0
        let natural = try sample.split(separator: "\n").map { try measure($0) }.max() ?? 0
        // A shaped attachment cannot wrap, so the text sampling limits must not shrink its column.
        var widestAttachment: Double = 0
        text.enumerateAttribute(.ebookAttachmentMetrics, in: NSRange(range)) { value, _, _ in
            if let attachment = value as? AttachmentMetrics {
                widestAttachment = max(widestAttachment, attachment.advance)
            }
        }
        let attachmentWidth = widestAttachment > 0 ? ceil(widestAttachment + padding) : 0
        let minimum = max(minimumTrack, min(220, widest + padding), attachmentWidth)
        return CellMeasure(minimum: minimum, preferred: max(minimum, min(260, natural + padding)))
    }

}
