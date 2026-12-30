import CoreGraphics
import Foundation

/// Drawing-only output bridge. Never opens a source document.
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
        return try Self.drawPage(in: context, bounds: bounds, draw)
    }

    /// Stream raster print jobs without keeping the document in memory.
    public final class ImageFile {
        private var context: CGContext?

        public init?(url: URL) {
            guard let consumer = CGDataConsumer(url: url as CFURL),
                  let context = CGContext(consumer: consumer, mediaBox: nil, nil) else { return nil }
            self.context = context
        }

        public func append(_ image: CGImage, in bounds: CGRect) throws {
            guard let context else { throw CocoaError(.fileWriteUnknown) }
            GraphicsPDFCanvas.drawPage(in: context, bounds: bounds) { $0.draw(image, in: bounds) }
        }

        public func close() {
            context?.closePDF()
            context = nil
        }

        deinit { close() }
    }

    private static func drawPage<Result>(in context: CGContext, bounds: CGRect,
                                        _ draw: (CGContext) throws -> Result) rethrows -> Result {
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
