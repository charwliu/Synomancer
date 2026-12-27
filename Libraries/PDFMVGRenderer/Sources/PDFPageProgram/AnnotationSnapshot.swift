import CoreGraphics
import Foundation
import PDFCatalogCore
import PDFObjectStore

/// Library snapshots use one-based page numbers and original PDF user coordinates.
public struct PDFSnapshotAnnotation: Sendable {
    let page: Int
    let name: String
    let bounds: CGRect
    let contents: String
    let author: String
    let modified: Date?
    let opacity: CGFloat
    let action: PDFPageEdit
    let drawing: PDFSnapshotDrawing?

    public init(page: Int, name: String, bounds: CGRect, contents: String, author: String,
                modified: Date?, opacity: CGFloat, action: PDFPageEdit) {
        self.init(page: page, name: name, bounds: bounds, contents: contents, author: author,
                  modified: modified, opacity: opacity, action: action, drawing: nil)
    }

    public init(page: Int, name: String, bounds: CGRect, contents: String, author: String,
                modified: Date?, opacity: CGFloat, drawing: PDFSnapshotDrawing) {
        self.init(page: page, name: name, bounds: bounds, contents: contents, author: author,
                  modified: modified, opacity: opacity, action: drawing.action, drawing: drawing)
    }

    private init(page: Int, name: String, bounds: CGRect, contents: String, author: String,
                 modified: Date?, opacity: CGFloat, action: PDFPageEdit, drawing: PDFSnapshotDrawing?) {
        self.page = page
        self.name = name
        self.bounds = bounds
        self.contents = contents
        self.author = author
        self.modified = modified
        self.opacity = opacity
        self.action = action
        self.drawing = drawing
    }

    /// QuadPoints in a PDF are ordered top left, top right, bottom left, bottom right.
    public static func markup(_ style: PDFMarkupStyle, points: [CGPoint], color: PDFInkColor) throws -> PDFPageEdit {
        guard (4...32768).contains(points.count), points.count.isMultiple(of: 4) else {
            throw PDFUnsupported("snapshot quads")
        }
        let quads = stride(from: 0, to: points.count, by: 4).map { i in
            PDFTextQuad(topLeft: points[i], topRight: points[i + 1], bottomRight: points[i + 3],
                        bottomLeft: points[i + 2], visible: true)
        }
        return .markup(style, quads: quads, color: color)
    }
}

func snapshotDate(_ date: Date) -> String {
    let formatter = DateFormatter()
    formatter.locale = Locale(identifier: "en_US_POSIX")
    formatter.timeZone = TimeZone(secondsFromGMT: 0)
    formatter.dateFormat = "'D:'yyyyMMddHHmmss'Z'"
    return formatter.string(from: date)
}

extension PDFEditingDocument {
    /// Replace only the named entries owned by a previous snapshot. Other annotations
    /// and pending cloud records stay attached to their original objects.
    public static func snapshotting(_ data: Data, removing: [String: Int],
                                    adding: [PDFSnapshotAnnotation]) throws -> Data {
        let doc = try open(data)
        guard try PDFCatalogInspection(doc).allowsEditing else { throw PDFReadOnly() }
        let store = try PDFObjectStore(data)
        guard doc.numberOfPages == store.pages.count, adding.count <= 50_000,
              removing.count <= 50_000 else { throw PDFUnsupported("snapshot size") }
        var added = Set<String>()
        for mark in adding {
            guard !mark.name.isEmpty, mark.name.utf8.count <= 128, added.insert(mark.name).inserted,
                  mark.author.utf8.count <= 1024, (1...doc.numberOfPages).contains(mark.page) else { throw PDFUnsupported("snapshot identity") }
        }
        let groups = Dictionary(grouping: adding, by: \.page)
        var removed = Set<String>()
        var counts = [Int: Int]()
        for n in 1...doc.numberOfPages {
            try Task.checkCancellation()
            let page = try require(doc.page(at: n)?.dictionary)
            let native = list(page, "Annots")
            let count = native.map(CGPDFArrayGetCount) ?? 0
            var discard = Set<Int>()
            for i in 0..<count {
                if i.isMultiple(of: 256) { try Task.checkCancellation() }
                var item: Dict?
                guard let native, CGPDFArrayGetDictionary(native, i, &item), let item else {
                    throw PDFUnsupported("snapshot dictionary")
                }
                for key in ["IRT", "Parent"] {
                    if let related = dict(item, key), let name = string(related, "NM", limit: 1024),
                       removing[name] != nil { throw PDFUnsupported("linked annotation") }
                }
                guard let id = string(item, "NM", limit: 1024) else { continue }
                if let expected = removing[id] {
                    let flags = try has(item, "F") ? integer(item, "F") : 0
                    guard n == expected, removed.insert(id).inserted, flags & (64 | 128 | 512) == 0,
                          let kind = name(item, "Subtype"), PDFCatalogSource.snapshotSubtypes.contains(kind),
                          !has(item, "Popup"), !has(item, "IRT"), !has(item, "StructParent") else {
                        throw PDFUnsupported("snapshot mismatch")
                    }
                    discard.insert(i)
                } else if added.contains(id) {
                    throw PDFUnsupported("snapshot collision")
                }
            }
            let incoming = groups[n] ?? []
            if discard.isEmpty && incoming.isEmpty { continue }
            let id = store.pages[n - 1]
            let fields = try require(store.object(id).dictionary)
            let old = try fields["Annots"].map { try require(store.resolve($0).array) } ?? []
            let total = count - discard.count + incoming.count
            guard old.count == count, total <= 4096 else { throw PDFUnsupported("snapshot page") }
            var array = Data("[".utf8)
            for (i, entry) in old.enumerated() where !discard.contains(i) {
                guard entry.raw.count <= (32 << 20) - array.count else { throw PDFUnsupported("annotation budget") }
                array.append(entry.raw)
                array.append(32)
            }
            let writer = AnnotationWriter(store: store, page: id, map: .identity)
            let crop = try PageGeometry(require(doc.page(at: n))).userBounds
            for mark in incoming {
                try Task.checkCancellation()
                array.append(try writer.make(mark.action, snapshot: mark, crop: crop))
                array.append(32)
            }
            array.append(93)
            try store.replace(id, with: PDFObjectStore.encode(fields, replacing: ["Annots": array]))
            counts[n] = total
        }
        guard removed.count == removing.count else { throw PDFUnsupported("missing snapshot") }
        let result = try store.export()
        let reopened = try open(result)
        guard reopened.numberOfPages == doc.numberOfPages, try PDFObjectStore(result).pages == store.pages else {
            throw PDFUnsupported("snapshot page tree")
        }
        for (n, total) in counts {
            try Task.checkCancellation()
            let list = try require(list(require(reopened.page(at: n)?.dictionary), "Annots"))
            guard CGPDFArrayGetCount(list) == total else { throw PDFUnsupported("snapshot count") }
            let incoming = groups[n] ?? []
            for (offset, mark) in incoming.enumerated() {
                var item: Dict?
                guard CGPDFArrayGetDictionary(list, total - incoming.count + offset, &item), let item,
                      string(item, "NM") == mark.name, string(item, "T") == mark.author,
                      (string(item, "Contents") ?? "") == mark.contents, dict(item, "AP") != nil else {
                    throw PDFUnsupported("snapshot reopen")
                }
            }
        }
        return result
    }
}
