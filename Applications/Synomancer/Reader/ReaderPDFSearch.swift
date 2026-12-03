import Foundation
import PDFKit

actor ReaderPDFSearchPages {
    private let file: URL
    private var document: PDFDocument?

    init(file: URL) { self.file = file }

    func passages(on index: Int) throws -> [String] {
        try Task.checkCancellation()
        let source: PDFDocument
        if let document {
            source = document
        } else {
            guard let opened = PDFDocument(url: file), !opened.isEncrypted, opened.allowsCopying
            else { throw ReaderFailure.missingBook }
            source = opened
            document = opened
        }
        guard let page = source.page(at: index) else { throw ReaderFailure.missingBook }
        return page.string.map { [$0] } ?? []
    }
}
