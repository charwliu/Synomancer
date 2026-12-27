import PDFKit
import PDFLabelCore

public typealias PDFPageLabels = PDFLabelCore.PDFPageLabels

extension PDFPageLabels {
    public static func read(in document: PDFDocument) throws(LabelError) -> [LabelRange] {
        try read(pageCount: document.pageCount) { document.page(at: $0)?.pageRef }
    }
}
