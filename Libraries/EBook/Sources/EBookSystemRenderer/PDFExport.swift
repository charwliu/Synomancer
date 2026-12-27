import CoreGraphics
import Foundation
#if EBOOK_HB_ONLY
import EBookLayoutHB
@_spi(Reader) import EBookHB
#else
import EBookLayout
@_spi(Reader) import EBook
#endif

extension SystemPageRenderer {
    /// Export complete layout pages in reading order, without a screen crop or selection.
    /// Use live layout drawing so that HB glyphs retain their searchable PDF text layer.
    public func pdfData(for layout: EBookLayout, pages: Range<Int>? = nil) throws -> Data {
        let range = pages ?? layout.pages.indices
        guard !range.isEmpty, range.lowerBound >= 0, range.upperBound <= layout.pages.count else {
            throw EBookError.invalidIndex
        }
        let buffer = NSMutableData()
        var paper = CGRect(origin: .zero, size: layout.pages[range.lowerBound].size)
        guard let consumer = CGDataConsumer(data: buffer as CFMutableData),
              let pdf = CGContext(consumer: consumer, mediaBox: &paper, nil) else {
            throw EBookError.invalidConfiguration
        }
        do {
            defer { pdf.closePDF() }
            for index in range {
                try Task.checkCancellation()
                let size = layout.pages[index].size
                guard size.width.isFinite, size.height.isFinite, size.width > 0, size.height > 0 else {
                    throw EBookError.invalidConfiguration
                }
                var box = CGRect(origin: .zero, size: size)
                let bytes = Data(bytes: &box, count: MemoryLayout<CGRect>.size)
                pdf.beginPDFPage([kCGPDFContextMediaBox: bytes] as CFDictionary)
                pdf.translateBy(x: 0, y: size.height)
                pdf.scaleBy(x: 1, y: -1)
                draw(EBookNativePage(layout: layout, index: index), in: pdf)
                pdf.endPDFPage()
            }
        }
        try Task.checkCancellation()
        return buffer as Data
    }
}
