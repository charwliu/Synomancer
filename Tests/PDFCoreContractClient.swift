// External client compiled only against the standalone PDF package products.
import Foundation
import PDF
import PDFCatalogCore
import PDFCore
import PDFLabelCore

func editedCopy(of data: Data, at url: URL, query: String) throws -> Data? {
    guard let document = PDFDocument(data: data), let page = document.page(at: 0) else { return nil }
    let matches: [PDFSelection] = document.findString(query, withOptions: .caseInsensitive)
    if let match = matches.first, match.pages.contains(page) {
        let annotation = PDFAnnotation(bounds: match.bounds(for: page), forType: .highlight, withProperties: nil)
        page.addAnnotation(annotation)
    }
    if let catalog = PDFCatalogCore.PDFCatalogSource(url: url, data: data) {
        let _: PDFDocumentRef? = catalog.documentRef
        _ = try catalog.inspection()
    }
    let _: PDFLabelCore.PDFPageLabels.Type = PDF.PDFPageLabels.self
    return document.dataRepresentation()
}
