import Foundation
@_spi(PDFRendering) import PDFCore

@_exported import struct PDFCore.PDFCatalogAnnotation
@_exported import struct PDFCore.PDFFormula
@_exported import struct PDFCore.PDFFormCalculation
@_exported import struct PDFCore.PDFCatalogInspection

/// The catalog, cover and annotation callbacks all use one immutable revision.
public struct PDFCatalogSource {
    public let url: URL
    public let documentRef: PDFDocumentRef?
    public let isEncrypted: Bool
    public let sourceData: Data

    public init?(url: URL) {
        guard url.isFileURL, let bytes = try? Data(contentsOf: url, options: .mappedIfSafe) else { return nil }
        self.init(url: url, data: bytes)
    }

    /// Inspect exactly the bytes verified by the host, even if the source URL
    /// is replaced while a library snapshot is being prepared.
    public init?(url: URL, data: Data) {
        guard url.isFileURL, let result = try? PDFDocumentRef.catalogReference(data) else { return nil }
        self.url = url
        sourceData = data
        documentRef = result.document
        isEncrypted = result.encrypted
    }

    public var isLocked: Bool { documentRef == nil }
    public var permitsUnencryptedCopying: Bool { !isEncrypted && documentRef?.allowsCopying == true }
    public var pageCount: Int { documentRef?.numberOfPages ?? 0 }
    public var title: String? { documentRef?.info?["Title"]?.text }
    public var author: String? { documentRef?.info?["Author"]?.text }
    public var cover: PDFPageRef? { permitsUnencryptedCopying ? documentRef?.page(at: 1) : nil }

    public static let snapshotSubtypes = PDFCatalogAnnotation.snapshotSubtypes

    public func forEachAnnotation(on number: Int, inspectName: ((String) throws -> Void)? = nil,
                                  _ visit: (PDFCatalogAnnotation, PDFObjectRef) throws -> Void) throws {
        guard !isEncrypted, let page = documentRef?.page(at: number) else { throw CocoaError(.fileReadCorruptFile) }
        try page.catalogAnnotations(inspectName: inspectName, visit)
    }

    /// /NM values must be unique across all pages, even for protected or noneditable marks.
    public func verifiesSnapshot(_ pagesByName: [String: Int]) throws -> Bool {
        guard !isEncrypted, let documentRef else { return false }
        if pagesByName.isEmpty { return true }
        var found = Set<String>()
        var remaining = 1_000_000
        for number in 1...pageCount {
            try Task.checkCancellation()
            guard let page = documentRef.page(at: number) else { return false }
            guard let list = page.dictionary["Annots"], list.kind != .null else { continue }
            guard list.kind == .array, let count = list.count, count <= remaining else { return false }
            remaining -= count
            for i in 0..<count {
                if i.isMultiple(of: 256) { try Task.checkCancellation() }
                guard let item = list[i], let name = PDFCatalogAnnotation.string("NM", in: item, limit: 1024),
                      let expected = pagesByName[name] else { continue }
                guard number == expected, found.insert(name).inserted,
                      let subtype = item["Subtype"]?.name, Self.snapshotSubtypes.contains(subtype),
                      let rect = item["Rect"], rect.kind == .array, rect.count == 4,
                      (0..<4).allSatisfy({ rect[$0]?.number?.isFinite == true }) else { return false }
            }
        }
        return found.count == pagesByName.count
    }

    public func inspection() throws -> PDFCatalogInspection {
        try PDFCatalogInspection(reference: isEncrypted ? nil : documentRef)
    }

    public func containsOnlyLinks() throws -> Bool {
        try inspection().linksOnly
    }
}

extension PDFCatalogInspection {
    public init(_ document: PDFDocumentRef) throws {
        try self.init(reference: document)
    }
}
