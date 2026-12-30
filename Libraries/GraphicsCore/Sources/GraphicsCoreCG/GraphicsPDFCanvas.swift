import CoreGraphics
import Foundation

/// Drawing-only bridge for sanitized output. Never opens a source document.
@_spi(PDFRendering) public final class GraphicsPDFCanvas {
    private let buffer: NSMutableData
    private var context: CGContext?

    public init?() {
        let data = NSMutableData()
        guard let consumer = CGDataConsumer(data: data),
              let context = CGContext(consumer: consumer, mediaBox: nil, nil) else { return nil }
        self.buffer = data
        self.context = context
    }

    deinit { context?.closePDF() }

    public var byteCount: Int { buffer.length }

    public func drawPage<Result>(in bounds: CGRect, _ draw: (CGContext) throws -> Result) throws -> Result {
        guard let context else { throw CocoaError(.fileWriteUnknown) }
        var box = bounds
        let data = Data(bytes: &box, count: MemoryLayout<CGRect>.size)
        context.beginPDFPage([kCGPDFContextMediaBox: data] as CFDictionary)
        defer { context.endPDFPage() }
        return try draw(context)
    }

    public func finish() -> Data {
        context?.closePDF()
        context = nil
        return buffer as Data
    }
}
