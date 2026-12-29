import CoreGraphics
import Foundation
import PDFCatalogCore
import PDFLabelCore
import PDFObjectStore

extension PDFEditingDocument {
    /// Insert one file as a single undoable edit. Keep the original prefix for library anchors.
    public func insertPages(from incoming: Data, after page: Int, expected: UUID) throws {
        guard revision == expected, calculation == nil else { throw PDFUnsupported("stale edit") }
        try Task.checkCancellation()
        let bytes = incoming.startIndex == 0 ? incoming : Data(incoming)
        try publish(Self.inserting(bytes, into: data, after: page))
    }

    /// Export selected pages in physical order without publishing a document revision.
    /// Rebuild the reachable graph so incremental history is not copied into the new file.
    /// Shared resources and metadata may remain. This is not a redaction operation.
    public func exportPages(_ pages: Set<Int>, expected: UUID) throws -> Data {
        guard revision == expected, calculation == nil else { throw PDFUnsupported("stale edit") }
        try Task.checkCancellation()
        return try Self.exportPages(pages, from: data)
    }

    static func exportPages(_ pages: Set<Int>, from data: Data) throws -> Data {
        let retained = try Self.retainingWithLinks(data, pages: pages.sorted(), exporting: true).data
        let copy = try Self.exportWithTextAppearances(retained)
        let document = try Self.open(copy)
        guard document.numberOfPages == pages.count, try PDFObjectStore(copy).pages.count == pages.count,
              try PDFCatalogInspection(document).allowsEditing else { throw PDFUnsupported("page export") }
        return copy
    }

    /// A viewer rebuilding a missing appearance from a Latin default font can
    /// lose the non-Latin text. Keep V editable and save an independent normal
    /// appearance in the exported graph, without changing the source revision.
    private static func exportWithTextAppearances(_ source: Data) throws -> Data {
        let store = try PDFObjectStore(source)
        let doc = try open(source)
        defer { withExtendedLifetime(doc) {} }
        guard let catalog = doc.catalog, let defaults = dict(catalog, "AcroForm"), !has(defaults, "XFA")
        else { return try store.mergedCopy() }
        var written = Set<PDFObjectReference>()
        for (index, pageRef) in store.pages.enumerated() {
            try Task.checkCancellation()
            guard let page = doc.page(at: index + 1)?.dictionary, let items = list(page, "Annots") else { continue }
            let fields = try require(store.object(pageRef).dictionary)
            let values = try require(store.resolve(require(fields["Annots"])).array)
            guard values.count == CGPDFArrayGetCount(items) else { throw PDFUnsupported("export annotation order") }
            var direct = [Int: Data]()
            for (i, value) in values.enumerated() {
                if i.isMultiple(of: 256) { try Task.checkCancellation() }
                var native: Dict?
                guard CGPDFArrayGetDictionary(items, i, &native), let item = native,
                      name(item, "Subtype") == "Widget", !has(item, "AP"),
                      let info = try? WidgetInfo(item), info.field.type == "Tx", !info.field.password,
                      let text = info.field.value, !text.canBeConverted(to: .windowsCP1252) else { continue }
                if let ref = value.reference, written.contains(ref) { continue }
                // Preserve unsupported rich, rotated or oversized fields unchanged.
                let appearance: GeneratedAppearance
                do { appearance = try GeneratedAppearance(item, defaults: defaults) }
                catch is PDFUnsupported { continue }
                let form = try appearance.write(to: store)
                let widget = try store.dictionary(value)
                let bytes = try PDFObjectStore.encode(widget, replacing: ["AP": Data("<< /N \(form.token) >>".utf8)])
                if let ref = value.reference {
                    try store.replace(ref, with: bytes)
                    written.insert(ref)
                } else {
                    direct[i] = bytes
                }
            }
            if !direct.isEmpty {
                var array = Data("[".utf8)
                for (i, value) in values.enumerated() {
                    array.append(direct[i] ?? value.raw)
                    array.append(32)
                }
                array.append(93)
                try store.replace(pageRef, with: PDFObjectStore.encode(fields, replacing: ["Annots": array]))
                written.insert(pageRef)
            }
        }
        if written.isEmpty { return try store.mergedCopy() }
        return try PDFObjectStore(store.export()).mergedCopy()
    }

    /// Split before a one-based physical page. Both copies use the same
    /// revision and are fully rebuilt before either is returned to the caller.
    public func split(before page: Int, expected: UUID) throws -> (earlier: Data, later: Data) {
        guard revision == expected, calculation == nil else { throw PDFUnsupported("stale edit") }
        let count = try Self.open(data).numberOfPages
        guard page > 1, page <= count else { throw PDFUnsupported("split boundary") }
        let earlier = try exportPages(Set(1..<page), expected: expected)
        try Task.checkCancellation()
        let later = try exportPages(Set(page...count), expected: expected)
        try Task.checkCancellation()
        return (earlier, later)
    }

    /// Insert the complete second document after a one-based page in the first.
    public static func inserting(_ incoming: Data, into data: Data, after page: Int) throws -> Data {
        guard page > 0 else { throw PDFReadOnly() }
        return try inserting(incoming, into: data, at: page, group: nil)
    }

    /// Preserve the first document's catalog and group each book's original
    /// navigation under a named destination at the first page of that book.
    public static func merging(_ sources: [(title: String, data: Data)]) throws -> Data {
        guard sources.count >= 2, let first = sources.first else { throw PDFUnsupported("merge sources") }
        var data = first.data
        var total = try open(data).numberOfPages
        var starts = [1]
        for (i, book) in sources.dropFirst().enumerated() {
            try Task.checkCancellation()
            starts.append(total + 1)
            data = try inserting(book.data, into: data, at: total,
                                 group: (i == 0 ? first.title : nil, book.title))
            total = try open(data).numberOfPages
        }
        data = try PDFObjectStore(data).mergedCopy()
        let reopened = try open(data)
        guard reopened.numberOfPages == total, try PDFObjectStore(data).pages.count == total,
              try PDFCatalogInspection(reopened).allowsEditing else { throw PDFUnsupported("merged file") }
        var item = dict(try require(dict(require(reopened.catalog), "Outlines")), "First")
        for (i, book) in sources.enumerated() {
            let entry = try require(item)
            let dest = try require(list(entry, "Dest"))
            var page: Dict?
            guard string(entry, "Title", limit: 1024) == book.title.trimmingCharacters(in: .whitespacesAndNewlines),
                  CGPDFArrayGetDictionary(dest, 0, &page), let page,
                  page == reopened.page(at: starts[i])?.dictionary else { throw PDFUnsupported("merged outline") }
            item = dict(entry, "Next")
        }
        guard item == nil else { throw PDFUnsupported("unexpected merge group") }
        return data
    }

    static func inserting(_ incoming: Data, into data: Data, at page: Int,
                          group: (String?, String)?, freshAnnotationNames: Bool = false,
                          intoEmptyDocument: Bool = false) throws -> Data {
        let host = try open(data)
        let other = try open(incoming)
        guard (0...host.numberOfPages).contains(page), host.numberOfPages + other.numberOfPages <= 100_000,
              try PDFCatalogInspection(host).allowsEditing, try PDFCatalogInspection(other).allowsEditing
        else { throw PDFReadOnly() }
        let store = try PDFObjectStore(data)
        let source = try PDFObjectStore(incoming)
        guard store.pages.count == host.numberOfPages, source.pages.count == other.numberOfPages else {
            throw PDFUnsupported("insert page tree mismatch")
        }
        let total = host.numberOfPages + other.numberOfPages
        func original(_ n: Int) -> CGPDFPage? {
            if n <= page { return host.page(at: n) }
            if n <= page + other.numberOfPages { return other.page(at: n - page) }
            return host.page(at: n - other.numberOfPages)
        }
        let labels = try PDFPageLabels.read(pageCount: total) { original($0 + 1) }
        let entries = labels.map { ($0.index, Data($0.rule.pdfDictionary.utf8)) }
        let outline: PDFObjectStore.OutlineBuilder? = group.map { titles in
            { added, copy in
                try mergeOutline(host: host, store: store, first: titles.0, incoming: other, source: source,
                                 title: titles.1, added: added, copy: copy)
            }
        }
        let order = try store.insert(source, at: page, labels: entries,
                                     fieldNames: renamedRoots(host, other),
                                     freshAnnotationNames: freshAnnotationNames, intoEmptyDocument: intoEmptyDocument,
                                     outline: outline)
        try store.repairShadowedDestinations(in: order)
        let candidate = try store.export()
        let reopened = try open(candidate)
        let verified = try PDFObjectStore(candidate)
        guard verified.pages == order, reopened.numberOfPages == total,
              try PDFCatalogInspection(reopened).allowsEditing else { throw PDFUnsupported("reopen insertion") }
        for n in 1...total {
            try Task.checkCancellation()
            let old = try require(original(n))
            let new = try require(reopened.page(at: n))
            let before = try PageGeometry(old)
            let after = try PageGeometry(new)
            guard before.rotation == after.rotation, before.userBounds == after.userBounds,
                  old.getBoxRect(.mediaBox) == new.getBoxRect(.mediaBox),
                  list(try require(old.dictionary), "Annots").map(CGPDFArrayGetCount) ==
                  list(try require(new.dictionary), "Annots").map(CGPDFArrayGetCount)
            else { throw PDFUnsupported("inserted geometry or annotations") }
        }
        return candidate
    }

    private static func renamedRoots(_ host: CGPDFDocument, _ other: CGPDFDocument) throws -> [Int: Data] {
        func roots(_ doc: CGPDFDocument) throws -> [String?] {
            guard let catalog = doc.catalog, let form = dict(catalog, "AcroForm"),
                  let roots = list(form, "Fields") else { return [] }
            return try (0..<CGPDFArrayGetCount(roots)).map { index in
                var field: CGPDFDictionaryRef?
                guard CGPDFArrayGetDictionary(roots, index, &field), let field else { throw PDFUnsupported("form roots") }
                return string(field, "T")
            }
        }
        let existing = Set(try roots(host).compactMap { $0 })
        let incoming = try roots(other)
        let names = Set(incoming.compactMap { $0 })
        guard !existing.isDisjoint(with: names) else { return [:] }
        var taken = existing.union(names)
        var result = [Int: Data]()
        for (index, name) in incoming.enumerated() {
            let base = name.map { "Imported Form " + $0 } ?? "Imported Form"
            var unique = base
            var suffix = 2
            while !taken.insert(unique).inserted {
                unique = "\(base) \(suffix)"
                suffix += 1
            }
            result[index] = try Data(stringToken(unique).utf8)
        }
        return result
    }
}
