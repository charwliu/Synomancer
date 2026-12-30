// SDK-only comparison worker for run-pdf-rendering-tests.sh.
import CoreGraphics
import Foundation
import os

/// The original document stays with the caller. Each slot serializes its
/// own drawing handle, including while a cancelled Quartz draw drains.
actor PDFRenderWorker {
    private var session: UUID?
    private var document: CGPDFDocument?
    private var scopedURL: URL?

    func close(_ id: UUID) {
        guard id == session else { return }
        document = nil
        session = nil
        scopedURL?.stopAccessingSecurityScopedResource()
        scopedURL = nil
    }

    func draw(_ spec: PDFRaster, url: URL) -> PDFSurface? {
        autoreleasepool { rasterize(spec, url: url) }
    }

    private func rasterize(_ spec: PDFRaster, url: URL) -> PDFSurface? {
        if session != spec.session {
            if let session { close(session) }
            session = spec.session
            if url.startAccessingSecurityScopedResource() { scopedURL = url }
            document = CGPDFDocument(url as CFURL)
        }
        guard let document, document.isUnlocked else { return nil }
        guard !Task.isCancelled, let page = document.page(at: spec.index + 1),
              let box = CGPDFBox(rawValue: Int32(spec.box)) else { return nil }
        let region = spec.sample
        let rotation = Int32(spec.rotation) - page.rotationAngle
        // Normalize the rotated box explicitly. Quartz can center an
        // unscaled page inside a larger destination rectangle.
        let bounds = page.getBoxRect(box).intersection(page.getBoxRect(.mediaBox))
        guard !bounds.isEmpty else { return nil }
        let transform = page.getDrawingTransform(box, rect: bounds, rotate: rotation, preserveAspectRatio: true)
        let mapped = bounds.applying(transform).standardized
        guard !mapped.isEmpty else { return nil }
        guard !Task.isCancelled else { return nil }
        return PDFSurface.draw(width: Int(region.width), height: Int(region.height), stride: spec.stride,
                                     alpha: .noneSkipLast, space: CGColorSpace(name: CGColorSpace.sRGB)!) { context in
            context.saveGState()
            context.setFillColor(gray: 1, alpha: 1)
            context.fill(CGRect(origin: .zero, size: region.size))
            context.restoreGState()
            context.translateBy(x: -region.minX, y: region.maxY - spec.size.height)
            context.scaleBy(x: spec.size.width / mapped.width, y: spec.size.height / mapped.height)
            context.translateBy(x: -mapped.minX, y: -mapped.minY)
            context.concatenate(transform)
            let signpost = OSSignpostID(log: readerPDFRenderLog)
            os_signpost(.begin, log: readerPDFRenderLog, name: "Raster", signpostID: signpost,
                        "bytes=%d", spec.bytes)
            context.drawPDFPage(page)
            os_signpost(.end, log: readerPDFRenderLog, name: "Raster", signpostID: signpost)
        }
    }
}

extension PDFRenderWorker {
    func drawMarkup(_ key: PDFOverlayKey, recording: Data) -> PDFSurface? {
        autoreleasepool {
            guard let provider = CGDataProvider(data: recording as CFData),
                  let document = CGPDFDocument(provider), let page = document.page(at: 1) else { return nil }
            let signpost = OSSignpostID(log: readerPDFRenderLog)
            os_signpost(.begin, log: readerPDFRenderLog, name: "MarkupRaster", signpostID: signpost)
            defer { os_signpost(.end, log: readerPDFRenderLog, name: "MarkupRaster", signpostID: signpost) }
            return key.bitmap { $0.drawPDFPage(page) }
        }
    }
}
