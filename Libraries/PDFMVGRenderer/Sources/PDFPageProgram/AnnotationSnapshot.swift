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

/// Bind an imported mark to its original Annots slot, including unnamed entries.
/// A nil identifier removes the mark. Other keys and authored AP streams survive.
public struct PDFNativeSnapshot: Sendable {
    public struct LinkedAnnotation: Error {}
    public struct UnsupportedText: Error {}
    let page: Int
    let original: PDFCatalogAnnotation
    let identifier: String?
    let delta: CGSize
    let comment: String?
    let author: String?
    let modified: Date?

    public init(page: Int, original: PDFCatalogAnnotation, identifier: String?, delta: CGSize = .zero,
                comment: String? = nil, author: String? = nil, modified: Date? = nil) {
        self.page = page
        self.original = original
        self.identifier = identifier
        self.delta = delta
        self.comment = comment
        self.author = author
        self.modified = modified
    }

    func validate(_ item: Dict) throws {
        let flags = try has(item, "F") ? integer(item, "F") : 0
        let rect = try numbers(list(item, "Rect"), 4)
        let box = CGRect(x: rect[0], y: rect[1], width: rect[2] - rect[0], height: rect[3] - rect[1]).standardized
        guard name(item, "Subtype") == original.subtype, PDFCatalogSource.snapshotSubtypes.contains(original.subtype),
              original.flags == flags, flags & (64 | 128 | 512) == 0,
              !has(item, "A"), !has(item, "AA"),
              string(item, "NM") == original.name, box == original.bounds,
              (string(item, "Contents") ?? "") == original.contents
        else { throw PDFUnsupported("native snapshot mismatch") }
        if ["Popup", "IRT", "Parent", "StructParent"].contains(where: { has(item, $0) }) {
            throw LinkedAnnotation()
        }
    }

    func update(_ fields: PDFDictionary, in store: PDFObjectStore, crop: CGRect, appearance: Data?) throws -> Data {
        let id = try require(identifier)
        var patch = try ["NM": Data(stringToken(id).utf8)]
        if let appearance { patch["AP"] = appearance }
        if let comment { patch["Contents"] = try Data(stringToken(comment).utf8) }
        if let author { patch["T"] = try Data(stringToken(author).utf8) }
        if let modified { patch["M"] = Data("(\(snapshotDate(modified)))".utf8) }
        let body: Data
        if delta == .zero {
            body = try PDFObjectStore.encode(fields, replacing: patch)
        } else {
            body = try store.movedAnnotation(fields, by: delta,
                pageToUser: CGAffineTransform(translationX: crop.minX, y: crop.minY),
                size: crop.size, appearance: nil, metadata: patch)
        }
        // Isolate this occurrence if the source object was shared by multiple pages.
        let ref = try store.allocate()
        try store.replace(ref, with: body)
        return Data(ref.token.utf8)
    }
}

extension PDFEditingDocument {
    /// Replace only the named entries owned by a previous snapshot. Other annotations
    /// and pending cloud records stay attached to their original objects.
    public static func snapshotting(_ data: Data, removing: [String: Int],
                                    adding: [PDFSnapshotAnnotation], native edits: [PDFNativeSnapshot] = [],
                                    reviews: [String: PDFCatalogAnnotation.Review]? = nil) throws -> Data {
        let doc = try open(data)
        guard try PDFCatalogInspection(doc).allowsEditing else { throw PDFReadOnly() }
        let store = try PDFObjectStore(data)
        guard doc.numberOfPages == store.pages.count, adding.count <= 50_000,
              edits.count <= 50_000, removing.count <= 50_000 else { throw PDFUnsupported("snapshot size") }
        var added = Set<String>()
        for mark in adding {
            guard !mark.name.isEmpty, mark.name.utf8.count <= 128, added.insert(mark.name).inserted,
                  mark.author.utf8.count <= 1024, (1...doc.numberOfPages).contains(mark.page) else { throw PDFUnsupported("snapshot identity") }
        }
        var nativeByPage = [Int: [Int: PDFNativeSnapshot]]()
        for edit in edits {
            guard (1...doc.numberOfPages).contains(edit.page),
                  nativeByPage[edit.page, default: [:]].updateValue(edit, forKey: edit.original.index) == nil else {
                throw PDFUnsupported("duplicate native annotation or invalid page")
            }
            if let id = edit.identifier {
                guard !id.isEmpty, id.utf8.count <= 128, added.insert(id).inserted, removing[id] == nil else {
                    throw PDFUnsupported("native annotation identity")
                }
            }
        }
        var replacements = [Int: [Int: PDFNativeSnapshot]]()
        let groups = Dictionary(grouping: adding, by: \.page)
        var removed = Set<String>()
        var counts = [Int: Int]()
        var replyCounts = [Int: Int]()
        for n in 1...doc.numberOfPages {
            try Task.checkCancellation()
            let page = try require(doc.page(at: n)?.dictionary)
            let native = list(page, "Annots")
            let count = native.map(CGPDFArrayGetCount) ?? 0
            let changes = nativeByPage[n] ?? [:]
            guard changes.keys.allSatisfy({ (0..<count).contains($0) }) else { throw PDFUnsupported("native index") }
            // Review replies form a chain rooted at a mark. Replace the entire
            // chain only for marks owned by this snapshot, never other comments.
            let parents = reviews == nil ? [:] : PDFCatalogAnnotation.reviewReplies(in: page).parents
            var relatedItems = Set<CGPDFDictionaryRef>()
            var touched = Set<CGPDFDictionaryRef>()
            var discard = Set<Int>()
            for i in 0..<count {
                if i.isMultiple(of: 256) { try Task.checkCancellation() }
                var item: Dict?
                guard let native, CGPDFArrayGetDictionary(native, i, &item), let item else {
                    throw PDFUnsupported("snapshot dictionary")
                }
                if let parent = parents[i] {
                    var root: Dict?
                    guard CGPDFArrayGetDictionary(native, parent, &root), let root else {
                        throw PDFUnsupported("review target")
                    }
                    if changes[parent] != nil || string(root, "NM").flatMap({ removing[$0] }) == n {
                        let flags = try has(item, "F") ? integer(item, "F") : 0
                        guard flags & (64 | 128 | 512) == 0,
                              !["A", "AA", "Popup", "StructParent"].contains(where: { has(item, $0) }) else {
                            throw PDFNativeSnapshot.LinkedAnnotation()
                        }
                        discard.insert(i)
                        touched.insert(item)
                        continue
                    }
                }
                for key in ["IRT", "Parent"] {
                    if let related = dict(item, key) {
                        relatedItems.insert(related)
                        if let name = string(related, "NM", limit: 1024), removing[name] != nil {
                            throw PDFUnsupported("linked annotation")
                        }
                    }
                }
                if let edit = changes[i] {
                    try edit.validate(item)
                    touched.insert(item)
                    if edit.identifier == nil { discard.insert(i) }
                    continue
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
            guard touched.isDisjoint(with: relatedItems) else { throw PDFNativeSnapshot.LinkedAnnotation() }
            if discard.isEmpty && incoming.isEmpty && changes.isEmpty { continue }
            let id = store.pages[n - 1]
            let fields = try require(store.object(id).dictionary)
            let old = try fields["Annots"].map { try require(store.resolve($0).array) } ?? []
            let total = count - discard.count + incoming.count
            guard old.count == count, total <= 4096 else { throw PDFUnsupported("snapshot page") }
            let crop = try PageGeometry(require(doc.page(at: n))).userBounds
            var array = Data("[".utf8)
            let writer = AnnotationWriter(store: store, page: id, map: .identity)
            var replies = [Data]()
            func appendMark(_ token: Data, name: String) throws {
                array.append(token)
                guard let review = reviews?[name] else { return }
                let ref = try store.allocate()
                let state = review.completed ? "Completed" : "None"
                var fields = "<< /Type /Annot /Subtype /Text /P \(id.token) /Rect [0 0 1 1] /F 26"
                fields += " /IRT \(String(decoding: token, as: UTF8.self)) /StateModel (Review) /State (\(state))"
                if let author = review.author { fields += try " /T \(stringToken(author))" }
                if let date = review.date { fields += " /M (\(snapshotDate(date)))" }
                try store.replace(ref, with: Data((fields + " >>").utf8))
                replies.append(Data(ref.token.utf8))
            }
            var kept = 0
            for (i, entry) in old.enumerated() where !discard.contains(i) {
                guard entry.raw.count <= (32 << 20) - array.count else { throw PDFUnsupported("annotation budget") }
                if let edit = changes[i] {
                    var appearance: Data?
                    if edit.original.subtype == "FreeText", let text = edit.comment, text != edit.original.contents {
                        var item: Dict?
                        guard let native, CGPDFArrayGetDictionary(native, i, &item), let item,
                              !has(item, "SynomancerText") || has(item, "SynomancerTextStyle")
                        else { throw PDFNativeSnapshot.UnsupportedText() }
                        do { appearance = try writer.updatedText(item, text: text) }
                        catch is PDFUnsupported { throw PDFNativeSnapshot.UnsupportedText() }
                    }
                    try appendMark(edit.update(store.dictionary(entry), in: store, crop: crop, appearance: appearance),
                                   name: require(edit.identifier))
                    replacements[n, default: [:]][kept] = edit
                } else {
                    array.append(entry.raw)
                }
                kept += 1
                array.append(32)
            }
            for mark in incoming {
                try Task.checkCancellation()
                try appendMark(writer.make(mark.action, snapshot: mark, crop: crop), name: mark.name)
                array.append(32)
            }
            guard total + replies.count <= 4096 else { throw PDFUnsupported("review budget") }
            for reply in replies { array.append(reply); array.append(32) }
            array.append(93)
            try store.replace(id, with: PDFObjectStore.encode(fields, replacing: ["Annots": array]))
            counts[n] = total + replies.count
            replyCounts[n] = replies.count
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
            for (offset, edit) in replacements[n] ?? [:] {
                var entry: Dict?
                guard CGPDFArrayGetDictionary(list, offset, &entry), let entry,
                      string(entry, "NM") == edit.identifier, name(entry, "Subtype") == edit.original.subtype,
                      (string(entry, "Contents") ?? "") == (edit.comment ?? edit.original.contents),
                      string(entry, "T", limit: 1024) == (edit.author ?? edit.original.author) else {
                    throw PDFUnsupported("native snapshot reopen")
                }
            }
            let incoming = groups[n] ?? []
            for (offset, mark) in incoming.enumerated() {
                var item: Dict?
                guard CGPDFArrayGetDictionary(list, total - (replyCounts[n] ?? 0) - incoming.count + offset, &item), let item,
                      string(item, "NM") == mark.name, string(item, "T") == mark.author,
                      (string(item, "Contents") ?? "") == mark.contents, dict(item, "AP") != nil else {
                    throw PDFUnsupported("snapshot reopen")
                }
            }
        }
        return result
    }
}
