import CoreGraphics
import Foundation
import PDFObjectStore

extension PDFEditingDocument {
    /// Keep annotation objects and their reply/popup references intact.
    /// Only the page array changes. All slot-based caches must be invalidated.
    @_spi(PDFRendering) public func stackAnnotation(page: Int, slot: Int, front: Bool, expected: UUID) throws {
        guard revision == expected, formInputs == nil else { throw PDFReadOnly() }
        let candidate = try Self.annotationPage(data, page: page, slot: slot, front: front)
        try publish(candidate)
    }

    /// Transient rendering input only. Never put PDF bytes on the pasteboard.
    @_spi(PDFRendering) public static func isolatedAnnotation(_ data: Data, page: Int, slot: Int) throws -> Data {
        try annotationPage(data, page: page, slot: slot, front: nil)
    }

    private static func annotationPage(_ data: Data, page: Int, slot: Int, front: Bool?) throws -> Data {
        let doc = try open(data)
        let store = try PDFObjectStore(data)
        guard doc.numberOfPages == store.pages.count, page > 0, page <= doc.numberOfPages,
              let native = doc.page(at: page)?.dictionary, let nativeList = list(native, "Annots"),
              slot >= 0, slot < CGPDFArrayGetCount(nativeList), CGPDFArrayGetCount(nativeList) <= 4096 else {
            throw PDFUnsupported("annotation slot")
        }
        var value: Dict?
        guard CGPDFArrayGetDictionary(nativeList, slot, &value), let value,
              let kind = name(value, "Subtype"), PDFReadingAnnotation.editableKinds.contains(kind) else {
            throw PDFUnsupported("annotation type")
        }
        let flags = has(value, "F") ? try integer(value, "F") : 0
        guard flags & 0x22 == 0 else { throw PDFReadOnly() }
        if front == nil {
            guard doc.allowsCopying, !isSignatureAnnotation(value) else { throw PDFReadOnly() }
        } else {
            guard flags & 0x2c0 == 0, !has(value, "StateModel"), !has(value, "StructParent") else {
                throw PDFReadOnly()
            }
        }
        let ref = store.pages[page - 1]
        let fields = try require(store.object(ref).dictionary)
        var entries = try require(store.resolve(require(fields["Annots"])).array)
        guard entries.count == CGPDFArrayGetCount(nativeList) else { throw PDFUnsupported("annotation mismatch") }
        let selected = entries.remove(at: slot)
        var patch = [String: Data]()
        if let front {
            entries.insert(selected, at: front ? entries.count : 0)
        } else {
            entries = [selected]
            patch["Contents"] = Data("[]".utf8)
        }
        var array = Data("[".utf8)
        for entry in entries {
            let raw = entry.raw
            guard raw.count <= (32 << 20) - array.count else { throw PDFUnsupported("annotation byte limit") }
            array.append(raw)
            array.append(32)
        }
        array.append(93)
        patch["Annots"] = array
        try store.replace(ref, with: PDFObjectStore.encode(fields, replacing: patch))
        let candidate = try store.export()
        let reopened = try open(candidate)
        guard reopened.numberOfPages == doc.numberOfPages,
              let updated = reopened.page(at: page)?.dictionary,
              let annots = list(updated, "Annots"), CGPDFArrayGetCount(annots) == entries.count else {
            throw PDFUnsupported("annotation order")
        }
        return candidate
    }
}
