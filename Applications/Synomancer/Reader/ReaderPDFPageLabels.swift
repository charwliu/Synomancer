@_spi(PDFRendering) import PDFCore
import PDF

extension PDFPageLabels {
    static func ranges(in document: PDFDocumentRef?) throws -> [LabelRange] {
        guard let document else { throw ReaderFailure.unsupportedPDFEdit }
        do { return try document.labelRanges() }
        catch { throw ReaderFailure.unsupportedPDFEdit }
    }
}
