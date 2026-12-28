import CoreGraphics
import Foundation
import PDFCatalogCore

/// A new image-only document. Page numbers start at one. Both input rectangles
/// and output masks are in their respective PDF files' bottom-left user spaces.
public struct PDFRedactedCopy: Sendable {
    public enum Style: Sendable { case blackout, erase }
    public let data: Data
    public let masks: [Int: [CGRect]]

    public init(source: Data, pageCount: Int, regions: [Int: [CGRect]], style: Style) throws {
        let original = try PDFEditingDocument.open(source)
        guard original.numberOfPages == pageCount, try PDFCatalogInspection(original).allowsEditing,
              !regions.isEmpty, regions.count <= pageCount else { throw PDFUnsupported("redaction source") }
        var budget = 10_000
        for (number, rects) in regions {
            guard (1...pageCount).contains(number), !rects.isEmpty, rects.count <= budget else {
                throw PDFUnsupported("redaction selection")
            }
            budget -= rects.count
        }

        // Flatten visible appearances once. This intermediate revision must never be exported.
        let drawing: CGPDFDocument
        if let flattened = try drawingSource(source, document: original, pages: 1...pageCount, printing: false) {
            drawing = try PDFEditingDocument.open(flattened)
        } else {
            drawing = original
        }
        let buffer = NSMutableData()
        guard let consumer = CGDataConsumer(data: buffer),
              let output = CGContext(consumer: consumer, mediaBox: nil, nil) else {
            throw PDFUnsupported("redaction output")
        }
        var closed = false
        defer { if !closed { output.closePDF() } }
        var applied = [Int: [CGRect]]()
        for number in 1...pageCount {
            try Task.checkCancellation()
            try autoreleasepool {
                let page = try require(drawing.page(at: number))
                let geometry = try PageGeometry(page)
                var paper = CGRect(origin: .zero, size: geometry.size)
                let scale = min(300 / 72, 4096 / max(paper.width, paper.height))
                let width = max(1, Int(ceil(paper.width * scale)))
                let height = max(1, Int(ceil(paper.height * scale)))
                guard let bitmap = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                              bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                              bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else {
                    throw PDFUnsupported("redaction bitmap")
                }
                let sx = CGFloat(width) / paper.width, sy = CGFloat(height) / paper.height
                let transform = geometry.userToPage.concatenating(
                    CGAffineTransform(a: 1, b: 0, c: 0, d: -1, tx: 0, ty: paper.height))
                bitmap.scaleBy(x: sx, y: sy)
                bitmap.setFillColor(gray: 1, alpha: 1)
                bitmap.fill(paper)
                bitmap.saveGState()
                bitmap.concatenate(transform)
                bitmap.clip(to: geometry.userBounds)
                bitmap.drawPDFPage(page)
                bitmap.restoreGState()
                bitmap.setShouldAntialias(false)
                bitmap.setBlendMode(.copy)
                bitmap.setFillColor(gray: style == .blackout ? 0 : 1, alpha: 1)
                for rect in regions[number] ?? [] {
                    guard [rect.minX, rect.minY, rect.maxX, rect.maxY].allSatisfy({ $0.isFinite && abs($0) <= 1e7 }),
                          !rect.isEmpty else { throw PDFUnsupported("redaction bounds") }
                    let clipped = rect.intersection(geometry.userBounds)
                    guard !clipped.isEmpty else { throw PDFUnsupported("redaction outside crop") }
                    // Include every touched pixel and one extra pixel on each side.
                    let pixels = clipped.applying(transform).applying(CGAffineTransform(scaleX: sx, y: sy))
                    let mask = pixels.integral.insetBy(dx: -1, dy: -1)
                        .applying(CGAffineTransform(scaleX: 1 / sx, y: 1 / sy)).intersection(paper)
                    guard !mask.isEmpty else { throw PDFUnsupported("empty redaction") }
                    bitmap.fill(mask)
                    applied[number, default: []].append(mask)
                }
                let image = try require(bitmap.makeImage())
                let box = Data(bytes: &paper, count: MemoryLayout<CGRect>.size)
                output.beginPDFPage([kCGPDFContextMediaBox: box] as CFDictionary)
                output.draw(image, in: paper)
                output.endPDFPage()
            }
            guard buffer.length < 512 << 20 else { throw PDFUnsupported("redaction output size") }
        }
        output.closePDF()
        closed = true
        try Task.checkCancellation()
        let bytes = buffer as Data
        guard bytes.count <= 512 << 20, try PDFEditingDocument.open(bytes).numberOfPages == pageCount else {
            throw PDFUnsupported("redaction verification")
        }
        data = bytes
        masks = applied
    }
}
