import PDFCore
import Foundation
import PDFCatalogCore

/// Compare the saved file to the library snapshot before starting a database
/// transaction. An absent source page and a missing annotation are distinct.
struct ReaderPDFAnnotationChanges {
    enum Failure: Error { case invalid, conflict }

    let edits: [ReaderPDFMarkEdit]
    let embedded: [String: ReaderPDFEmbeddedAnnotation]

    init(catalog: PDFCatalogSource, scope: ReaderBookGeneration, indices: [Int?],
         selected: [String]?, entries: [ReaderPDFEmbeddedAnnotation], versions: [String: String],
         marks: [ReaderPDFMark], isReserved: (String) throws -> Bool) throws {
        guard indices.count == catalog.pageCount, indices.count <= ReaderPDFAnchor.maximumPages else {
            throw Failure.invalid
        }
        var byID = [String: ReaderPDFMark]()
        for mark in marks {
            guard byID.updateValue(mark, forKey: mark.id) == nil else { throw Failure.conflict }
        }
        var byName = [String: ReaderPDFEmbeddedAnnotation]()
        var embedded = [String: ReaderPDFEmbeddedAnnotation]()
        for entry in entries {
            guard entry.isValid, byName.updateValue(entry, forKey: entry.name) == nil,
                  embedded.updateValue(entry, forKey: entry.id) == nil else {
                throw Failure.invalid
            }
        }
        var pages = Set<String>()
        var names = Set<String>()
        var seen = Set<String>()
        var edits = [ReaderPDFMarkEdit]()
        var budget = 1_000_000
        let annotations = try ReaderPDFAnnotationSource(catalog)
        for (offset, number) in indices.enumerated() {
            try Task.checkCancellation()
            guard let number else { continue }
            guard (1...ReaderPDFAnchor.maximumPages).contains(number) else { throw Failure.invalid }
            let pageID: String
            if let selected {
                guard selected.indices.contains(number - 1) else { throw Failure.invalid }
                pageID = selected[number - 1]
            } else { pageID = ReaderPDFAnchor.originalID(at: number - 1) }
            guard pages.insert(pageID).inserted else { throw Failure.invalid }
            try annotations.forEachAnnotation(on: offset + 1, inspectName: { name in
                budget -= 1
                guard budget >= 0 else { throw Failure.invalid }
                if byName[name] != nil || UUID(uuidString: name) != nil {
                    guard names.insert(name).inserted else { throw Failure.invalid }
                }
            }) { record, dictionary in
                guard let name = record.name else { return }
                if let entry = byName[name] {
                    guard entry.pageID == pageID, seen.insert(name).inserted else { throw Failure.invalid }
                    guard let mark = byID[entry.id], versions[entry.id] == entry.version else { return }
                    guard (mark.pageID ?? ReaderPDFAnchor.originalID(at: mark.pageIndex)) == pageID else {
                        throw Failure.conflict
                    }
                    if let updated = ReaderPDFAnnotations.fileRevision(of: mark, record: record), updated != mark {
                        edits.append(.init(before: mark, after: updated))
                    }
                } else if let mark = ReaderPDFAnnotations.newFileMark(record, in: dictionary, pageID: pageID,
                              index: ReaderPDFAnchor.originalIndex(of: pageID) ?? number - 1, scope: scope) {
                    guard embedded[mark.id] == nil, byID[mark.id] == nil, try !isReserved(mark.id) else {
                        throw Failure.conflict
                    }
                    edits.append(.init(before: nil, after: mark))
                }
            }
        }
        for entry in entries where pages.contains(entry.pageID) && !seen.contains(entry.name) {
            // A protected or malformed annotation filtered by the catalog is
            // not a deletion. Never infer deletion from an unreadable entry.
            guard !names.contains(entry.name) else { throw Failure.invalid }
            if let mark = byID[entry.id], versions[entry.id] == entry.version {
                edits.append(.init(before: mark, after: nil))
            }
        }
        self.edits = edits
        self.embedded = embedded
    }
}

/// Keep annotation indices tied to the exact bytes inspected by the catalog.
struct ReaderPDFAnnotationSource {
    private let catalog: PDFCatalogSource
    private let document: PDFDocumentRef

    init(_ catalog: PDFCatalogSource) throws {
        guard !catalog.isLocked, !catalog.isEncrypted else { throw ReaderFailure.unsupportedPDFEdit }
        self.catalog = catalog
        document = try PDFDocumentRef(data: catalog.sourceData)
        guard document.numberOfPages == catalog.pageCount else { throw ReaderFailure.unsupportedPDFEdit }
    }

    func forEachAnnotation(on number: Int, inspectName: ((String) throws -> Void)? = nil,
                           _ visit: (PDFCatalogAnnotation, PDFObjectRef) throws -> Void) throws {
        let items = document.page(at: number)?.dictionary["Annots"]
        try catalog.forEachAnnotation(on: number, inspectName: inspectName) { record, _ in
            guard let item = items?[record.index], item["Subtype"]?.name == record.subtype else {
                throw ReaderFailure.unsupportedPDFEdit
            }
            try visit(record, item)
        }
    }
}
