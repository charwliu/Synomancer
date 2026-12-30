import GraphicsCore
@_spi(PDFRendering) import PDFCore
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
        let region = spec.sampleRect
        let signpost = OSSignpostID(log: readerPDFRenderLog)
        os_signpost(.begin, log: readerPDFRenderLog, name: "Raster", signpostID: signpost, "bytes=%d", spec.bytes)
        defer { os_signpost(.end, log: readerPDFRenderLog, name: "Raster", signpostID: signpost) }
        return surface(page, geometry, size: spec.pixelSize, region: region, stride: spec.stride, opaque: true)
    }

    private func surface(_ page: PDFPageRef, _ geometry: PageGeometry, size: Size2D, region: Rect2D,
                         stride: Int, opaque: Bool) -> PDFSurface? {
        guard let columns = Int(exactly: size.width), let rows = Int(exactly: size.height),
              let x = Int(exactly: region.origin.x), let y = Int(exactly: region.origin.y),
              let width = Int(exactly: region.size.width), let height = Int(exactly: region.size.height),
              let pixels = try? PDFPageRaster.tile(page, geometry: geometry, columns: columns, rows: rows,
                                                   x: x, y: y, width: width, height: height, opaque: opaque)
        else { return nil }
        return PDFSurface.copy(width: width, height: height, stride: stride, opaque: opaque,
                               bytes: pixels.bytes, rowBytes: pixels.bytesPerRow)
    }
}

extension PDFRenderWorker {
    func drawMarkup(_ key: PDFOverlayKey, recording: Data) -> PDFSurface? {
        autoreleasepool {
            guard let document = try? PDFDocumentRef(data: recording), let page = document.page(at: 1) else { return nil }
            let signpost = OSSignpostID(log: readerPDFRenderLog)
            os_signpost(.begin, log: readerPDFRenderLog, name: "MarkupRaster", signpostID: signpost)
            defer { os_signpost(.end, log: readerPDFRenderLog, name: "MarkupRaster", signpostID: signpost) }
            guard let geometry = try? PageGeometry(page, box: .mediaBox) else { return nil }
            return surface(page, geometry, size: key.paper.pixelSize, region: key.cropRect, stride: key.stride, opaque: false)
        }
    }
}
