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
    let pages = 1...document.numberOfPages
    let flat = try drawingSource(bytes, document: document, pages: pages, printing: true)
    guard document.hasOptionalContent else { return flat ?? bytes }
    // Annotation visibility is already resolved. Preserve native strokes and
    // text on jobs where no remaining content stream depends on layer state.
    let source = try flat.map(PDFEditingDocument.open) ?? document
    let cache = PageFontCache()
    for number in pages {
        try Task.checkCancellation()
        let page = try require(source.page(at: number))
        let interpreter = try PageProgram.interpret(page, PageGeometry(page), cache, nil, printing: true)
        if interpreter.layers.referenced {
            return try PDFRedactedCopy.resolvedLayers(document, pages: pages, annotations: .print)
        }
    }
    return flat ?? bytes
}

extension CGPDFDocument {
    var hasOptionalContent: Bool { catalog.map { has($0, "OCProperties") } ?? false }
}

struct ResolvedQuartzPage {
    let document: CGPDFDocument
    let page: CGPDFPage
    let transform: CGAffineTransform

    func draw(in context: CGContext) {
        context.saveGState()
        defer { context.restoreGState() }
        context.concatenate(transform)
        context.drawPDFPage(page)
    }
}

// Quartz cannot be told which usage event to evaluate. Resolve the layer
// program first, then map its upright paper back into source user space.
func resolvedQuartzPage(_ page: CGPDFPage, annotations: AnnotationMode,
                        displayZoom: CGFloat? = nil) throws -> ResolvedQuartzPage? {
    guard let document = page.document, document.hasOptionalContent else { return nil }
    let index = page.pageNumber
    let bytes = try PDFRedactedCopy.resolvedLayers(document, pages: index...index,
                                                   annotations: annotations, displayZoom: displayZoom)
    let resolved = try PDFEditingDocument.open(bytes)
    let geometry = try PageGeometry(page)
    let flip = CGAffineTransform(a: 1, b: 0, c: 0, d: -1, tx: 0, ty: geometry.size.height)
    return try ResolvedQuartzPage(document: resolved, page: require(resolved.page(at: 1)),
                                  transform: flip.concatenating(geometry.userToPage.inverted()))
}

/// Draw only the requested page. Visibility flags differ between print and screen.
/// This temporary revision must never become an editing or export baseline.
@_spi(PDFRendering) public func drawQuartzPage(_ number: Int, bytes: Data, document: CGPDFDocument,
                            in context: CGContext, annotations: AnnotationMode, displayZoom: CGFloat? = nil) throws {
    guard (1...document.numberOfPages).contains(number) else { throw PDFUnsupported("page index") }
    if annotations == .print, !document.allowsPrinting { throw PDFUnsupported("printing denied") }
    if document.hasOptionalContent, let page = document.page(at: number),
       let resolved = try resolvedQuartzPage(page, annotations: annotations, displayZoom: displayZoom) {
        resolved.draw(in: context)
        return
    }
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
                   displayZoom: CGFloat? = nil, burnIn: Bool = false,
                   progress: ((Int, Bool) -> Void)? = nil) throws -> Data? {
    let defaults = document.catalog.flatMap { dict($0, "AcroForm") }
    var store: PDFObjectStore?
    for n in pages {
        try Task.checkCancellation()
        progress?(n - 1, true)
        defer { progress?(n - 1, false) }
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
        let layers = PageLayers(source, printing: printing, displayZoom: displayZoom)
        var visible = [(Int, AnnotationAppearance)]()
        for i in 0..<count {
            var item: Dict?
            guard CGPDFArrayGetDictionary(annotations, i, &item), let item else { throw PDFUnsupported("annotation") }
            guard let appearance = try annotationAppearance(.borrowed(item), printing: printing, defaults: defaults.map(ResourceDict.borrowed),
                                                            layers: layers, viewport: viewport) else { continue }
            visible.append((i, appearance))
        }
        if visible.isEmpty && !printing && !burnIn { continue }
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
            case .form(let stream, let state, let transform):
                let fields = try store.dictionary(items[i])
                let ap = try store.dictionary(require(fields["AP"]))
                var normal = try require(ap["N"])
                if let key = state { normal = try require(store.dictionary(normal)[key]) }
                let form = try require(normal.reference)
                guard try store.dictionary(normal)["Subtype"]?.name == "Form" else { throw PDFUnsupported("print form") }
                if burnIn, fields["Subtype"]?.name == "Stamp" {
                    forms.append((try stampForExport(form, stream: require(stream.borrowedValue), store: store), transform))
                } else {
                    forms.append((form, transform))
                }
            }
        }
        var patch = ["Annots": Data("[]".utf8)]
        if !forms.isEmpty {
            try flatten(forms, page: page, store: store, patch: &patch, burnIn: burnIn)
        }
        try store.replace(ref, with: PDFObjectStore.encode(page, replacing: patch))
    }
    if burnIn, defaults != nil {
        // The exported copy must not keep a live form tree pointing at the
        // widgets just removed from its pages.
        guard pages == 1...document.numberOfPages else { throw PDFUnsupported("partial form export") }
        if store == nil { store = try PDFObjectStore(bytes) }
        guard let store, let root = store.catalogReference,
              var catalog = try store.object(root).dictionary else { throw PDFUnsupported("form catalog") }
        catalog.removeValue(forKey: "AcroForm")
        try store.replace(root, with: PDFObjectStore.encode(catalog, replacing: [:]))
    }
    return try store?.export()
}

// Stamp previews skip an unresolved background pattern but retain the outline
// and lettering. Once placed in page content the Form must be self-contained.
// Give only the exported copy an empty colored tile for that missing paint.
private func stampForExport(_ ref: PDFObjectReference, stream: Stream,
                            store: PDFObjectStore) throws -> PDFObjectReference {
    let value = try store.object(ref)
    let fields = try require(value.dictionary)
    let resources = try fields["Resources"].map(store.dictionary) ?? [:]
    let patterns = try resources["Pattern"].map(store.dictionary) ?? [:]
    let data = try decoded(stream)
    let missing = try data.withUnsafeBytes { bytes -> Set<String> in
        var lexer = Lexer(data: bytes)
        var names = Set<String>()
        var last: String?
        var pattern = false
        var stack = [Bool]()
        while let token = try lexer.next() {
            defer { if case .op = token { last = nil } }
            switch token {
            case .name(let key): last = key
            case .op("BI"): return names // Never scan inline image bytes as operators.
            case .op("q"):
                guard stack.count < 256 else { throw PDFUnsupported("stamp graphics state") }
                stack.append(pattern)
            case .op("Q"): pattern = stack.popLast() ?? false
            case .op("g"), .op("rg"), .op("k"): pattern = false
            case .op("cs"): pattern = last == "Pattern"
            case .op("scn"):
                if pattern, let key = last, patterns[key] == nil { names.insert(key) }
                guard names.count <= 64 else { throw PDFUnsupported("stamp patterns") }
            default: last = nil
            }
        }
        return names
    }
    guard !missing.isEmpty else { return ref }
    let tile = try store.allocate()
    let body = """
        << /Type /Pattern /PatternType 1 /PaintType 1 /TilingType 1 /BBox [0 0 1024 1024]
           /XStep 1024 /YStep 1024 /Resources <<>> /Length 4 >>
        stream
        q Q
        endstream
        """
    try store.replace(tile, with: Data(body.utf8))
    let additions = Dictionary(uniqueKeysWithValues: missing.map { ($0, Data(tile.token.utf8)) })
    let table = try PDFObjectStore.encode(patterns, replacing: additions)
    let local = try PDFObjectStore.encode(resources, replacing: ["Pattern": table])
    var copy = try PDFObjectStore.encode(fields, replacing: ["Resources": local])
    copy.append(Data("\nstream\n".utf8))
    copy.append(try require(store.encodedStream(ref, value: value)))
    copy.append(Data("\nendstream".utf8))
    let result = try store.allocate()
    try store.replace(result, with: copy)
    return result
}

private func flatten(_ forms: [(PDFObjectReference, CGAffineTransform)], page: PDFDictionary,
                     store: PDFObjectStore, patch: inout [String: Data], burnIn: Bool) throws {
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
        // Rounding a near-unit scale to six places moves the far edge of a
        // large appearance enough to change antialiasing after reopening.
        let matrix = try [t.a, t.b, t.c, t.d, t.tx, t.ty].map { value in
            guard burnIn else { return try numberString(value) }
            guard value.isFinite, abs(value) < 1e7 else { throw PDFUnsupported("appearance transform") }
            return String(format: "%.12f", Double(value))
        }.joined(separator: " ")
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
