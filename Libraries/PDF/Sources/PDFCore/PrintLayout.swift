import Foundation
import CoreGraphics
import PDFObjectStore

/// The system may report both quality flags even when only low quality
/// printing is granted. Call only after checking the unlocked document's
/// printing permission. Match both file IDs when reopening a host URL.
@_spi(PDFRendering) public func protectedPrintDPI(_ data: Data, matching source: CGPDFDocument? = nil) -> CGFloat {
    var identifiers: [Data]?
    if let source {
        guard source.isUnlocked, source.isEncrypted, source.allowsPrinting,
              let ids = source.fileIdentifier, CGPDFArrayGetCount(ids) == 2 else { return 150 }
        var values = [Data]()
        for index in 0..<2 {
            var value: CGPDFStringRef?
            guard CGPDFArrayGetString(ids, index, &value), let value,
                  (1...65536).contains(CGPDFStringGetLength(value)),
                  let bytes = CGPDFStringGetBytePtr(value) else { return 150 }
            values.append(Data(bytes: bytes, count: CGPDFStringGetLength(value)))
        }
        identifiers = values
    }
    return (try? PDFObjectStore.permitsHighQualityPrint(data, identifiers: identifiers)) == true ? 300 : 150
}

/// Internal drawing source only. Incremental bytes retain previous revisions,
/// so never give this data to a printer, file exporter or sharing service.
@_spi(PDFRendering) public func vectorPrintSource(_ bytes: Data) throws -> Data {
    let document = try PDFEditingDocument.open(bytes)
    guard document.allowsPrinting else { throw PDFUnsupported("printing denied") }
    return try drawingSource(bytes, document: document, pages: 1...document.numberOfPages, printing: true) ?? bytes
}

/// Draw only the requested page. Visibility flags differ between print and screen.
/// This temporary revision must never become an editing or export baseline.
@_spi(PDFRendering) public func drawQuartzPage(_ number: Int, bytes: Data, document: CGPDFDocument,
                            in context: CGContext, annotations: AnnotationMode, displayZoom: CGFloat? = nil) throws {
    guard (1...document.numberOfPages).contains(number) else { throw PDFUnsupported("page index") }
    if annotations == .print, !document.allowsPrinting { throw PDFUnsupported("printing denied") }
    var source = document
    if annotations != .omitted {
        if let flattened = try drawingSource(bytes, document: document, pages: number...number, printing: annotations == .print,
                                             displayZoom: annotations == .screen ? displayZoom : nil) {
            source = try PDFEditingDocument.open(flattened)
        }
    }
    try Task.checkCancellation()
    guard let page = source.page(at: number) else { throw PDFUnsupported("drawing page") }
    context.drawPDFPage(page)
}

func drawingSource(_ bytes: Data, document: CGPDFDocument, pages: ClosedRange<Int>, printing: Bool,
                   displayZoom: CGFloat? = nil) throws -> Data? {
    let defaults = document.catalog.flatMap { dict($0, "AcroForm") }
    var store: PDFObjectStore?
    for n in pages {
        try Task.checkCancellation()
        let source = try require(document.page(at: n))
        let d = try require(source.dictionary)
        guard has(d, "Annots") else { continue }
        let annotations = try require(list(d, "Annots"))
        let count = CGPDFArrayGetCount(annotations)
        guard count <= 4096 else { throw PDFUnsupported("annotation count") }
        if count == 0 { continue }
        let viewport = try displayZoom.map { zoom in
            (try PageGeometry(require(document.page(at: n))), zoom)
        }
        let layers = PageLayers(source)
        var visible = [(Int, AnnotationAppearance)]()
        for i in 0..<count {
            var item: Dict?
            guard CGPDFArrayGetDictionary(annotations, i, &item), let item else { throw PDFUnsupported("annotation") }
            guard let appearance = try annotationAppearance(item, printing: printing, defaults: defaults,
                                                            layers: layers, viewport: viewport) else { continue }
            visible.append((i, appearance))
        }
        if visible.isEmpty && !printing { continue }
        if store == nil { store = try PDFObjectStore(bytes) }
        guard let store, store.pages.count == document.numberOfPages else { throw PDFUnsupported("print pages") }
        let ref = store.pages[n - 1]
        let page = try require(store.object(ref).dictionary)
        let items = try require(store.resolve(require(page["Annots"])).array)
        guard items.count == count else { throw PDFUnsupported("print annotations") }
        var forms = [(PDFObjectReference, CGAffineTransform)]()
        for (i, appearance) in visible {
            switch appearance {
            case .generated(let drawing, let transform):
                forms.append((try drawing.write(to: store), transform))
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
    return try store?.export()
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
