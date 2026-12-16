#if os(macOS) || os(iOS)
import Foundation
import PDFKit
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

    @concurrent func blocks() async throws -> [BookTranslation.Block] {
        var units = [[String]]()
        if document.format == .pdf {
            let languages = UserDefaults.standard.string(forKey: "readerPDFRecognitionLanguages") ?? ""
            let profile = ReaderPDFRecognition.profile(for: languages.split(separator: ",").map(String.init))
            let cache = try await library.cachedPDFRecognition(document.fingerprint, profile: profile)
            guard let pdf = PDFDocument(url: url), !pdf.isEncrypted, !pdf.isLocked, pdf.allowsCopying else {
                throw ReaderFailure.missingBook
            }
            let ids = pages ?? ReaderPDFAnchor.originalPages(count: pdf.pageCount)
            guard ids.count == pdf.pageCount else { throw ReaderFailure.externalBookChanged }
            for index in ids.indices {
                try Task.checkCancellation()
                guard let page = pdf.page(at: index) else { units.append([]); continue }
                var lines = ReaderPDFTranslation.readingLines(on: page, pageIndex: index)
                if lines.isEmpty {
                    let target = ReaderPDFRecognitionTarget(pageID: ids[index], index: index, region: nil)
                    let recognized = cache[ids[index]] ?? (try? ReaderPDFRecognition.recognize(source: url, target: target, profile: profile)) ?? []
                    lines = ReaderPDFTranslation.recognitionLines(recognized, page: index, rotation: page.rotation)
                }
                units.append(ReaderPDFTranslation.readingParagraphs(lines).map { ReaderPDFTranslation.text(from: $0) })
            }
        } else {
            let package = try ReaderEPUBPackage.openReflow(file: url, format: document.format)
            var extraction = TranslationExtraction()
            for index in package.spine.indices {
                try Task.checkCancellation()
                let chapter: ReaderEPUBChapter
                do { chapter = try package.chapter(at: index) }
                catch is CancellationError { throw CancellationError() }
                catch { extraction.missing(index); continue }
                try extraction.append(chapter, unit: index, package: package)
            }
            try await validate()
            guard extraction.rows.contains(where: { !$0.source.isEmpty }) else {
                throw TranslationFailure("全书没有可翻译的文本。")
            }
            return extraction.rows
        }
        try await validate()
        return try BookTranslation.Block.split(units)
    }
}

private struct TranslationExtraction {
    typealias Layout = BookTranslation.Structure
    var rows = [BookTranslation.Block]()
    private var remainingBytes = 20 * 1024 * 1024
    private var remainingImages = 512

    init() {}

    mutating func missing(_ unit: Int) {
        rows.append(.init(id: rows.count, unit: unit, source: "", issue: "未能提取正文，请检查原章节。"))
    }

    // Reader offsets and NSString ranges both count UTF-16 code units.
    mutating func append(_ chapter: ReaderEPUBChapter, unit: Int, package: any ReaderReflowPublication) throws {
        let start = rows.count
        let text = chapter.text.string as NSString
        var boundaries: Set<Int> = [0, text.length]
        var styles = [Int: [(end: Int, kind: Layout.Kind)]]()
        var objects = [Int: [Layout]]()
        var skip = [Int: Int]()
        if let page = chapter.imagePage {
            objects[0] = [try image(page, package, layout: Layout(kind: .figure, offset: 0))]
        }
        for element in chapter.elements {
            try Task.checkCancellation()
            let offset = element.range.lowerBound
            if element.isFormula { continue }
            if element.name == "img" || element.image != nil {
                let label = String((element.attributes["alt"] ?? "").prefix(400))
                let layout = Layout(kind: .figure, offset: offset, label: label)
                objects[offset, default: []].append(try image(element.image, package, layout: layout))
                boundaries.insert(offset)
            }
            let kind: Layout.Kind
            switch element.name {
            case "h1", "h2", "h3", "h4", "h5", "h6": kind = .heading
            case "li": kind = .listItem
            case "figcaption", "caption": kind = .caption
            case "td", "th": kind = .tableCell
            default:
                guard element.attributes["epub:type"] == "footnote" || element.attributes["role"] == "doc-footnote" else { continue }
                kind = .note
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
                let chunks = try BookTranslation.Block.split([[line]])
                var anchor = position + line.prefix(while: \.isWhitespace).utf16.count
                for (n, chunk) in chunks.enumerated() {
                    var layout = Layout(kind: n == 0 ? kind : .paragraph, offset: anchor)
                    if kind == .tableCell { layout.warning = "表格按单元格阅读顺序保留，请对照原表核对行列。" }
                    if kind == .note { layout.warning = "原书注释保留在原位置，请核对脚注引用。" }
                    rows.append(.init(id: rows.count, unit: unit, source: chunk.source, issue: layout.warning, structure: layout))
                    anchor += chunk.source.utf16.count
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
        restoreTables(chapter, from: start)
    }

    // Promote a table only when every cell maps to one intact consecutive text block.
    // Nested tables, merged cells and rich content keep their original review flags.
    private mutating func restoreTables(_ chapter: ReaderEPUBChapter, from start: Int) {
        let cells = Dictionary(grouping: (start..<rows.count).filter { rows[$0].structure?.kind == .tableCell },
                               by: { rows[$0].structure!.offset })
        guard !cells.isEmpty else { return }
        var table: [Int]?
        var grid = [[Int]]()
        var valid = false
        func finish(_ blocks: inout [BookTranslation.Block]) {
            guard valid, let width = grid.first?.count, (1...4).contains(width),
                  grid.allSatisfy({ $0.count == width }), let first = grid.first?.first else { return }
            let ordered = grid.flatMap { $0 }
            guard ordered.enumerated().allSatisfy({ $0.element == first + $0.offset }) else { return }
            for (position, index) in ordered.enumerated() {
                blocks[index].structure?.cell = .init(position: position, columns: width, count: ordered.count)
                blocks[index].structure?.warning = nil
                blocks[index].issue = nil
            }
        }
        for element in chapter.elements {
            if let path = table, !element.path.starts(with: path) {
                finish(&rows)
                table = nil
            }
            switch element.name {
            case "table":
                if table != nil { valid = false; continue }
                table = element.path
                valid = true
                grid = []
            case "tr" where table != nil:
                grid.append([])
            case "th", "td":
                guard table != nil, !grid.isEmpty, valid,
                      element.attributes["colspan"] ?? "1" == "1", element.attributes["rowspan"] ?? "1" == "1",
                      let matches = cells[element.range.lowerBound], matches.count == 1,
                      rows[matches[0]].source.utf16.count == element.range.count else { valid = false; continue }
                grid[grid.count - 1].append(matches[0])
            default: break
            }
        }
        if table != nil { finish(&rows) }
    }

    private mutating func image(_ ref: ReaderEPUBReference?, _ package: any ReaderReflowPublication,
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

private extension ReaderEPUBMathExpression {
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
