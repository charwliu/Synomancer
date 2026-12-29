import CoreGraphics
import Foundation
import PDFCatalogCore
import PDFObjectStore

/// One occurrence in the page stream. A Form includes all its nested drawings.
public struct PDFPageObject: Identifiable, Sendable {
    public enum Kind: Equatable, Sendable {
        case text(String)
        case image
        case form
    }

    public let id: Int
    public let kind: Kind
    public let bounds: CGRect
    fileprivate let page: Int
    fileprivate let revision: UUID
}

final class MovementIndex {
    struct VerticalPosition {
        let before, after, line: CGAffineTransform
    }

    struct Item {
        let bytes: Range<Int>
        // The interpreter supplies this only after validating a complete,
        // single-operator SynomancerText span against the decoded glyphs.
        var mirror: Range<Int>?
        let glyphs: Range<Int>
        let matrix: CGAffineTransform
        let bounds: CGRect
        let kind: PDFPageObject.Kind
        let advance: CGFloat
        let rise: CGFloat
        let vertical: VerticalPosition?
        let quote: QuotedText?

        // The TJ displacement is scaled by font size. Six decimals can place
        // an integral device coordinate just below a raster phase boundary.
        private func coordinate(_ number: CGFloat) throws -> String {
            guard number.isFinite, abs(number) < 1e7 else { throw PDFUnsupported("object offset") }
            return String(format: "%.12f", Double(number))
        }

        func wrap(_ offset: CGSize) throws -> (String, String) {
            let t = matrix
            guard abs(t.a * t.d - t.b * t.c) > 1e-12 else { throw PDFUnsupported("object matrix") }
            let inverse = t.inverted()
            let x = offset.width * inverse.a + offset.height * inverse.c
            let y = offset.width * inverse.b + offset.height * inverse.d
            if case .text = kind {
                if let vertical {
                    // Tm changes both text matrices. Restore the original line, then
                    // use a vertical TJ adjustment to recover the post-show cursor.
                    func set(_ m: CGAffineTransform) throws -> String {
                        try [m.a, m.b, m.c, m.d, m.tx, m.ty].map(coordinate).joined(separator: " ") + " Tm"
                    }
                    let cursor = vertical.after.concatenating(vertical.line.inverted())
                    guard abs(cursor.tx) < 0.000001 else { throw PDFUnsupported("mixed-axis text cursor") }
                    let shifted = vertical.before.translatedBy(x: x, y: y)
                    let restore = try coordinate(-1000 * cursor.ty / advance)
                    return try ("\n\(set(shifted))\n", "\n\(set(vertical.line)) [\(restore)] TJ\n")
                }
                // TJ advances the current text position without changing the line
                // matrix. Undo the extra advance and restore the previous rise.
                let shift = -1000 * x / advance
                return try ("\n\(coordinate(rise + y)) Ts [\(coordinate(shift))] TJ\n",
                            "\n[\(coordinate(-shift))] TJ \(coordinate(rise)) Ts\n")
            }
            return try ("\nq 1 0 0 1 \(coordinate(x)) \(coordinate(y)) cm\n", "\nQ\n")
        }
    }
    var source = Data()
    var items = [Item]()

    func includeMirror(_ span: Range<Int>, glyphs: Range<Int>) throws {
        guard let last = items.indices.last, items[last].glyphs == glyphs,
              case .text = items[last].kind, span.lowerBound < items[last].bytes.lowerBound,
              span.upperBound > items[last].bytes.upperBound else {
            throw PDFUnsupported("mismatched text span")
        }
        items[last].mirror = span
    }

    func add(bytes: Range<Int>, glyphs: Range<Int>, matrix: CGAffineTransform, bounds: CGRect,
             kind: PDFPageObject.Kind, advance: CGFloat = 0, rise: CGFloat = 0,
             vertical: VerticalPosition? = nil, quote: QuotedText? = nil) {
        items.append(Item(bytes: bytes, glyphs: glyphs, matrix: matrix, bounds: bounds,
                          kind: kind, advance: advance, rise: rise, vertical: vertical, quote: quote))
    }
}

extension PDFEditingDocument {
    private func movableContent(_ doc: CGPDFDocument, _ page: Int) throws -> (MovementIndex, [ReadingGlyph], CGRect) {
        guard doc.allowsCopying, (1...doc.numberOfPages).contains(page), let raw = doc.page(at: page) else {
            throw PDFUnsupported("object page")
        }
        let geometry = try PageGeometry(raw)
        let index = MovementIndex()
        let engine = try PageProgram.interpret(raw, geometry, PageFontCache(), nil, reading: true, movement: index)
        return (index, engine.records, CGRect(origin: .zero, size: geometry.size))
    }

    public func pageObjects(page: Int) throws -> [PDFPageObject] {
        let (index, _, frame) = try movableContent(Self.open(data), page)
        return index.items.enumerated().compactMap { id, item in
            guard !item.bounds.isEmpty, frame.intersects(item.bounds) else { return nil }
            return PDFPageObject(id: id, kind: item.kind, bounds: item.bounds, page: page, revision: revision)
        }
    }

    /// Translate selected occurrences together in displayed page points, positive y down.
    public func moveObjects(_ objects: [PDFPageObject], by offset: CGSize) throws {
        guard let page = objects.first?.page, objects.count <= 4096, formInputs == nil,
              offset != .zero, offset.width.isFinite, offset.height.isFinite,
              objects.allSatisfy({ $0.revision == revision && $0.page == page })
        else { throw PDFUnsupported("stale or invalid object selection") }
        let ids = Set(objects.map(\.id))
        let doc = try Self.open(data)
        guard try PDFCatalogInspection(doc).allowsEditing else { throw PDFReadOnly() }
        let (index, before, frame) = try movableContent(doc, page)
        guard ids.count == objects.count, ids.allSatisfy(index.items.indices.contains) else {
            throw PDFUnsupported("invalid object index")
        }
        var moved = IndexSet()
        var result = Data()
        var cursor = 0
        for id in ids.sorted() {
            try Task.checkCancellation()
            let item = index.items[id]
            let box = item.bounds.offsetBy(dx: offset.width, dy: offset.height)
            let extent = item.mirror ?? item.bytes
            guard frame.intersects(box), extent.lowerBound >= cursor else {
                throw PDFUnsupported("object outside page or overlapping operators")
            }
            let (prefix, suffix) = try item.wrap(offset)
            result.append(index.source[cursor..<extent.lowerBound])
            item.quote?.appendState(to: &result, source: index.source)
            // Keep positioning outside BDC/EMC so the next edit can still
            // verify and replace the single text command inside the span.
            result.append(contentsOf: prefix.utf8)
            result.append(index.source[extent.lowerBound..<item.bytes.lowerBound])
            if let quote = item.quote {
                // Apply the translation after T* so the new line cannot reset it.
                result.append(index.source[quote.stringStart..<(item.bytes.upperBound - 1)])
                result.append(contentsOf: " Tj".utf8)
            } else {
                result.append(index.source[item.bytes])
            }
            result.append(index.source[item.bytes.upperBound..<extent.upperBound])
            result.append(contentsOf: suffix.utf8)
            cursor = extent.upperBound
            moved.insert(integersIn: item.glyphs)
        }
        result.append(index.source[cursor...])
        let store = try PDFObjectStore(data)
        guard store.pages.count == doc.numberOfPages else { throw PDFUnsupported("page count") }
        let candidate = try store.replacingPageStream(page, content: result)
        let reopened = try Self.open(candidate)
        let (proof, after, newFrame) = try movableContent(reopened, page)
        guard newFrame == frame, reopened.numberOfPages == doc.numberOfPages,
              try PDFObjectStore(candidate).pages == store.pages, proof.items.count == index.items.count,
              before.count == after.count else { throw PDFUnsupported("object edit verification") }
        func matches(_ point: CGPoint, _ actual: CGPoint, _ selected: Bool) -> Bool {
            let delta = selected ? offset : .zero
            return abs(point.x + delta.width - actual.x) < 0.001 && abs(point.y + delta.height - actual.y) < 0.001
        }
        for (id, old) in index.items.enumerated() {
            let new = proof.items[id]
            guard old.kind == new.kind, old.glyphs == new.glyphs,
                  (old.mirror == nil) == (new.mirror == nil),
                  matches(old.bounds.origin, new.bounds.origin, ids.contains(id)),
                  abs(old.bounds.width - new.bounds.width) < 0.001,
                  abs(old.bounds.height - new.bounds.height) < 0.001 else { throw PDFUnsupported("object placement") }
        }
        for i in before.indices {
            guard before[i].text == after[i].text,
                  zip(before[i].quad.points, after[i].quad.points).allSatisfy({ matches($0, $1, moved.contains(i)) })
            else { throw PDFUnsupported("moved text changed") }
        }
        try publish(candidate)
    }
}

extension PDFObjectStore {
    func replacingPageStream(_ number: Int, content: Data, patch: [String: Data] = [:]) throws -> Data {
        guard (1...pages.count).contains(number), content.count <= 32 << 20 else {
            throw PDFUnsupported("page stream bounds")
        }
        let ref = pages[number - 1]
        let fields = try require(object(ref).dictionary)
        let stream = try allocate()
        var body = Data("<< /Length \(content.count) >>\nstream\n".utf8)
        body.append(content)
        body.append(Data("\nendstream".utf8))
        try replace(stream, with: body)
        var changes = patch
        changes["Contents"] = Data(stream.token.utf8)
        try replace(ref, with: PDFObjectStore.encode(fields, replacing: changes))
        return try export()
    }
}
