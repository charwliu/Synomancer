import PDFRenderer
@_spi(PDFRendering) import PDFCore
import Foundation
import GraphicsCore

public typealias PDFViewerRecognition = @Sendable (PDFOCRInput) async throws -> [PDFOCRLine]

extension PDFRedactedCopy {
    /// Only the sanitized document is rendered. Never pass original text, objects or pixels to recognition.
    public func searchableData(using recognize: PDFViewerRecognition,
                               progress: @Sendable (Int, Int) async -> Void = { _, _ in }) async throws -> Data {
        let reader = try PDFReadingDocument(data: data)
        let document = try PDFDocumentRef(data: data)
        PDFMetalDocument.installPageDrawing()
        var pages = [Int: [PDFOCRLine]]()
        var remaining = 2_000_000
        for page in 1...reader.count {
            try Task.checkCancellation()
            await progress(page, reader.count)
            guard let source = document.page(at: page) else { throw PDFUnsupported("OCR page") }
            let region = try PDFPageRaster.ScanRegion(source, region: nil, maximumSide: 2600, maximumScale: 4)
            let lines = try await recognize(region.render(source, number: page))
            guard lines.count <= 8192 else { throw PDFUnsupported("redaction OCR line limit") }
            for line in lines {
                try Task.checkCancellation()
                // Cover both ascent and descent, including angled baselines and rounding in the text writer.
                let dx = line.end.x - line.start.x, dy = line.end.y - line.start.y
                let length = hypot(dx, dy)
                guard length.isFinite, length > 0, line.height.isFinite, line.height > 0 else {
                    throw PDFUnsupported("redaction OCR geometry")
                }
                // Vision places the baseline at 15% of line height. Include the OCR font's
                // full descriptor box (-200...900 units) as well as the recognized rectangle.
                let extent = max(0.01, line.height)
                guard try !intersectsOCRMask(page: page, start: line.start, dx: dx, dy: dy,
                                             length: length, height: extent) else { continue }
                remaining -= line.text.unicodeScalars.count
                guard remaining >= 0 else { throw PDFUnsupported("redaction OCR text limit") }
                pages[page, default: []].append(line)
            }
        }
        try Task.checkCancellation()
        guard !pages.isEmpty else { throw PDFUnsupported("No text recognized outside redactions") }
        let bytes = try PDFOCRTextLayer.write(into: data, pages: pages)
        guard bytes.count <= 512 << 20 else { throw PDFUnsupported("redaction output size") }
        return bytes
    }
}
