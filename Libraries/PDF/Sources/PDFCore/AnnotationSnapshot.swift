import CoreGraphics
import GraphicsCore
import Foundation
import PDFObjectStore

/// Library snapshots use one-based page numbers and original PDF user coordinates.
public struct PDFSnapshotAnnotation: Sendable {
    let page: Int
    let name: String
    let bounds: CGRect
    let contents: String
    let author: String
    let modified: Date?
    let opacity: Double
    let action: PDFPageEdit
    let drawing: PDFSnapshotDrawing?
    var pen: PDFAnnotationStroke?
    var cornerRadius: Double = 0
    var stroke: AnnotationStroke?
    var replaceBorder = false
    var popup: PopupWindow?
    var openNote = false
    var stampToken: String?
    var stampBorder: AnnotationStroke?
    var authoredStamp = false
    var importedStamp: PDFImportedAppearance?
    // Direct PDFDocument edits use a private identity. An explicit /NM can
    // repeat in the file, but never participates in library reconciliation.
    var explicitName: String?
    var storedName: String { explicitName ?? name }
    var defaultAppearance: String?
    var defaultStyle: StyledText.DefaultStyle = .automatic
    var legacyKeys = [String: String]()
    var signatureFont: String?
    @_spi(PDFRendering) public mutating func setTypedSignatureFont(_ font: String?) throws {
        if let font, font.utf8.count > 128 || font.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) {
            throw PDFUnsupported("signature font name")
        }
        signatureFont = font
        authoredStamp = true
    }
    /// Handwritten appearance only. Unrelated to a cryptographic signature field.
    public var isHandwrittenSignature = false
    var annotationFlags = 4
    var omitAuthor = false
    public var appearance: PDFAnnotationAppearance?
    public var penStyle: PDFPenStyle?
    public var underlineStyle: PDFUnderlineStyle?
    var noteStyle: PDFNoteStyle?
    public var noteIcon: PDFTextAnnotationIconType = .note
    var lineEnds: (PDFLineStyle, PDFLineStyle)?
    var emptyLineInterior = false
    var interior: (rgb: String, alpha: Double)?
    var replaceInterior = false
    var keepStrokeColor = false

    public init(page: Int, name: String, bounds: CGRect, contents: String, author: String,
                modified: Date?, opacity: Double, action: PDFPageEdit) {
        self.init(page: page, name: name, bounds: bounds, contents: contents, author: author,
                  modified: modified, opacity: opacity, action: action, drawing: nil)
    }

    public init(page: Int, name: String, bounds: CGRect, contents: String, author: String,
                modified: Date?, opacity: Double, drawing: PDFSnapshotDrawing) {
        self.init(page: page, name: name, bounds: bounds, contents: contents, author: author,
                  modified: modified, opacity: opacity, action: drawing.action, drawing: drawing)
    }

    private init(page: Int, name: String, bounds: CGRect, contents: String, author: String,
                 modified: Date?, opacity: Double, action: PDFPageEdit, drawing: PDFSnapshotDrawing?) {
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
    let redraw: PDFSnapshotAnnotation?
    let stampBounds: CGRect?

    public init(page: Int, original: PDFCatalogAnnotation, identifier: String?, delta: CGSize = .zero,
                comment: String? = nil, author: String? = nil, modified: Date? = nil,
                stampBounds: CGRect? = nil) {
        self.stampBounds = stampBounds
        self.redraw = nil
        self.page = page
        self.original = original
        self.identifier = identifier
        self.delta = delta
        self.comment = comment
        self.author = author
        self.modified = modified
    }

    /// Keep the annotation reference so popups and replies still target it.
    public init(original: PDFCatalogAnnotation, redrawing mark: PDFSnapshotAnnotation) {
        self.page = mark.page
        self.original = original
        self.identifier = mark.storedName
        self.delta = .zero
        self.comment = mark.contents
        self.author = mark.omitAuthor ? nil : mark.author
        self.modified = mark.modified
        self.redraw = mark
        self.stampBounds = nil
    }

    func validate(_ item: ResourceDict) throws {
        if let stampBounds {
            guard original.subtype == "Stamp", delta == .zero, identifier != nil,
                  !stampBounds.isEmpty, !stampBounds.isInfinite, dict(item, "AP") != nil else {
                throw PDFUnsupported("stamp resize")
            }
        }
        let flags = try has(item, "F") ? integer(item, "F") : 0
        let rect = try numbers(list(item, "Rect"), 4)
        let box = CGRect(x: rect[0], y: rect[1], width: rect[2] - rect[0], height: rect[3] - rect[1]).standardized
        guard name(item, "Subtype") == original.subtype, PDFCatalogAnnotation.snapshotSubtypes.contains(original.subtype),
              original.flags == flags, flags & (64 | 128 | 512) == 0,
              !has(item, "A"), !has(item, "AA"),
              string(item, "NM") == original.name, box == original.bounds,
              (string(item, "Contents") ?? "") == original.contents
        else { throw PDFUnsupported("native snapshot mismatch") }
        if ["Parent", "StructParent"].contains(where: { has(item, $0) }) {
            throw LinkedAnnotation()
        }
    }

    func update(_ fields: PDFDictionary, ref: PDFObjectReference, in store: PDFObjectStore, crop: Rect2D, appearance: Data?) throws -> Data {
        let id = try require(identifier)
        if original.subtype == "Stamp" { try store.repairStampFonts(fields) }
        var patch = try ["NM": Data(stringToken(id).utf8)]
        if let rect = stampBounds {
            let box = try "[\(pointString(rect.origin)) \(pointString(CGPoint(x: rect.maxX, y: rect.maxY)))]"
            patch["Rect"] = Data(box.utf8)
        }
        if let appearance { patch["AP"] = appearance }
        if let comment { patch["Contents"] = try Data(stringToken(comment).utf8) }
        if let author { patch["T"] = try Data(stringToken(author).utf8) }
        if let modified { patch["M"] = Data("(\(snapshotDate(modified)))".utf8) }
        let body: Data
        if delta == .zero {
            body = try PDFObjectStore.encode(fields, replacing: patch)
        } else {
            body = try store.movedAnnotation(fields, by: Size2D(delta),
                pageToUser: Affine2D(translationX: crop.minX, y: crop.minY),
                size: crop.size, appearance: nil, metadata: patch)
        }
        try store.replace(ref, with: body)
        return Data(ref.token.utf8)
    }
}

extension PDFSnapshotAnnotation {
    /// Keep the native appearance and its dependencies without keeping an editable page alive.
    @_spi(PDFRendering) public func standaloneAppearance() throws -> PDFAnnotationAppearance {
        .imported(PDFImportedAppearance(source: try standaloneData(), page: 0, index: 0))
    }

    /// Render the same appearance used for save, on transparent paper.
    @_spi(PDFRendering) public func rasterAppearance(width: Int, height: Int) throws -> RasterPixels {
        let page = try standalonePage()
        return try PDFPageRaster.snapshot(page, geometry: PageGeometry(page), annotations: .single(0),
                                          width: width, height: height, opaque: false)
    }

    @_spi(PDFRendering) public func standalonePage() throws -> PDFPageRef {
        let document = try PDFDocumentRef(data: standaloneData())
        return try require(document.page(at: 1))
    }

    private func standaloneData() throws -> Data {
        guard page == 1 else { throw PDFUnsupported("standalone annotation page") }
        let output = try PDFOutput()
        try output.drawPage(in: try PDFGeometry.rect(bounds)) { _ in }
        return try PDFEditingDocument.snapshotting(output.finish(), removing: [:], adding: [self])
    }
}

extension PDFEditingDocument {
    /// Replace only the named entries owned by a previous snapshot. Other annotations
    /// and pending cloud records stay attached to their original objects.
    public static func snapshotting(_ data: Data, removing: [String: Int],
                                    adding: [PDFSnapshotAnnotation], native edits: [PDFNativeSnapshot] = [],
                                    reviews: [String: PDFCatalogAnnotation.Review]? = nil,
                                    reviewHistories: [String: [PDFCatalogAnnotation.Review]]? = nil,
                                    detachReplies: Bool = false,
                                    stampSource: (data: Data, entries: [String: (page: Int, index: Int)])? = nil) throws -> Data {
        let doc = try editableReference(data)
        let store = try PDFObjectStore(data)
        guard doc.numberOfPages == store.pages.count, adding.count <= 50_000,
              edits.count <= 50_000, removing.count <= 50_000 else { throw PDFUnsupported("snapshot size") }
        var added = Set<String>()
        for mark in adding {
            guard !mark.name.isEmpty, mark.name.utf8.count <= 128, added.insert(mark.name).inserted,
                  mark.author.utf8.count <= 1024, (1...doc.numberOfPages).contains(mark.page) else { throw PDFUnsupported("snapshot identity") }
        }
        var artwork = [String: [String: Data]]()
        if let stampSource {
            guard Set(stampSource.entries.keys).isSubset(of: added) else { throw PDFReadOnly() }
            _ = try editableReference(stampSource.data)
            artwork = try store.stampArtwork(from: PDFObjectStore(stampSource.data), entries: stampSource.entries)
        }
        var nativeByPage = [Int: [Int: PDFNativeSnapshot]]()
        for edit in edits {
            guard (1...doc.numberOfPages).contains(edit.page),
                  nativeByPage[edit.page, default: [:]].updateValue(edit, forKey: edit.original.index) == nil else {
                throw PDFUnsupported("duplicate native annotation or invalid page")
            }
            if let id = edit.identifier {
                guard !id.isEmpty, id.utf8.count <= 128, added.insert(id).inserted, removing[id] == nil,
                      (edit.redraw?.author.utf8.count ?? 0) <= 1024 else {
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
            let native = list(.stored(page), "Annots")
            let count = native.map(resourceCount) ?? 0
            let changes = nativeByPage[n] ?? [:]
            guard changes.keys.allSatisfy({ (0..<count).contains($0) }) else { throw PDFUnsupported("native index") }
            // Review replies form a chain rooted at a mark. Replace the entire
            // chain only for marks owned by this snapshot, never other comments.
            let threads = try reviews == nil && reviewHistories == nil ? nil : page.reviewThreads(count: count)
            let parents = threads?.parents ?? [:]
            // Keep the actual replies (including their popups and vendor data)
            // when assigning a library name or appending to an existing history.
            var retainedReviews = [String: Int]()
            if !parents.isEmpty && !changes.isEmpty {
                for (index, history) in threads?.history ?? [:] {
                    guard let name = changes[index]?.identifier,
                          let requested = reviewHistories?[name] ?? reviews?[name].map({ [$0] }),
                          requested.starts(with: history) else { continue }
                    retainedReviews[name] = history.count
                }
            }
            var discard = Set<Int>()
            for i in 0..<count {
                if i.isMultiple(of: 256) { try Task.checkCancellation() }
                var item: ResourceDict?
                guard let native, resourceDictionary(native, i, &item), let item else {
                    throw PDFUnsupported("snapshot dictionary")
                }
                if let parent = parents[i] {
                    if let name = changes[parent]?.identifier, retainedReviews[name] != nil { continue }
                    var root: ResourceDict?
                    guard resourceDictionary(native, parent, &root), let root else {
                        throw PDFUnsupported("review target")
                    }
                    if changes[parent] != nil || string(root, "NM").flatMap({ removing[$0] }) == n {
                        let flags = try has(item, "F") ? integer(item, "F") : 0
                        guard flags & (64 | 128 | 512) == 0,
                              !["A", "AA", "StructParent"].contains(where: { has(item, $0) }) else {
                            throw PDFNativeSnapshot.LinkedAnnotation()
                        }
                        discard.insert(i)
                        continue
                    }
                }
                if let edit = changes[i] {
                    try edit.validate(item)
                    if edit.identifier == nil { discard.insert(i) }
                    continue
                }
                guard let id = string(item, "NM", limit: 1024) else { continue }
                if let expected = removing[id] {
                    let flags = try has(item, "F") ? integer(item, "F") : 0
                    guard n == expected, removed.insert(id).inserted, flags & (64 | 128 | 512) == 0,
                          let kind = name(item, "Subtype"), PDFCatalogAnnotation.snapshotSubtypes.contains(kind),
                          !has(item, "Parent"), !has(item, "StructParent") else {
                        throw PDFUnsupported("snapshot mismatch")
                    }
                    discard.insert(i)
                } else if added.contains(id) {
                    throw PDFUnsupported("snapshot collision")
                }
            }
            let incoming = groups[n] ?? []
            if discard.isEmpty && incoming.isEmpty && changes.isEmpty { continue }
            let id = store.pages[n - 1]
            let fields = try require(store.object(id).dictionary)
            let old = try fields["Annots"].map { try require(store.resolve($0).array) } ?? []
            let relations = try AnnotationRelations(store: store, entries: old,
                changing: Set(changes.keys).subtracting(discard), deleting: discard, detachReplies: detachReplies)
            discard = relations.discarded
            let total = count - discard.count + incoming.count
            guard old.count == count, total <= 4096 else { throw PDFUnsupported("snapshot page") }
            let crop = try PageGeometry(require(doc.page(at: n))).bounds2D
            var array = Data("[".utf8)
            let writer = AnnotationWriter(store: store, page: id, map: .identity)
            var replies = [Data]()
            func appendMark(_ token: Data, name: String) throws {
                array.append(token)
                guard let history = reviewHistories?[name] ?? reviews?[name].map({ [$0] }) else { return }
                let suffix = history.dropFirst(retainedReviews[name] ?? 0)
                guard suffix.count <= 4096 - total - replies.count else { throw PDFUnsupported("review budget") }
                for review in suffix {
                    try Task.checkCancellation()
                    guard (review.author?.utf8.count ?? 0) <= 512, review.date?.timeIntervalSince1970.isFinite ?? true else {
                        throw PDFUnsupported("review metadata")
                    }
                    let ref = try store.allocate()
                    var fields = "<< /Type /Annot /Subtype /Text /P \(id.token) /Rect [0 0 1 1] /F 26"
                    fields += " /IRT \(String(decoding: token, as: UTF8.self)) /RT /R /StateModel (Review) /State (\(review.state.rawValue))"
                    if let author = review.author { fields += try " /T \(stringToken(author))" }
                    if let date = review.date { fields += " /M (\(snapshotDate(date)))" }
                    try store.replace(ref, with: Data((fields + " >>").utf8))
                    replies.append(Data(ref.token.utf8))
                }
            }
            var kept = 0
            for (i, entry) in old.enumerated() where !discard.contains(i) {
                guard entry.raw.count <= (32 << 20) - array.count else { throw PDFUnsupported("annotation budget") }
                if let edit = changes[i] {
                    var appearance: Data?
                    if edit.redraw == nil, edit.original.subtype == "FreeText", let text = edit.comment, text != edit.original.contents {
                        var item: ResourceDict?
                        guard let native, resourceDictionary(native, i, &item), let item,
                              !has(item, "SynomancerText") || has(item, "SynomancerTextStyle")
                        else { throw PDFNativeSnapshot.UnsupportedText() }
                        do { appearance = try writer.updatedText(item, text: text) }
                        catch is PDFUnsupported { throw PDFNativeSnapshot.UnsupportedText() }
                    }
                    let fields = try require(relations.fields[i])
                    let ref = try require(relations.refs[i])
                    let body: Data
                    if let mark = edit.redraw {
                        body = try writer.make(mark.action, snapshot: mark, crop: crop,
                                               replacing: (ref, fields, edit.original.subtype))
                    } else {
                        body = try edit.update(fields, ref: ref, in: store, crop: crop, appearance: appearance)
                    }
                    try appendMark(body, name: require(edit.identifier))
                    replacements[n, default: [:]][kept] = edit
                } else {
                    array.append(relations.refs[i]?.value.raw ?? entry.raw)
                }
                kept += 1
                array.append(32)
            }
            for mark in incoming {
                try Task.checkCancellation()
                if var fields = artwork[mark.name] {
                    guard case .vectorStamp = mark.action, !mark.bounds.isEmpty, !mark.bounds.isInfinite else {
                        throw PDFUnsupported("detached stamp")
                    }
                    let box = mark.bounds
                    fields["Type"] = Data("/Annot".utf8)
                    fields["Subtype"] = Data("/Stamp".utf8)
                    if mark.isHandwrittenSignature { fields["SynoSignType"] = Data("1".utf8) }
                    fields["P"] = Data(id.token.utf8)
                    fields["Rect"] = try Data("[\(pointString(box.origin)) \(pointString(CGPoint(x: box.maxX, y: box.maxY)))]".utf8)
                    fields["F"] = Data("4".utf8)
                    fields["NM"] = try Data(stringToken(mark.name).utf8)
                    fields["Contents"] = try Data(stringToken(mark.contents).utf8)
                    fields["T"] = try Data(stringToken(mark.author).utf8)
                    if let date = mark.modified { fields["M"] = Data("(\(snapshotDate(date)))".utf8) }
                    let ref = try store.allocate()
                    try store.replace(ref, with: PDFObjectStore.encode([:], replacing: fields))
                    try appendMark(ref.value.raw, name: mark.name)
                } else {
                    let popup = try mark.popup.map { _ in try store.allocate() }
                    let token = try writer.make(mark.action, snapshot: mark, crop: crop, popup: popup)
                    try appendMark(token, name: mark.name)
                    if let popup, let window = mark.popup {
                        try window.write(popup, parent: token, page: id, store: store)
                        replies.append(popup.value.raw)
                    }
                }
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
        let reopened = try PDFDocumentRef(data: result)
        guard reopened.numberOfPages == doc.numberOfPages, try PDFObjectStore(result).pages == store.pages else {
            throw PDFUnsupported("snapshot page tree")
        }
        for (n, total) in counts {
            try Task.checkCancellation()
            let list = try require(list(.stored(require(reopened.page(at: n)?.dictionary)), "Annots"))
            guard resourceCount(list) == total else { throw PDFUnsupported("snapshot count") }
            for (offset, edit) in replacements[n] ?? [:] {
                var entry: ResourceDict?
                let expectedAuthor = edit.redraw == nil ? edit.author ?? edit.original.author : edit.author
                guard resourceDictionary(list, offset, &entry), let entry,
                      (edit.redraw == nil || dict(entry, "AP") != nil),
                      string(entry, "NM") == edit.identifier, name(entry, "Subtype") == edit.original.subtype,
                      (string(entry, "Contents") ?? "") == (edit.comment ?? edit.original.contents),
                      string(entry, "T", limit: 1024) == expectedAuthor else {
                    throw PDFUnsupported("native snapshot reopen")
                }
            }
            let incoming = groups[n] ?? []
            for (offset, mark) in incoming.enumerated() {
                var item: ResourceDict?
                guard resourceDictionary(list, total - (replyCounts[n] ?? 0) - incoming.count + offset, &item), let item,
                      string(item, "NM") == mark.storedName, string(item, "T") == (mark.omitAuthor ? nil : mark.author),
                      (string(item, "Contents") ?? "") == mark.contents, dict(item, "AP") != nil else {
                    throw PDFUnsupported("snapshot reopen")
                }
            }
        }
        return result
    }
}

private extension PDFObjectRef {
    typealias Review = PDFCatalogAnnotation.Review

    func reviewThreads(count: Int) throws -> (parents: [Int: Int], history: [Int: [Review]]) {
        guard count <= 4096 else { throw PDFUnsupported("snapshot annotation count") }
        guard let entries = self["Annots"] else { return ([:], [:]) }
        var indices = [PDFObjectReference: Int]()
        for i in 0..<count {
            if let id = entries[i]?.reference { indices[id] = i }
        }
        var targets = [Int: Int]()
        var states = [Int: Review]()
        for i in indices.values {
            guard let item = entries[i], item["Subtype"]?.name == "Text",
                  string(.stored(item), "StateModel") == "Review",
                  let id = item["IRT"]?.reference, let parent = indices[id], i != parent else { continue }
            targets[i] = parent
            let state = string(.stored(item), "State", limit: 64).flatMap(Review.State.init(rawValue:)) ?? .reset
            let author = string(.stored(item), "T", limit: 65536)
            states[i] = Review(state: state, author: author.flatMap { $0.utf8.count <= 512 ? $0 : nil },
                               date: item.modified)
        }
        // Resolve chained replies by indirect object identity. Cycles have no owning mark.
        var parents = [Int: Int](), invalid = Set<Int>()
        for i in targets.keys {
            var node = i, chain = Set<Int>()
            while let next = targets[node], !invalid.contains(node), chain.insert(node).inserted {
                node = parents[node] ?? next
            }
            if targets[node] != nil { invalid.formUnion(chain) }
            else { for reply in chain { parents[reply] = node } }
        }
        var history = [Int: [Review]]()
        for i in parents.keys.sorted(by: {
            (states[$0]?.date ?? .distantPast, $0) < (states[$1]?.date ?? .distantPast, $1)
        }) {
            if let parent = parents[i], let state = states[i] { history[parent, default: []].append(state) }
        }
        return (parents, history)
    }
}
