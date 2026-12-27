#if os(macOS) || os(iOS)
import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

// Collect placements, never raw image streams. The exported pixels come from
// the rendered crop, so masks, rotation and overlaid page content are respected.
private final class PDFImagePlacements {
    private let table: CGPDFOperatorTableRef
    private var transform = CGAffineTransform.identity
    private var stack = [CGAffineTransform]()
    private var forms = Set<CGPDFStreamRef>()
    private var remainingForms = 128
    private var inherited: CGPDFDictionaryRef?
    private var valid = true
    private var rects = [CGRect]()
    private var partial = false

    private init(_ table: CGPDFOperatorTableRef) { self.table = table }

    private static func state(_ info: UnsafeMutableRawPointer?) -> PDFImagePlacements {
        Unmanaged<PDFImagePlacements>.fromOpaque(info!).takeUnretainedValue()
    }

    static func read(_ page: CGPDFPage) -> (rects: [CGRect], partial: Bool) {
        guard let table = CGPDFOperatorTableCreate() else { return ([], true) }
        defer { CGPDFOperatorTableRelease(table) }
        let scan = PDFImagePlacements(table)
        var node = page.dictionary
        for _ in 0..<64 {
            guard let current = node else { break }
            if CGPDFDictionaryGetDictionary(current, "Resources", &scan.inherited) { break }
            if !CGPDFDictionaryGetDictionary(current, "Parent", &node) { break }
        }
        CGPDFOperatorTableSetCallback(table, "q") { _, info in
            let s = PDFImagePlacements.state(info)
            if s.stack.count < 128 { s.stack.append(s.transform) } else { s.valid = false }
        }
        CGPDFOperatorTableSetCallback(table, "Q") { _, info in
            let s = PDFImagePlacements.state(info)
            guard let prior = s.stack.popLast() else { s.valid = false; return }
            s.transform = prior
        }
        CGPDFOperatorTableSetCallback(table, "cm") { scanner, info in
            let s = PDFImagePlacements.state(info)
            var values = [CGFloat](repeating: 0, count: 6)
            for i in values.indices.reversed() {
                guard CGPDFScannerPopNumber(scanner, &values[i]), values[i].isFinite else { s.valid = false; return }
            }
            s.concatenate(values)
        }
        CGPDFOperatorTableSetCallback(table, "Do") { scanner, info in
            PDFImagePlacements.state(info).draw(scanner)
        }
        let stream = CGPDFContentStreamCreateWithPage(page)
        defer { CGPDFContentStreamRelease(stream) }
        scan.visit(stream)
        return scan.valid ? (scan.rects, scan.partial) : ([], true)
    }

    private func concatenate(_ m: [CGFloat]) {
        let next = CGAffineTransform(a: m[0], b: m[1], c: m[2], d: m[3], tx: m[4], ty: m[5])
        transform = next.concatenating(transform)
    }

    private func visit(_ stream: CGPDFContentStreamRef) {
        let scanner = CGPDFScannerCreate(stream, table, Unmanaged.passUnretained(self).toOpaque())
        defer { CGPDFScannerRelease(scanner) }
        if !CGPDFScannerScan(scanner) || !stack.isEmpty { valid = false }
    }

    private func draw(_ scanner: CGPDFScannerRef) {
        guard valid, !Task.isCancelled else { return }
        let parent = CGPDFScannerGetContentStream(scanner)
        var key: UnsafePointer<CChar>?
        var stream: CGPDFStreamRef?
        var name: UnsafePointer<CChar>?
        guard CGPDFScannerPopName(scanner, &key), let key,
              let object = CGPDFContentStreamGetResource(parent, "XObject", key),
              CGPDFObjectGetValue(object, .stream, &stream), let stream,
              let dict = CGPDFStreamGetDictionary(stream),
              CGPDFDictionaryGetName(dict, "Subtype", &name), let name else { partial = true; return }
        switch String(validatingCString: name) {
        case "Image":
            guard rects.count < 256 else { partial = true; return }
            let r = CGRect(x: 0, y: 0, width: 1, height: 1).applying(transform)
            guard r.minX.isFinite, r.minY.isFinite, r.maxX.isFinite, r.maxY.isFinite else { partial = true; return }
            rects.append(r)
        case "Form":
            guard remainingForms > 0, forms.count < 12, forms.insert(stream).inserted else { partial = true; return }
            remainingForms -= 1
            let previous = transform, saved = stack
            defer { transform = previous; stack = saved; forms.remove(stream) }
            stack = []
            var array: CGPDFArrayRef?
            if CGPDFDictionaryGetArray(dict, "Matrix", &array), let array {
                guard CGPDFArrayGetCount(array) == 6 else { partial = true; return }
                var values = [CGFloat](repeating: 0, count: 6)
                for i in values.indices {
                    guard CGPDFArrayGetNumber(array, i, &values[i]), values[i].isFinite else { partial = true; return }
                }
                concatenate(values)
            }
            var resources: CGPDFDictionaryRef?
            CGPDFDictionaryGetDictionary(dict, "Resources", &resources)
            guard let local = resources ?? inherited else { partial = true; return }
            let previousResources = inherited
            inherited = local
            defer { inherited = previousResources }
            let child = CGPDFContentStreamCreateWithStream(stream, local, parent)
            defer { CGPDFContentStreamRelease(child) }
            visit(child)
        default: break
        }
    }
}

struct PDFTranslationSource {
    typealias Line = ReaderPDFTranslation.Line
    typealias Block = BookTranslation.Block
    typealias Layout = BookTranslation.Structure

    private(set) var rows = [Block]()
    private var remainingBytes = 20 * 1024 * 1024
    private var remainingImages = 512
    init() {}

    mutating func missing(_ page: Int) {
        rows.append(.init(id: rows.count, unit: page, source: "", issue: "未能提取正文，请检查原页或 OCR。"))
    }

    private struct Paragraph {
        let text: String
        let bounds: CGRect
        let caption: Bool
    }

    private static func paragraphs(_ lines: [Line]) -> [Paragraph] {
        var output = [Paragraph]()
        for group in ReaderPDFTranslation.readingParagraphs(lines) {
            var current = [Line]()
            var caption = false
            func finish() {
                guard !current.isEmpty else { return }
                let text = ReaderPDFTranslation.text(from: current)
                let rect = current.compactMap(\.bounds).reduce(CGRect.null) { $0.union($1) }
                if !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    output.append(Paragraph(text: text, bounds: rect, caption: caption))
                }
                current = []
            }
            for line in group {
                let label = line.text.lowercased().firstMatch(of: /^\s*(?:fig(?:ure)?\.?\s*|图\s*|圖\s*)[0-9一二三四五六七八九十]+/) != nil
                if label { finish(); caption = true }
                current.append(line)
            }
            finish()
        }
        return output
    }

    private static func png(_ page: CGPDFPage, region: CGRect) -> Data? {
        guard let image = try? ReaderPDFRecognition.figureBitmap(page, region: region) else { return nil }
        let output = NSMutableData()
        guard let target = CGImageDestinationCreateWithData(output, UTType.png.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(target, image, nil)
        guard CGImageDestinationFinalize(target) else { return nil }
        return output as Data
    }

    mutating func append(_ page: CGPDFPage, rotation override: Int? = nil, index: Int, lines: [Line], fingerprint: String) throws {
        let paragraphs = Self.paragraphs(lines)
        let crop = page.getBoxRect(.cropBox).intersection(page.getBoxRect(.mediaBox))
        let rotation = override ?? Int(page.rotationAngle)
        let placements = PDFImagePlacements.read(page)
        var warnings = [String]()
        var pageImage = false
        if placements.partial { warnings.append("部分 PDF 图像对象无法解析。") }
        var regions = [CGRect]()
        for rect in placements.rects {
            let region = rect.intersection(crop)
            guard !region.isNull, region.width >= 24, region.height >= 24 else { continue }
            // Do not export an entire scanned page as a second copy of OCR text.
            if region.width * region.height >= crop.width * crop.height * 0.82 {
                pageImage = true
                continue
            }
            guard !regions.contains(region) else { continue }
            guard regions.count < 12 else { warnings.append("本页插图超出 12 张，请核对底本。"); break }
            regions.append(region)
        }
        if pageImage { warnings.append("整页图像未单独导出，请核对扫描页。") }
        var before = [Int: [CGRect]]()
        var matches = [Int: [CGRect]]()
        let captions = paragraphs.indices.filter { paragraphs[$0].caption }
        for region in regions {
            guard let box = ReaderPDFTranslation.displayed(region, rotation: rotation) else { continue }
            // Preserve the reader's column order. Match a caption below or above
            // only with horizontal overlap and a small vertical separation.
            var candidates = [(Int, CGFloat)]()
            for i in captions {
                let line = paragraphs[i].bounds
                let overlap = min(box.maxX, line.maxX) - max(box.minX, line.minX)
                guard overlap >= min(box.width, line.width) * 0.35 else { continue }
                let gap = max(line.minY - box.maxY, box.minY - line.maxY)
                if gap >= -4, gap <= 48 { candidates.append((i, gap)) }
            }
            candidates.sort { $0.1 < $1.1 }
            if let (i, gap) = candidates.first, candidates.count == 1 || candidates[1].1 - gap > 6 {
                before[i, default: []].append(region)
                matches[i, default: []].append(region)
            } else {
                let next = paragraphs.firstIndex {
                    $0.bounds.midY > box.midY && $0.bounds.maxX > box.minX && $0.bounds.minX < box.maxX
                } ?? paragraphs.count
                before[next, default: []].append(region)
            }
        }
        let start = rows.count
        for i in 0...paragraphs.count {
            try Task.checkCancellation()
            var linked: Int?
            for region in before[i] ?? [] {
                try Task.checkCancellation()
                // An unrelated image may have the same insertion point without
                // competing for the caption (e.g. a neighboring column).
                let matched = matches[i]?.count == 1 && matches[i]?.first == region
                var layout = Layout(kind: .figure, offset: i, label: "原书第 \(index + 1) 页",
                                    originalHash: fingerprint, pdfRegion: region)
                let allowed = remainingImages > 0 && remainingBytes > 0
                if allowed { remainingImages -= 1 }
                if !allowed {
                    layout.warning = "插图超出工程限额，请从底本补齐。"
                } else if let data = Self.png(page, region: region), data.count <= remainingBytes {
                    layout.png = data
                    remainingBytes -= data.count
                    if !matched { layout.warning = "未能唯一匹配 PDF 图注，请核对插图位置。" }
                } else {
                    layout.warning = "PDF 插图无法生成或超出容量，请核对原图。"
                }
                if matched { linked = rows.count }
                rows.append(.init(id: rows.count, unit: index, source: "", issue: layout.warning, structure: layout))
            }
            guard i < paragraphs.count else { continue }
            let paragraph = paragraphs[i]
            // The four display-space transforms are their own inverses.
            let raw = ReaderPDFTranslation.displayed(paragraph.bounds, rotation: rotation)?.intersection(crop)
            let chunks = try Block.split([[paragraph.text]])
            for (position, chunk) in chunks.enumerated() {
                var layout = Layout(kind: paragraph.caption ? .caption : .paragraph, offset: i)
                if let raw, !raw.isEmpty { layout.pdfRegion = raw }
                if paragraph.caption && position == 0 {
                    if let linked { layout.references = [.init(target: linked, footnote: false)] }
                    else { layout.warning = "PDF 图注未找到唯一对应插图，请核对原页。" }
                }
                rows.append(.init(id: rows.count, unit: index, source: chunk.source, issue: layout.warning, structure: layout))
            }
        }
        if paragraphs.isEmpty { missing(index) }
        if !warnings.isEmpty {
            let reason = ([rows[start].issue].compactMap { $0 } + warnings).joined(separator: " · ")
            rows[start].issue = reason
            rows[start].structure?.warning = reason
        }
    }
}
#endif
