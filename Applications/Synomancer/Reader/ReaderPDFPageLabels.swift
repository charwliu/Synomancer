import PDFKit
import SwiftPDF

extension ReaderPDFPageLabels {
    static func ranges(in document: PDFDocument) throws -> [LabelRange] {
        do { return try read(in: document) }
        catch { throw ReaderFailure.unsupportedPDFEdit }
    }
}
