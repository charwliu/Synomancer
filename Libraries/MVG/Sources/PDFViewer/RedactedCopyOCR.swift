import PDFRenderer
@_spi(PDFRendering) import PDFCore
import Foundation

public typealias PDFViewerRecognition = @Sendable (PDFOCRInput) async throws -> [PDFOCRLine]

extension PDFRedactedCopy {
    /// Only the sanitized document is rendered. Never pass original text, objects or pixels to recognition.
    public func searchableData(using recognize: PDFViewerRecognition,
                               progress: @Sendable (Int, Int) async -> Void = { _, _ in }) async throws -> Data {
        let reader = try PDFReadingDocument(data: data)
        let renderer = try PDFMetalDocument(viewerData: data, password: nil)
        var pages = [Int: [PDFOCRLine]]()
        var remaining = 2_000_000
        for page in 1...reader.count {
            try Task.checkCancellation()
            await progress(page, reader.count)
            let geometry = try await reader.geometry(page)
            let size = geometry.size
            let width = size.width * min(4, 2600 / max(size.width, size.height))
            let image = try await renderer.pageImage(page: page, width: width, size: size,
                annotations: .omitted)
            let lines = try await recognize(PDFOCRInput(page: page, image: image, geometry: geometry, words: []))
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
                let transform = CGAffineTransform(a: dx / length, b: dy / length,
                    c: -dy / length, d: dx / length, tx: line.start.x, ty: line.start.y)
                let bounds = CGRect(x: 0, y: -0.2 * extent, width: length, height: 1.1 * extent)
                    .applying(transform).insetBy(dx: -0.1, dy: -0.1)
                guard !(masks[page] ?? []).contains(where: { $0.intersects(bounds) }) else { continue }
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
