import CoreGraphics
import Foundation

/// A file-backed, immutable source for catalog inspection. Keep the document
/// alive while inspecting borrowed dictionaries, including annotation arrays.
public struct PDFCatalogSource {
    public let url: URL
    let document: CGPDFDocument

    public init?(url: URL) {
        guard url.isFileURL, let document = CGPDFDocument(url as CFURL),
              !document.isUnlocked || document.numberOfPages > 0 else { return nil }
        self.url = url
        self.document = document
    }

    /// Inspect exactly the bytes verified by the host, even if the source URL
    /// is replaced while a library snapshot is being prepared.
    public init?(url: URL, data: Data) {
        guard url.isFileURL, let provider = CGDataProvider(data: data as CFData),
              let document = CGPDFDocument(provider), !document.isUnlocked || document.numberOfPages > 0 else { return nil }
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
        "Highlight", "Underline", "Squiggly", "StrikeOut", "Redact", "Text", "Ink", "Square",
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

    public func inspection() throws -> PDFCatalogInspection {
        try PDFCatalogInspection(document)
    }

    public func containsOnlyLinks() throws -> Bool {
        try inspection().linksOnly
    }
}
