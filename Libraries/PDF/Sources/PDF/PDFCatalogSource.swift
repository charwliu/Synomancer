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
    public var permitsUnencryptedCopying: Bool { !isLocked && !isEncrypted && document.allowsCopying }
    public var pageCount: Int { isLocked ? 0 : document.numberOfPages }
    public var title: String? { attribute("Title") }
    public var author: String? { attribute("Author") }

    public var cover: CGPDFPage? {
        guard permitsUnencryptedCopying else { return nil }
        return document.page(at: 1)
    }

    private func attribute(_ key: String) -> String? {
        var value: CGPDFStringRef?
        guard !isLocked, let info = document.info,
              CGPDFDictionaryGetString(info, key, &value), let value,
              CGPDFStringGetLength(value) <= 1 << 20 else { return nil }
        return CGPDFStringCopyTextString(value) as String?
    }

    /// Library snapshots identify a mark by its /NM text string and one-based
    /// physical page. Unrelated annotations (including popups) may coexist.
    public static let snapshotSubtypes: Set<String> = [
        "Highlight", "Underline", "Squiggly", "StrikeOut", "Text", "Ink", "Square",
        "Circle", "Line", "FreeText", "Stamp", "PolyLine", "Polygon"
    ]

    public func verifiesSnapshot(_ pagesByName: [String: Int]) throws -> Bool {
        guard !isEncrypted, !isLocked else { return false }
        guard !pagesByName.isEmpty else { return true }
        var found = Set<String>()
        var remaining = 1_000_000
        for number in 1...pageCount {
            try Task.checkCancellation()
            guard let page = document.page(at: number), let dict = page.dictionary else { return false }
            var raw: CGPDFObjectRef?
            guard CGPDFDictionaryGetObject(dict, "Annots", &raw), let raw,
                  CGPDFObjectGetType(raw) != .null else { continue }
            var list: CGPDFArrayRef?
            guard CGPDFDictionaryGetArray(dict, "Annots", &list), let list else { return false }
            let count = CGPDFArrayGetCount(list)
            guard count <= remaining else { return false }
            remaining -= count
            for index in 0..<count {
                if index.isMultiple(of: 256) { try Task.checkCancellation() }
                var item: CGPDFDictionaryRef?
                var value: CGPDFStringRef?
                guard CGPDFArrayGetDictionary(list, index, &item), let item,
                      CGPDFDictionaryGetString(item, "NM", &value), let value,
                      CGPDFStringGetLength(value) <= 1024,
                      let name = CGPDFStringCopyTextString(value) as String?,
                      let expected = pagesByName[name] else { continue }
                var subtype: UnsafePointer<CChar>?
                var rect: CGPDFArrayRef?
                guard number == expected, found.insert(name).inserted,
                      CGPDFDictionaryGetName(item, "Subtype", &subtype), let subtype,
                      Self.snapshotSubtypes.contains(String(cString: subtype)),
                      CGPDFDictionaryGetArray(item, "Rect", &rect), let rect,
                      CGPDFArrayGetCount(rect) == 4 else { return false }
                for coordinate in 0..<4 {
                    var n: CGPDFReal = 0
                    guard CGPDFArrayGetNumber(rect, coordinate, &n), n.isFinite else { return false }
                }
            }
        }
        return found.count == pagesByName.count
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
