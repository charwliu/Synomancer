import EBookStyles
#if os(macOS) || os(iOS)
import Foundation
import CoreGraphics
import PDFPageProgram
import CryptoKit
import ImageIO
import UniformTypeIdentifiers

struct TranslationSource: Sendable {
    let library: ReaderLibrary
    let book: ReaderBook
    let document: ReaderSearchDocument
    let url: URL
    let pages: [String]?
    let lease: ReaderReadingLease
    let scope: UUID
    let modified: Date
    let size: Int

    static func open(_ id: String, generation: Int, scope: UUID, library: ReaderLibrary = .shared) async throws -> Self {
        let source = try await library.translationSource(id, generation: generation, scope: scope)
        let values = try source.url.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey])
        guard let date = values.contentModificationDate, let size = values.fileSize else { throw ReaderFailure.missingBook }
        return Self(library: library, book: source.book, document: source.document, url: source.url, pages: source.pages,
                    lease: source.lease, scope: scope, modified: date, size: size)
    }

    func validate() async throws {
        try Task.checkCancellation()
        try await library.checkTranslationSource(book, scope: scope)
        let values = try URL(fileURLWithPath: url.path).resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey])
        guard values.contentModificationDate == modified, values.fileSize == size else { throw ReaderFailure.externalBookChanged }
    }

    // Re-read the publication's reading order independently of the saved draft.
    // Only chapters with named destinations need parsing. Never repeat PDF OCR.
    @concurrent func catalog() async throws -> BookTranslation.Catalog {
        try await validate()
        if document.format == .pdf {
            let pdf = try PDFReadingDocument(data: Data(contentsOf: url, options: .mappedIfSafe))
            var result = BookTranslation.Catalog(units: pdf.count)
            do {
                let pages = try await pdf.outline().compactMap { entry -> Int? in
                    if case .page(let number) = entry.link { return number - 1 }
                    return nil
                }
                result.starts = Set(pages).sorted().map { .init(unit: $0, offset: 0) }
            } catch is PDFUnsupported {
                result.unresolved.append("无法读取原书目录，已按阅读顺序核对。")
            }
            try await validate()
            return result
        }
        let package = try EPUBPackage.openReflow(file: url, format: document.format)
        var result = BookTranslation.Catalog(units: package.spine.count)
        var paths = [String: Set<Int>]()
        for (i, item) in package.spine.enumerated() {
            for ref in [item.resource.reference, package.contentResource(for: item)?.reference] {
                if let ref { paths[ref.path, default: []].insert(i) }
            }
        }
        var pending: [EPUBPackage.NavigationItem]
        do { pending = try package.navigation().contents.reversed() }
        catch is CancellationError { throw CancellationError() }
        catch {
            result.unresolved.append("无法读取原书目录，已按阅读顺序核对。")
            pending = []
        }
        var current: EBookChapter?
        while let entry = pending.popLast() {
            try Task.checkCancellation()
            pending.append(contentsOf: entry.children.reversed())
            if entry.target == nil && !entry.children.isEmpty { continue }
            result.entries += 1
            let title = String(entry.title.prefix(100))
            guard let target = entry.target, let indices = paths[target.path],
                  indices.count == 1, let unit = indices.first else {
                result.unresolved.append("目录目标缺失或有歧义 · " + title)
                continue
            }
            var offset = 0
            if target.fragment != nil || target.sourceByte != nil {
                if current?.spineIndex != unit { current = try? package.chapter(at: unit) }
                guard let anchor = current?.offset(for: target) else {
                    result.unresolved.append("第 \(unit + 1) 节目录锚点无效 · " + title)
                    continue
                }
                offset = anchor
            }
            result.starts.append(.init(unit: unit, offset: offset))
        }
        result.starts.sort()
        try await validate()
        return result
    }

    @concurrent func location(for block: BookTranslation.Block) async throws -> ReaderLocation {
        try await validate()
        let result: ReaderLocation
        if document.format == .pdf {
            guard let pdf = CGPDFDocument(url as CFURL), (0..<pdf.numberOfPages).contains(block.unit),
                  pages == nil || pages?.count == pdf.numberOfPages else { throw ReaderFailure.externalBookChanged }
            var location = ReaderLocation(pageIndex: block.unit, pdfPageID: pages?[block.unit])
            if let region = block.structure?.pdfRegion {
                guard let page = pdf.page(at: block.unit + 1), !region.isEmpty,
                      page.getBoxRect(.cropBox).intersection(page.getBoxRect(.mediaBox)).contains(region) else { throw ReaderFailure.externalBookChanged }
                location.pdfPagePoint = .init(x: region.midX, y: region.midY, displayBox: Int(CGPDFBox.cropBox.rawValue))
            }
            result = location
        } else {
            let package = try EPUBPackage.openReflow(file: url, format: document.format)
            guard package.spine.indices.contains(block.unit) else { throw ReaderFailure.externalBookChanged }
            let chapter = try package.chapter(at: block.unit)
            let text = chapter.text.string as NSString
            let start = block.structure?.offset ?? 0
            let length = block.structure == nil ? 0 : (block.structure?.anchorLength ?? block.source.utf16.count)
            guard (0...text.length).contains(start), length <= text.length - start,
                  length == 0 || block.source.utf16.prefix(length).elementsEqual(text.substring(with: NSRange(location: start, length: length)).utf16),
                  let anchor = EBookAnchor.location(in: chapter, range: start..<(start + length),
                    revision: document.fingerprint, spineID: package.spine[block.unit].resource.id,
                    sectionCount: package.spine.count) else { throw ReaderFailure.externalBookChanged }
            result = anchor
        }
        try await validate()
        return result
    }

    @concurrent func blocks() async throws -> [BookTranslation.Block] {
        var extraction = PDFTranslationSource()
        if document.format == .pdf {
            let languages = UserDefaults.standard.string(forKey: "readerPDFRecognitionLanguages") ?? ""
            let profile = ReaderPDFRecognition.profile(for: languages.split(separator: ",").map(String.init))
            let cache = try await library.cachedPDFRecognition(document.fingerprint, profile: profile)
            let data = try Data(contentsOf: url, options: .mappedIfSafe)
            guard let provider = CGDataProvider(data: data as CFData), let pdf = CGPDFDocument(provider),
                  !pdf.isEncrypted, pdf.isUnlocked, pdf.allowsCopying else { throw ReaderFailure.missingBook }
            let reader = try PDFReadingDocument(data: data)
            let ids = pages ?? ReaderPDFAnchor.originalPages(count: reader.count)
            guard ids.count == reader.count else { throw ReaderFailure.externalBookChanged }
            for index in ids.indices {
                try Task.checkCancellation()
                guard let page = pdf.page(at: index + 1) else { extraction.missing(index); continue }
                let rotation = Int(page.rotationAngle)
                var lines = [ReaderPDFTranslation.Line]()
                do {
                    lines = try await reader.lines(index + 1).compactMap { row in
                        guard let bounds = ReaderPDFTranslation.displayed(row.bounds, rotation: rotation) else { return nil }
                        return .init(text: row.text, page: index, bounds: bounds)
                    }
                } catch is CancellationError { throw CancellationError() }
                catch { try Task.checkCancellation() }
                if lines.isEmpty {
                    let target = ReaderPDFRecognitionTarget(pageID: ids[index], index: index, region: nil)
                    let recognized = cache[ids[index]] ?? (try? ReaderPDFRecognition.translationScan(
                        in: pdf, target: target, profile: profile)) ?? []
                    try Task.checkCancellation()
                    lines = ReaderPDFTranslation.recognitionLines(recognized, page: index, rotation: rotation)
                }
                try extraction.append(page, index: index, lines: lines, fingerprint: document.fingerprint)
            }
        } else {
            let package = try EPUBPackage.openReflow(file: url, format: document.format)
            var extraction = TranslationExtraction()
            for index in package.spine.indices {
                try Task.checkCancellation()
                let chapter: EBookChapter
                do { chapter = try package.chapter(at: index) }
                catch is CancellationError { throw CancellationError() }
                catch { extraction.missing(index); continue }
                try extraction.append(chapter, unit: index, package: package, epub: document.format == .epub)
            }
            try extraction.resolve(package)
            if document.format == .epub, !extraction.breaks.isEmpty {
                let directory = try await catalog()
                try extraction.joinPages(catalog: directory)
            }
            try await validate()
            guard extraction.rows.contains(where: { !$0.source.isEmpty }) else {
                throw TranslationFailure("全书没有可翻译的文本。")
            }
            return extraction.rows
        }
        try await validate()
        guard extraction.rows.contains(where: { !$0.source.isEmpty }) else {
            throw TranslationFailure("全书没有可翻译的文本。")
        }
        return extraction.rows
    }
}

private struct TranslationExtraction {
    typealias Layout = BookTranslation.Structure
    var rows = [BookTranslation.Block]()
    var breaks = [Int: [Int]]()
    private var remainingBytes = 20 * 1024 * 1024
    private var remainingImages = 512

    private struct Link {
        let from: Int
        let target: EBookReference
        let note: Bool
    }
    private var links = [Link]()
    private var units = [String: [Int]]()
    private var ranges = [Int: Range<Int>]()
    private var fragments = [Int: [String: Int]]()
    private var notes = Set<Int>()
    private static let noteWarning = "原书注释保留在原位置，请核对脚注引用。"

    init() {}

    // Prefer the containing block, then the next visible block for empty anchors.
    private func block(at offset: Int, in unit: Int) -> Int? {
        guard let range = ranges[unit] else { return nil }
        var low = range.lowerBound, high = range.upperBound
        while low < high {
            let mid = low + (high - low) / 2
            if (rows[mid].structure?.offset ?? 0) < offset { low = mid + 1 }
            else { high = mid }
        }
        if low > range.lowerBound, let start = rows[low - 1].structure?.offset,
           offset - start < rows[low - 1].source.utf16.count { return low - 1 }
        return low < range.upperBound ? low : nil
    }

    mutating func resolve(_ package: any ReaderReflowPublication) throws {
        var confirmed = Set<Int>()
        var kindle: EBookChapter?
        for link in links {
            let path = link.target.path
            try Task.checkCancellation()
            let origin = rows[link.from].unit
            let candidates = units[path] ?? []
            let unit = candidates.contains(origin) ? origin : (candidates.count == 1 ? candidates.first : nil)
            var offset: Int?
            if let unit {
                if let fragment = link.target.fragment { offset = fragments[unit]?[fragment] }
                else if link.target.sourceByte != nil {
                    if kindle?.spineIndex != unit { kindle = try? package.chapter(at: unit) }
                    offset = kindle?.offset(for: link.target)
                } else { offset = 0 }
            }
            guard let unit, let offset, let to = block(at: offset, in: unit),
                  !link.note || rows[to].structure?.kind == .note else {
                warn(link.from, "书内引用目标无法确认，请核对底本。")
                continue
            }
            let note = notes.contains(to) && rows[link.from].structure?.kind == .paragraph
            if note { confirmed.insert(to) }
            if rows[link.from].structure?.references == nil { rows[link.from].structure?.references = [] }
            rows[link.from].structure?.references?.append(.init(target: to, footnote: note))
        }
        for id in confirmed where rows[id].structure?.warning == Self.noteWarning {
            rows[id].structure?.warning = nil
            rows[id].issue = nil
        }
    }

    // Resolve links before folding fragments so targets in the second fragment
    // still point at the joined paragraph. Never infer a break from case alone.
    mutating func joinPages(catalog: BookTranslation.Catalog) throws {
        var output = [BookTranslation.Block]()
        var ids = [Int]()
        for row in rows {
            try Task.checkCancellation()
            let previous = row.id > 0 ? rows[row.id - 1] : nil
            if let previous, let first = output.last,
               previous.structure?.kind == .paragraph, row.structure?.kind == .paragraph,
               previous.issue == nil, row.issue == nil,
               let a = previous.structure?.offset, let b = row.structure?.offset,
               let last = previous.source.last, let next = row.source.first,
               !"。！？.!?…:：”’」』".contains(last),
               !next.isUppercase || ",，;；—".contains(last),
               !previous.source.hasPrefix("Source:"), !previous.source.hasPrefix("Sources:"),
               !previous.source.hasPrefix("来源："), !previous.source.hasPrefix("资料来源："),
               first.source.utf8.count + row.source.utf8.count < 32_000,
               previous.unit == row.unit || previous.unit + 1 == row.unit,
               catalog.starts.isEmpty || catalog.chapter(of: previous) == catalog.chapter(of: row) {
                let end = a + previous.source.utf16.count
                let same = previous.unit == row.unit
                let marked = breaks[row.unit]?.contains { $0 <= b && (!same || $0 >= end) } == true ||
                    (!same && breaks[previous.unit]?.contains { $0 >= end } == true)
                if marked {
                    var layout = first.structure
                    if layout?.anchorLength == nil { layout?.anchorLength = first.source.utf16.count }
                    if let refs = row.structure?.references { layout?.references = (first.structure?.references ?? []) + refs }
                    let space = last.isASCII && next.isASCII && !"-/(".contains(last) && !",.;:!?)]".contains(next)
                    let text = first.source + (space ? " " : "") + row.source
                    output[first.id] = .init(id: first.id, unit: first.unit, source: text, structure: layout)
                    ids.append(first.id)
                    continue
                }
            }
            ids.append(output.count)
            output.append(.init(id: output.count, unit: row.unit, source: row.source, issue: row.issue, structure: row.structure))
        }
        for i in output.indices {
            if let refs = output[i].structure?.references {
                output[i].structure?.references = refs.map { .init(target: ids[$0.target], footnote: $0.footnote) }
            }
        }
        rows = output
    }

    private mutating func warn(_ id: Int, _ message: String) {
        let prior = rows[id].structure?.warning ?? ""
        guard !prior.contains(message) else { return }
        let warning = prior.isEmpty ? message : prior + " · " + message
        rows[id].structure?.warning = warning
        rows[id].issue = warning
    }

    mutating func missing(_ unit: Int) {
        rows.append(.init(id: rows.count, unit: unit, source: "", issue: "未能提取正文，请检查原章节。"))
    }

    // Reader offsets and NSString ranges both count UTF-16 code units.
    mutating func append(_ chapter: EBookChapter, unit: Int, package: any ReaderReflowPublication, epub: Bool) throws {
        let start = rows.count
        let text = chapter.text.string as NSString
        var boundaries: Set<Int> = [0, text.length]
        var styles = [Int: [(end: Int, kind: Layout.Kind)]]()
        var objects = [Int: [Layout]]()
        var skip = [Int: Int]()
        if let page = chapter.imagePage {
            objects[0] = [try image(page, package, layout: Layout(kind: .figure, offset: 0))]
        }
        var targets = [String: Int]()
        var references = [(Int, EBookReference, Bool)]()
        var noteRanges = [Range<Int>]()
        var preformatted = [Range<Int>]()
        for element in chapter.elements {
            try Task.checkCancellation()
            if let key = element.id ?? (element.name == "a" ? element.attributes["name"] : nil) {
                targets[key] = targets[key] == nil ? element.range.lowerBound : -1
            }
            let types = element.attributes["epub:type"]?.split(whereSeparator: \.isWhitespace) ?? []
            let role = element.attributes["role"]
            if element.name == "a", case .book(let ref) = element.link {
                references.append((element.range.lowerBound, ref, types.contains("noteref") || role == "doc-noteref"))
            }
            let offset = element.range.lowerBound
            if epub, element.name == "pre" { preformatted.append(element.range) }
            if epub, types.contains("pagebreak") || role == "doc-pagebreak" {
                breaks[unit, default: []].append(offset)
                if !element.range.isEmpty, element.range.count <= 12,
                   text.substring(with: NSRange(element.range)).allSatisfy({ $0.isNumber || $0.isWhitespace }) {
                    boundaries.insert(offset)
                    boundaries.insert(element.range.upperBound)
                    skip[offset] = element.range.upperBound
                }
            }
            if element.isFormula { continue }
            if element.name == "img" || element.image != nil {
                let label = String((element.attributes["alt"] ?? "").prefix(400))
                let layout = Layout(kind: .figure, offset: offset, label: label)
                objects[offset, default: []].append(try image(element.image, package, layout: layout))
                boundaries.insert(offset)
            }
            let kind: Layout.Kind
            // EPUB endnotes are commonly list items. Their explicit role takes precedence.
            if types.contains("footnote") || types.contains("endnote") ||
                role == "doc-footnote" || role == "doc-endnote" {
                noteRanges.append(element.range)
                kind = .note
            } else {
                switch element.name {
                case "h1", "h2", "h3", "h4", "h5", "h6": kind = .heading
                case "li": kind = .listItem
                case "figcaption", "caption": kind = .caption
                case "td", "th": kind = .tableCell
                default: continue
                }
            }
            if !element.range.isEmpty {
                boundaries.insert(offset)
                boundaries.insert(element.range.upperBound)
                styles[offset, default: []].append((element.range.upperBound, kind))
            }
        }
        for formula in chapter.formulas {
            try Task.checkCancellation()
            let offset = formula.range.lowerBound
            var layout = Layout(kind: .equation, offset: offset, label: formula.description,
                                inline: !formula.display)
            if let expression = formula.expression { layout.formula = expression.translationFormula }
            else { layout = try image(formula.fallbackImage, package, layout: layout) }
            objects[offset, default: []].append(layout)
            skip[offset] = formula.range.upperBound
            boundaries.insert(offset)
            boundaries.insert(formula.range.upperBound)
        }
        let points = boundaries.sorted()
        var active = [(end: Int, kind: Layout.Kind)]()
        var consumed = 0
        for (i, offset) in points.enumerated() {
            try Task.checkCancellation()
            active.removeAll { $0.end <= offset }
            active += styles[offset] ?? []
            for layout in objects[offset] ?? [] {
                rows.append(.init(id: rows.count, unit: unit, source: "", issue: layout.warning, structure: layout))
            }
            consumed = max(consumed, skip[offset] ?? offset)
            guard i + 1 < points.count, consumed < points[i + 1], points[i + 1] <= text.length else { continue }
            let segment = text.substring(with: NSRange(location: consumed, length: points[i + 1] - consumed))
            let kind = active.last?.kind ?? .paragraph
            var position = consumed
            for line in segment.components(separatedBy: CharacterSet.newlines) {
                defer { position += line.utf16.count + 1 }
                guard !line.allSatisfy(\.isWhitespace) else { continue }
                // Print-page anchors inside one XHTML paragraph do not justify
                // splitting it at the legacy 700-character prompt boundary.
                let chunks: [BookTranslation.Block]
                if epub, kind == .paragraph, line.utf8.count <= 32_000,
                   !preformatted.contains(where: { $0.contains(position) }) {
                    chunks = [.init(id: 0, unit: unit, source: line.trimmingCharacters(in: .whitespacesAndNewlines))]
                } else {
                    chunks = try BookTranslation.Block.split([[line]])
                }
                let original = line as NSString
                var cursor = 0
                for (n, chunk) in chunks.enumerated() {
                    // The splitter can discard whitespace-only chunks between words.
                    let match = original.range(of: chunk.source, options: .literal,
                        range: NSRange(location: cursor, length: original.length - cursor))
                    guard match.location != NSNotFound else { throw ReaderFailure.externalBookChanged }
                    cursor = NSMaxRange(match)
                    var layout = Layout(kind: n == 0 ? kind : .paragraph, offset: position + match.location)
                    if kind == .tableCell { layout.warning = "表格按单元格阅读顺序保留，请对照原表核对行列。" }
                    if kind == .note { layout.warning = Self.noteWarning }
                    rows.append(.init(id: rows.count, unit: unit, source: chunk.source, issue: layout.warning, structure: layout))
                }
            }
        }
        if rows.count == start { missing(unit); return }
        // Join inline math only within the same source paragraph.
        var paragraph = 0
        for i in start..<rows.count {
            guard let offset = rows[i].structure?.offset else { continue }
            while paragraph < chapter.text.paragraphs.count && chapter.text.paragraphs[paragraph].upperBound <= offset {
                paragraph += 1
            }
            if paragraph < chapter.text.paragraphs.count && chapter.text.paragraphs[paragraph].contains(offset) {
                rows[i].structure?.paragraph = paragraph
            }
        }
        try restoreTables(chapter, from: start)
        units[chapter.reference.path, default: []].append(unit)
        ranges[unit] = start..<rows.count
        fragments[unit] = targets.filter { $0.value >= 0 }
        for range in noteRanges {
            if let id = block(at: range.lowerBound, in: unit), rows[id].structure?.kind == .note,
               rows[id].source.utf16.count == range.count { notes.insert(id) }
        }
        for (offset, target, note) in references {
            if let from = block(at: offset, in: unit) {
                links.append(Link(from: from, target: target, note: note))
            }
        }
    }

    private struct TableRow {
        let group: [Int]
        let head: Bool
        var cells = [EBookChapter.Element]()
    }

    // Resolve occupied coordinates before changing any block. A malformed span
    // must never promote just the first few rows of a table.
    private static func tableLayout(_ grid: [TableRow], blocks: [BookTranslation.Block],
                                    offsets: [Int: [Int]], text: NSString) throws -> [(Int, Layout.Cell)] {
        let invalid = TranslationFailure("表格行列或合并范围不完整，请核对原表。")
        let rich = TranslationFailure("表格包含混排、长段或多段单元格，请对照原表核对。")
        guard !grid.isEmpty, grid.count <= 512 else { throw invalid }
        var occupied = Array(repeating: Set<Int>(), count: grid.count)
        var positions = [(index: Int, row: Int, column: Int, height: Int, width: Int, header: Bool)]()
        var headers = 0
        var width = 0
        for (r, row) in grid.enumerated() {
            var column = 0
            let allHeaders = row.head || (!row.cells.isEmpty && row.cells.allSatisfy { $0.name == "th" })
            if allHeaders && r == headers { headers += 1 }
            for element in row.cells {
                while occupied[r].contains(column) { column += 1 }
                guard let across = Int(element.attributes["colspan"] ?? "1"), (1...8).contains(across),
                      column + across <= 8, var down = Int(element.attributes["rowspan"] ?? "1") else { throw invalid }
                if down == 0 { down = grid[r...].prefix { $0.group == row.group }.count }
                guard (1...min(32, grid.count - r)).contains(down) else { throw invalid }
                for y in r..<(r + down) {
                    guard grid[y].group == row.group else { throw invalid }
                    for x in column..<(column + across) {
                        guard occupied[y].insert(x).inserted else { throw invalid }
                    }
                }
                defer { column += across }
                width = max(width, column + across)
                let raw = text.substring(with: NSRange(element.range))
                let value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                if value.isEmpty {
                    guard across == 1, down == 1 else { throw rich }
                    continue // An empty slot has no translation or checkpoint.
                }
                let offset = element.range.lowerBound + raw.prefix(while: \.isWhitespace).utf16.count
                guard let matches = offsets[offset], matches.count == 1, let index = matches.first,
                      blocks[index].source == value,
                      positions.last.map({ $0.index + 1 == index }) ?? true else { throw rich }
                positions.append((index, r, column, down, across, row.head || element.name == "th"))
            }
        }
        guard !positions.isEmpty, occupied.allSatisfy({ $0.count == width }) else { throw invalid }
        if headers == grid.count { headers = 0 }
        if positions.contains(where: { $0.row < headers && $0.row + $0.height > headers }) {
            headers = 0 // A row header continuing into the body cannot repeat on page breaks.
        }
        return positions.enumerated().map { position, p in
            let placement = Layout.Cell.Placement(row: p.row, column: p.column, rowSpan: p.height,
                columnSpan: p.width, header: p.header, rows: grid.count, headerRows: headers)
            return (p.index, Layout.Cell(position: position, columns: width, count: positions.count, placement: placement))
        }
    }

    private mutating func restoreTables(_ chapter: EBookChapter, from start: Int) throws {
        let cells = Dictionary(grouping: (start..<rows.count).filter { rows[$0].structure?.kind == .tableCell },
                               by: { rows[$0].structure!.offset })
        guard chapter.elements.contains(where: { $0.name == "table" }) else { return }
        var table: EBookChapter.Element?
        var head: [Int]?
        var grid = [TableRow]()
        var unsupported = false
        var cursor = start
        func finish(_ table: EBookChapter.Element, blocks: inout [BookTranslation.Block]) {
            // Source order is monotonic. Visit each fallback block at most once.
            while cursor < blocks.count, (blocks[cursor].structure?.offset ?? 0) < table.range.lowerBound {
                cursor += 1
            }
            do {
                guard !unsupported else { throw TranslationFailure("嵌套或混排表格按原顺序保留，请核对原表。") }
                let layout = try Self.tableLayout(grid, blocks: blocks, offsets: cells, text: chapter.text.string as NSString)
                for (index, cell) in layout {
                    blocks[index].structure?.cell = cell
                    blocks[index].structure?.warning = nil
                    blocks[index].issue = nil
                }
            } catch {
                while cursor < blocks.count, let layout = blocks[cursor].structure,
                      table.range.contains(layout.offset) {
                    let old = layout.kind == .tableCell ? nil : layout.warning
                    let reason = [old, error.localizedDescription].compactMap { $0 }.joined(separator: " · ")
                    blocks[cursor].structure?.warning = reason
                    blocks[cursor].issue = reason
                    cursor += 1
                }
            }
        }
        for element in chapter.elements {
            try Task.checkCancellation()
            if let current = table, !element.path.starts(with: current.path) {
                finish(current, blocks: &rows)
                table = nil
            }
            if element.name == "table" {
                if table != nil { unsupported = true; continue }
                table = element
                grid = []
                head = nil
                unsupported = false
                continue
            }
            guard table != nil else { continue }
            switch element.name {
            case "thead": head = element.path
            case "tr":
                grid.append(TableRow(group: Array(element.path.dropLast()), head: head.map { element.path.starts(with: $0) } ?? false))
            case "td", "th":
                if grid.isEmpty { unsupported = true }
                else { grid[grid.count - 1].cells.append(element) }
            case "img", "math", "svg": unsupported = true
            default: break
            }
        }
        if let table { finish(table, blocks: &rows) }
    }

    private mutating func image(_ ref: EBookReference?, _ package: any ReaderReflowPublication,
                                layout: Layout) throws -> Layout {
        var result = layout
        result.warning = layout.kind == .equation ? "无法转换公式，请核对原式。" : "插图缺失或格式不支持，请检查原图。"
        guard remainingImages > 0, remainingBytes > 0 else {
            result.warning = "插图超出工程限额，请从底本补齐。"
            return result
        }
        guard let ref, !package.isSVGImage(ref),
              let data = try? package.imageData(for: ref, limit: 16 * 1024 * 1024) else { return result }
        try Task.checkCancellation()
        result.originalHash = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        guard let png = Self.normalizedPNG(data) else { return result }
        guard png.count <= remainingBytes else {
            result.warning = "插图超出工程限额，请从底本补齐。"
            return result
        }
        remainingImages -= 1
        remainingBytes -= png.count
        result.png = png
        result.warning = nil
        return result
    }

    private static func normalizedPNG(_ data: Data) -> Data? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let type = CGImageSourceGetType(source) as String?,
              [UTType.png.identifier, UTType.jpeg.identifier].contains(type),
              CGImageSourceGetCount(source) == 1,
              let meta = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = meta[kCGImagePropertyPixelWidth] as? Int,
              let height = meta[kCGImagePropertyPixelHeight] as? Int,
              (1...16384).contains(width), (1...16384).contains(height), width * height <= 40_000_000 else { return nil }
        let options: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true,
                                         kCGImageSourceCreateThumbnailWithTransform: true,
                                         kCGImageSourceThumbnailMaxPixelSize: 2048]
        let output = NSMutableData()
        guard let raster = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary),
              let destination = CGImageDestinationCreateWithData(output, UTType.png.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(destination, raster, nil)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return output as Data
    }
}

private extension EBookMathExpression {
    var translationFormula: BookTranslation.Formula {
        switch self {
        case .token(let token, _): return .atom(token)
        case .space: return .space
        case .group(let values): return .group(values.map(\.translationFormula))
        case let .fraction(a, b, rule, _):
            return .fraction(a.translationFormula, b.translationFormula, rule > 0)
        case let .radical(value, index): return .radical(value.translationFormula, index?.translationFormula)
        case .overline(let value): return .overline(value.translationFormula)
        case let .fenced(value, open, close): return .group([.atom(open), value.translationFormula, .atom(close)])
        case let .script(base, sub, sup): return .script(base.translationFormula, sub?.translationFormula, sup?.translationFormula)
        case let .limits(base, sub, sup): return .limits(base.translationFormula, sub?.translationFormula, sup?.translationFormula)
        case .matrix(let rows): return .matrix(rows.map { $0.map(\.translationFormula) })
        }
    }
}
#endif
