import PDFKit
import SwiftPDF

extension PDFPageLabels {
    static func ranges(in document: PDFDocument) throws -> [LabelRange] {
        do { return try read(in: document) }
        catch { throw ReaderFailure.unsupportedPDFEdit }
    }
}
