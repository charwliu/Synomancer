import CoreGraphics
import Foundation
import PDFKit

enum ReaderPDFEditing {
    enum Change {
        case rotate(Set<String>, Int)
        case delete(Set<String>)
        case move(Set<String>, Direction)
        case blank(after: String)
        case insert(PDFDocument, after: String)
        case retain(Set<String>)
    }

    enum Direction { case earlier, later }

    static func isProtected(_ document: PDFDocument) -> Bool {
        if document.isLocked || document.isEncrypted { return true }
        if let catalog = document.documentRef?.catalog {
            var permissions: CGPDFDictionaryRef?
            if CGPDFDictionaryGetDictionary(catalog, "Perms", &permissions) { return true }
        }
        return (0..<document.pageCount).contains { index in
            document.page(at: index)?.annotations.contains { $0.widgetFieldType == .signature } ?? false
        }
    }

    static func apply(_ change: Change, document: PDFDocument, pageIDs: [String]) throws -> [String] {
        guard !isProtected(document), document.allowsDocumentAssembly, pageIDs.count == document.pageCount,
              pageIDs.count <= ReaderPDFRevision.maximumPages else { throw ReaderFailure.unsupportedPDFEdit }
        var updated = pageIDs
        switch change {
        case .rotate(let ids, let degrees):
            guard degrees == -90 || degrees == 90 else { throw ReaderFailure.unsupportedPDFEdit }
            for (index, id) in pageIDs.enumerated() where ids.contains(id) {
                guard let page = document.page(at: index) else { throw ReaderFailure.unsupportedPDFEdit }
                page.rotation = (page.rotation + degrees + 360) % 360
            }
        case .delete(let ids):
            let retained = pageIDs.filter { !ids.contains($0) }
            guard !retained.isEmpty else { throw ReaderFailure.unsupportedPDFEdit }
            for index in pageIDs.indices.reversed() where ids.contains(pageIDs[index]) {
                document.removePage(at: index)
            }
            updated = retained
        case .retain(let ids):
            return try apply(.delete(Set(pageIDs).subtracting(ids)), document: document, pageIDs: pageIDs)
        case .move(let ids, let direction):
            switch direction {
            case .earlier:
                for index in updated.indices.dropFirst() where
                    ids.contains(updated[index]) && !ids.contains(updated[index - 1]) {
                    document.exchangePage(at: index, withPageAt: index - 1)
                    updated.swapAt(index, index - 1)
                }
            case .later:
                for index in updated.indices.dropLast().reversed() where
                    ids.contains(updated[index]) && !ids.contains(updated[index + 1]) {
                    document.exchangePage(at: index, withPageAt: index + 1)
                    updated.swapAt(index, index + 1)
                }
            }
        case .blank(let following):
            guard let index = pageIDs.firstIndex(of: following), let page = document.page(at: index),
                  pageIDs.count < ReaderPDFRevision.maximumPages else { throw ReaderFailure.unsupportedPDFEdit }
            let blank = try blankPage(in: page.bounds(for: .mediaBox))
            blank.rotation = page.rotation
            document.insert(blank, at: index + 1)
            updated.insert(UUID().uuidString, at: index + 1)
        case .insert(let incoming, let following):
            guard let index = pageIDs.firstIndex(of: following), !isProtected(incoming),
                  incoming.allowsDocumentAssembly, incoming.pageCount > 0,
                  pageIDs.count + incoming.pageCount <= ReaderPDFRevision.maximumPages
            else { throw ReaderFailure.unsupportedPDFEdit }
            let copies: [PDFPage] = try (0..<incoming.pageCount).map {
                guard let page = incoming.page(at: $0)?.copy() as? PDFPage else {
                    throw ReaderFailure.unsupportedPDFEdit
                }
                return page
            }
            for (offset, copy) in copies.enumerated() {
                document.insert(copy, at: index + offset + 1)
                updated.insert(UUID().uuidString, at: index + offset + 1)
            }
        }
        return updated
    }

    private static func blankPage(in bounds: CGRect) throws -> PDFPage {
        guard !bounds.isNull, !bounds.isEmpty,
              [bounds.minX, bounds.minY, bounds.width, bounds.height].allSatisfy(\.isFinite)
        else { throw ReaderFailure.unsupportedPDFEdit }
        let buffer = NSMutableData()
        var mediaBox = bounds
        guard let consumer = CGDataConsumer(data: buffer),
              let context = CGContext(consumer: consumer, mediaBox: &mediaBox, nil)
        else { throw ReaderFailure.unsupportedPDFEdit }
        context.beginPDFPage(nil)
        context.endPDFPage()
        context.closePDF()
        guard let page = PDFDocument(data: buffer as Data)?.page(at: 0)?.copy() as? PDFPage else {
            throw ReaderFailure.unsupportedPDFEdit
        }
        return page
    }
}
