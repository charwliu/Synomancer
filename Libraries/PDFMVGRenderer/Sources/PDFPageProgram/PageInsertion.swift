import CoreGraphics
import Foundation
import PDFCatalogCore
import PDFLabelCore
import PDFObjectStore

extension PDFEditingDocument {
    /// Insert the complete second document after a one-based page in the first.
    public static func inserting(_ incoming: Data, into data: Data, after page: Int) throws -> Data {
        let host = try open(data)
        let other = try open(incoming)
        guard (1...host.numberOfPages).contains(page), host.numberOfPages + other.numberOfPages <= 100_000,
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
        let order = try store.insert(source, after: page - 1, labels: entries,
                                     fieldNames: renamedRoots(host, other))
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
