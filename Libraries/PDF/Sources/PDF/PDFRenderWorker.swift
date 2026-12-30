@_spi(PDFRendering) import PDFCore
import CoreGraphics
import Foundation
import os

/// The original document stays with the caller. Each slot serializes its
/// own native revision, including while a cancelled draw drains.
actor PDFRenderWorker {
    private var session: UUID?
    private var document: PDFDocumentRef?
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
            document = try? PDFDocumentRef(data: Data(contentsOf: url, options: .mappedIfSafe))
        }
        guard let document else { return nil }
        guard !Task.isCancelled, let page = document.page(at: spec.index + 1),
              let box = PDFDisplayBox(rawValue: spec.box),
              let rotation = Int32(exactly: spec.rotation),
              let geometry = try? PageGeometry(page, box: box, rotation: rotation) else { return nil }
        let region = spec.sample
        return try? PDFSurface.draw(width: Int(region.width), height: Int(region.height), stride: spec.stride,
                                     alpha: .noneSkipLast, space: CGColorSpace(name: CGColorSpace.sRGB)!) { context in
            context.saveGState()
            context.setFillColor(gray: 1, alpha: 1)
            context.fill(CGRect(origin: .zero, size: region.size))
            context.restoreGState()
            context.translateBy(x: -region.minX, y: region.maxY - spec.size.height)
            context.scaleBy(x: spec.size.width / geometry.size.width, y: spec.size.height / geometry.size.height)
            context.translateBy(x: 0, y: geometry.size.height)
            context.scaleBy(x: 1, y: -1)
            context.concatenate(geometry.userToPage)
            let signpost = OSSignpostID(log: readerPDFRenderLog)
            os_signpost(.begin, log: readerPDFRenderLog, name: "Raster", signpostID: signpost,
                        "bytes=%d", spec.bytes)
            defer { os_signpost(.end, log: readerPDFRenderLog, name: "Raster", signpostID: signpost) }
            try PDFPageDrawing.replay(page, box: box, mode: .omitted, in: context)
        }
    }
}

extension PDFRenderWorker {
    func drawMarkup(_ key: PDFOverlayKey, recording: Data) -> PDFSurface? {
        autoreleasepool {
            guard let document = try? PDFDocumentRef(data: recording), let page = document.page(at: 1) else { return nil }
            let signpost = OSSignpostID(log: readerPDFRenderLog)
            os_signpost(.begin, log: readerPDFRenderLog, name: "MarkupRaster", signpostID: signpost)
            defer { os_signpost(.end, log: readerPDFRenderLog, name: "MarkupRaster", signpostID: signpost) }
            return try? key.bitmap { try PDFPageDrawing.replay(page, box: .mediaBox, mode: .omitted, in: $0) }
        }
    }
}
