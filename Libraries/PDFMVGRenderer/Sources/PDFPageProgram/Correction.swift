import CoreGraphics
import Foundation
import PDFObjectStore

public struct PDFBodyRun: Identifiable, Sendable {
    public let id: Int
    public let text: String
    public let bounds: CGRect
    fileprivate let page: Int
    fileprivate let revision: UUID
}

/// Only top-level text operators can be changed. A Form may be shared
/// by other pages and ActualText overrides the meaning of the glyphs.
final class CorrectionIndex {
    struct Image {
        let bytes: Range<Int>
        let matrix: CGAffineTransform
    }
    var images = [Image]()

    struct Run {
        let bytes: Range<Int>
        let start: Int
        let font: PageFont
        let operand: Operand
        let codes: [Int]
        let characters: [Character]
    }
    var runs = [Run]()
    var source = Data()

    func record(_ operand: Operand, font: PageFont, bytes: Range<Int>, start: Int) {
        let items: [Operand]
        if case .array(let parts) = operand { items = parts } else { items = [operand] }
        let step = font.simple ? 1 : 2
        var codes = [Int]()
        var characters = [Character]()
        for item in items {
            if case .value = item { continue }
            guard case .bytes(let data) = item, data.count % step == 0 else { return }
            for i in stride(from: 0, to: data.count, by: step) {
                let code = step == 1 ? Int(data[i]) : Int(data[i]) * 256 + Int(data[i + 1])
                guard codes.count < 1024, let text = font.text(code), text.unicodeScalars.count == 1,
                    let c = text.first, !c.isNewline else { return }
                codes.append(code)
                characters.append(c)
            }
        }
        guard !codes.isEmpty, String(characters).count == codes.count else { return }
        runs.append(.init(bytes: bytes, start: start, font: font, operand: operand, codes: codes, characters: characters))
    }

    /// Preserve text advances, spacing and all TJ positioning adjustments.
    func replacing(_ run: Run, with text: String) throws -> Data {
        let chars = Array(text)
        guard chars.count == run.codes.count, text.unicodeScalars.count == chars.count else {
            throw PDFUnsupported("replacement must have the same character count")
        }
        let font = run.font
        var reverse = [Character: Int]()
        var ambiguous = Set<Character>()
        for other in runs where other.font === font {
            for (c, code) in zip(other.characters, other.codes) {
                if let old = reverse.updateValue(code, forKey: c), old != code { ambiguous.insert(c) }
            }
        }
        if font.simple {
            for code in 32...255 where font.widths[code] != nil {
                if let text = font.text(code), let c = text.first, text.unicodeScalars.count == 1,
                    font.decodedCharacter(code) == text, reverse[c] == nil { reverse[c] = code }
            }
        }
        var encoded = [Int]()
        for (i, c) in chars.enumerated() {
            let old = run.codes[i]
            if c == run.characters[i] { encoded.append(old); continue }
            guard let new = reverse[c], !ambiguous.contains(c), (new == 32) == (old == 32),
                (font.widths[old] ?? font.defaultWidth) == (font.widths[new] ?? font.defaultWidth),
                let (glyph, _) = try? font.glyph(new, darken: false, batch: nil), glyph.value != 0
            else { throw PDFUnsupported("unavailable or different-width glyph") }
            encoded.append(new)
        }
        var offset = 0
        func emit(_ item: Operand) throws -> String {
            if case .value(let value) = item { return try numberString(value) }
            guard case .bytes(let data) = item else { throw PDFUnsupported("text item") }
            let count = data.count / (font.simple ? 1 : 2)
            defer { offset += count }
            return "<" + encoded[offset..<(offset + count)].map {
                String(format: font.simple ? "%02X" : "%04X", $0)
            }.joined() + ">"
        }
        let body: String
        if case .array(let items) = run.operand {
            body = try "[" + items.map(emit).joined(separator: " ") + "] TJ"
        } else {
            body = try emit(run.operand) + " Tj"
        }
        var data = source
        data.replaceSubrange(run.bytes, with: ("\n" + body + "\n").utf8)
        return data
    }
}

extension PDFEditingDocument {
    func indexed(_ doc: CGPDFDocument, _ number: Int) throws -> (CorrectionIndex, [ReadingGlyph]) {
        guard doc.allowsCopying, (1...doc.numberOfPages).contains(number), let page = doc.page(at: number) else {
            throw PDFUnsupported("body page")
        }
        let index = CorrectionIndex()
        let engine = try PageProgram.interpret(page, PageGeometry(page), PageFontCache(), nil,
                                               reading: true, corrections: index)
        return (index, engine.records)
    }

    public func bodyRuns(page: Int) throws -> [PDFBodyRun] {
        let doc = try Self.open(data)
        let (index, glyphs) = try indexed(doc, page)
        return index.runs.enumerated().map { id, run in
            let range = run.start..<(run.start + run.codes.count)
            var box = CGRect.null
            for glyph in glyphs[range] {
                for point in glyph.quad.points { box = box.union(CGRect(origin: point, size: .zero)) }
            }
            return PDFBodyRun(id: id, text: String(run.characters), bounds: box, page: page, revision: revision)
        }
    }

    public func correct(_ target: PDFBodyRun, text: String) throws {
        guard calculation == nil else { throw PDFUnsupported("calculated form") }
        guard target.revision == revision, text != target.text, text.utf8.count <= 4096 else {
            throw PDFUnsupported("unchanged or stale body text")
        }
        let store = try PDFObjectStore(data)
        let doc = try Self.open(data)
        let (index, before) = try indexed(doc, target.page)
        guard doc.numberOfPages == store.pages.count, index.runs.indices.contains(target.id) else {
            throw PDFUnsupported("body target")
        }
        let run = index.runs[target.id]
        let content = try index.replacing(run, with: text)
        let id = try store.allocate()
        var stream = Data("<< /Length \(content.count) >>\nstream\n".utf8)
        stream.append(content)
        stream.append(Data("\nendstream".utf8))
        try store.replace(id, with: stream)
        let page = store.pages[target.page - 1]
        let fields = try require(store.object(page).dictionary)
        try store.replace(page, with: PDFObjectStore.encode(fields, replacing: ["Contents": Data(id.token.utf8)]))
        let candidate = try store.export()
        let reopened = try Self.open(candidate)
        let (_, after) = try indexed(reopened, target.page)
        let expected = Array(text).map(String.init)
        guard try PDFObjectStore(candidate).pages == store.pages, reopened.numberOfPages == doc.numberOfPages,
            before.count == after.count else { throw PDFUnsupported("reopen corrected page") }
        for i in before.indices {
            let pos = i - run.start
            let value = expected.indices.contains(pos) ? expected[pos] : before[i].text
            guard after[i].text == value, before[i].quad == after[i].quad else {
                throw PDFUnsupported("correction changed placement")
            }
        }
        try publish(candidate)
    }
}
