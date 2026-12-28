import CoreGraphics
import PDF

extension PDFPageLabels {
    static func ranges(pageCount: Int, pageAt: (Int) -> CGPDFPage?) throws -> [LabelRange] {
        do { return try read(pageCount: pageCount, pageAt: pageAt) }
        catch { throw ReaderFailure.unsupportedPDFEdit }
    }
}
