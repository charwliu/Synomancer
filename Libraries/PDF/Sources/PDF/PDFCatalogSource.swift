import CoreGraphics
import Foundation

/// A file-backed, immutable source for catalog inspection. Keep the document
/// alive while inspecting borrowed dictionaries, including annotation arrays.
public struct PDFCatalogSource {
    public let url: URL
    private let document: CGPDFDocument

    public init?(url: URL) {
        guard url.isFileURL, let document = CGPDFDocument(url as CFURL),
              !document.isUnlocked || document.numberOfPages > 0 else { return nil }
        self.url = url
        self.document = document
    }

    public var isLocked: Bool { !document.isUnlocked }
    public var isEncrypted: Bool { document.isEncrypted }
    public var pageCount: Int { isLocked ? 0 : document.numberOfPages }
    public var title: String? { attribute("Title") }
    public var author: String? { attribute("Author") }

    public var cover: CGPDFPage? {
        guard !isLocked, !isEncrypted, document.allowsCopying else { return nil }
        return document.page(at: 1)
    }

    private func attribute(_ key: String) -> String? {
        var value: CGPDFStringRef?
        guard !isLocked, let info = document.info,
              CGPDFDictionaryGetString(info, key, &value), let value,
              CGPDFStringGetLength(value) <= 1 << 20 else { return nil }
        return CGPDFStringCopyTextString(value) as String?
    }

    /// Only certify that no library marks exist when the entire page tree
    /// contains no annotations other than links. Unknown entries, protected
    /// catalogs and optional form semantics need full annotation inspection.
    public func containsOnlyLinks() throws -> Bool {
        guard !isLocked, !isEncrypted, let catalog = document.catalog else { return false }
        var object: CGPDFObjectRef?
        guard !CGPDFDictionaryGetObject(catalog, "Perms", &object),
              !CGPDFDictionaryGetObject(catalog, "AcroForm", &object) else { return false }
        var remaining = 1_000_000
        for number in 1...pageCount {
            try Task.checkCancellation()
            guard let page = document.page(at: number), let dict = page.dictionary else { return false }
            guard CGPDFDictionaryGetObject(dict, "Annots", &object) else { continue }
            var entries: CGPDFArrayRef?
            guard CGPDFDictionaryGetArray(dict, "Annots", &entries), let entries else { return false }
            let count = CGPDFArrayGetCount(entries)
            guard count <= remaining else { return false }
            remaining -= count
            for index in 0..<count {
                if index.isMultiple(of: 256) { try Task.checkCancellation() }
                var annotation: CGPDFDictionaryRef?
                var kind: UnsafePointer<CChar>?
                guard CGPDFArrayGetDictionary(entries, index, &annotation), let annotation,
                      CGPDFDictionaryGetName(annotation, "Subtype", &kind), let kind,
                      strcmp(kind, "Link") == 0 else { return false }
            }
        }
        return true
    }
}
