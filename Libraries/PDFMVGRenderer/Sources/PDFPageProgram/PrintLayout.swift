import Foundation
import CoreGraphics
import PDFObjectStore

/// Internal drawing source only. Incremental bytes retain previous revisions,
/// so never give this data to a printer, file exporter or sharing service.
package func vectorPrintSource(_ bytes: Data) throws -> Data {
    let document = try PDFEditingDocument.open(bytes)
    guard document.allowsPrinting else { throw PDFUnsupported("printing denied") }
    let defaults = document.catalog.flatMap { dict($0, "AcroForm") }
    var store: PDFObjectStore?
    for n in 1...document.numberOfPages {
        try Task.checkCancellation()
        let d = try require(document.page(at: n)?.dictionary)
        guard has(d, "Annots") else { continue }
        let annotations = try require(list(d, "Annots"))
        let count = CGPDFArrayGetCount(annotations)
        guard count <= 4096 else { throw PDFUnsupported("annotation count") }
        if count == 0 { continue }
        if store == nil { store = try PDFObjectStore(bytes) }
        guard let store, store.pages.count == document.numberOfPages else { throw PDFUnsupported("print pages") }
        let ref = store.pages[n - 1]
        let page = try require(store.object(ref).dictionary)
        let items = try require(store.resolve(require(page["Annots"])).array)
        guard items.count == count else { throw PDFUnsupported("print annotations") }
        var forms = [(PDFObjectReference, CGAffineTransform)]()
        for i in 0..<count {
            var item: Dict?
            guard CGPDFArrayGetDictionary(annotations, i, &item), let item else { throw PDFUnsupported("annotation") }
            guard let appearance = try annotationAppearance(item, printing: true, defaults: defaults) else { continue }
            switch appearance {
            case .generated(let drawing):
                forms.append((try drawing.write(to: store), .identity))
            case .form(_, let state, let transform):
                let fields = try store.dictionary(items[i])
                let ap = try store.dictionary(require(fields["AP"]))
                var normal = try require(ap["N"])
                if let key = state { normal = try require(store.dictionary(normal)[key]) }
                let form = try require(normal.reference)
                guard try store.dictionary(normal)["Subtype"]?.name == "Form" else { throw PDFUnsupported("print form") }
                forms.append((form, transform))
            }
        }
        var patch = ["Annots": Data("[]".utf8)]
        if !forms.isEmpty {
            try flatten(forms, page: page, store: store, patch: &patch)
        }
        try store.replace(ref, with: PDFObjectStore.encode(page, replacing: patch))
    }
    return try store?.export() ?? bytes
}

private func flatten(_ forms: [(PDFObjectReference, CGAffineTransform)], page: PDFDictionary,
                     store: PDFObjectStore, patch: inout [String: Data]) throws {
    var ancestor = page
    var depth = 0
    while ancestor["Resources"] == nil, let parent = ancestor["Parent"] {
        depth += 1
        guard depth < 64 else { throw PDFUnsupported("resource inheritance") }
        ancestor = try store.dictionary(parent)
    }
    let resources = try ancestor["Resources"].map(store.dictionary) ?? [:]
    let objects = try resources["XObject"].map(store.dictionary) ?? [:]
    var added = [String: Data]()
    var drawing = ""
    var serial = 0
    for (ref, t) in forms {
        repeat { serial += 1 } while objects["PrintForm\(serial)"] != nil
        let key = "PrintForm\(serial)"
        added[key] = Data(ref.token.utf8)
        let matrix = try [t.a, t.b, t.c, t.d, t.tx, t.ty].map(numberString).joined(separator: " ")
        drawing += "q \(matrix) cm /\(key) Do Q\n"
    }
    let updated = try PDFObjectStore.encode(objects, replacing: added)
    patch["Resources"] = try PDFObjectStore.encode(resources, replacing: ["XObject": updated])

    func appendStream(_ content: String) throws -> String {
        let ref = try store.allocate()
        let body = "<< /Length \(content.utf8.count) >>\nstream\n\(content)\nendstream"
        try store.replace(ref, with: Data(body.utf8))
        return ref.token
    }
    var sequence = [String]()
    if let contents = page["Contents"] {
        let values = try store.resolve(contents).array ?? [contents]
        guard values.count <= 4094 else { throw PDFUnsupported("page content count") }
        sequence.append(try appendStream("q\n"))
        for value in values { sequence.append(try require(value.reference).token) }
        drawing = "\nQ\n" + drawing
    }
    sequence.append(try appendStream(drawing))
    patch["Contents"] = Data(("[" + sequence.joined(separator: " ") + "]").utf8)
}
