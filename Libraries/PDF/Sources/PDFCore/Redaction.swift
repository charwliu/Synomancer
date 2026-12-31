import CoreGraphics
import Foundation
@_spi(PDFRendering) @_spi(Rendering) import GraphicsCore

/// A new document with no source objects or text layer. Page numbers start at one. Both input rectangles
/// and output masks are in their respective PDF files' bottom-left user spaces.
public struct PDFRedactedCopy: Sendable {
    public enum Style: Sendable { case blackout, erase }
    public struct Resolution: RawRepresentable, Hashable, Sendable {
        public let rawValue: Int
        public init?(rawValue: Int) {
            guard rawValue >= 0 else { return nil }
            self.rawValue = rawValue
        }

        public static let native = Resolution(rawValue: 0)!
        public static let dpi300 = Resolution(rawValue: 300)!
        public static let dpi600 = Resolution(rawValue: 600)!
        public static let dpi1200 = Resolution(rawValue: 1200)!
    }
    public let data: Data
    public let maskBounds: [Int: [Rect2D]]
    public var masks: [Int: [CGRect]] { maskBounds.mapValues { $0.map(\.platform) } }

    @_disfavoredOverload public init(source: Data, pageCount: Int, regions: [Int: [CGRect]], style: Style) throws {
        try self.init(source: source, pageCount: pageCount, regions: regions, style: style,
                      resolution: .native, renderBody: nil)
    }

    @_spi(PDFRendering) @_disfavoredOverload public init(source: Data, pageCount: Int, regions: [Int: [CGRect]], style: Style,
                                    resolution: Resolution, renderBody: PDFPageRaster.Driver?) throws {
        try self.init(source: source, pageCount: pageCount, regions: regions.mapValues { $0.map(Rect2D.init) },
                      style: style, resolution: resolution, renderBody: renderBody)
    }

    public init(source: Data, pageCount: Int, regions: [Int: [Rect2D]], style: Style) throws {
        try self.init(source: source, pageCount: pageCount, regions: regions, style: style,
                      resolution: .native, renderBody: nil)
    }

    @_spi(PDFRendering) public init(source: Data, pageCount: Int, regions: [Int: [Rect2D]], style: Style,
                                    resolution: Resolution, renderBody: PDFPageRaster.Driver?) throws {
        let original = try PDFEditingDocument.editableReference(source)
        guard original.numberOfPages == pageCount,
              !regions.isEmpty, regions.count <= pageCount else { throw PDFUnsupported("redaction source") }
        var budget = 10_000
        for (number, rects) in regions {
            guard (1...pageCount).contains(number), !rects.isEmpty, rects.count <= budget else {
                throw PDFUnsupported("redaction selection")
            }
            budget -= rects.count
        }

        // Flatten visible appearances once. This intermediate revision must never be exported.
        let drawing: PDFDocumentRef
        if let flattened = try drawingSource(source, document: original, pages: 1...pageCount, printing: false) {
            drawing = try PDFDocumentRef(data: flattened)
        } else {
            drawing = original
        }
        try self.init(drawing: { number in
            drawing.page(at: number)
        }, pages: 1...pageCount, regions: regions, style: style,
                      resolution: resolution, annotations: .omitted, displayZoom: nil, renderBody: renderBody)
    }

    static func resolvedLayers(_ document: PDFDocumentRef, pages: ClosedRange<Int>, annotations: AnnotationMode,
                               displayZoom: Double? = nil) throws -> Data {
        guard document.catalog.store.authenticatedProtection == nil, pages.lowerBound > 0,
              pages.upperBound <= document.numberOfPages else { throw PDFUnsupported("layer drawing source") }
        return try Self(drawing: { document.page(at: $0) }, pages: pages,
                        regions: [:], style: .erase, resolution: .native, annotations: annotations, displayZoom: displayZoom).data
    }

    private init(drawing: (Int) -> PDFPageRef?, pages: ClosedRange<Int>, regions: [Int: [Rect2D]], style: Style,
                 resolution: Resolution, annotations: AnnotationMode, displayZoom: Double?,
                 renderBody: PDFPageRaster.Driver? = nil) throws {
        let canvas = try PDFOutput()
        let cache = PageFontCache()
        var applied = [Int: [Rect2D]]()
        for number in pages {
            try Task.checkCancellation()
            try autoreleasepool {
                let page = try require(drawing(number))
                let geometry = try PageGeometry(page)
                let paper = Rect2D(origin: .zero, size: geometry.pageSize)
                if resolution == .native {
                    let flip = Affine2D(a: 1, b: 0, c: 0, d: -1, tx: 0, ty: paper.height)
                    let masks = try (regions[number] ?? []).map { rect in
                        guard [rect.minX, rect.minY, rect.maxX, rect.maxY].allSatisfy({ $0.isFinite && abs($0) <= 1e7 }),
                              !rect.isEmpty else { throw PDFUnsupported("redaction bounds") }
                        let clipped = rect.intersection(geometry.bounds2D)
                        guard !clipped.isEmpty else { throw PDFUnsupported("redaction outside crop") }
                        return clipped.applying(geometry.pageTransform).insetBy(dx: -0.01, dy: -0.01).intersection(paper)
                    }
                    if !masks.isEmpty { applied[number] = masks.map { $0.applying(flip) } }
                    do {
                        let program = try PageProgram(source: .stored(page), geometry: geometry, cache: cache, annotations: annotations,
                                                      displayZoom: displayZoom, redactionCuts: masks)
                        try canvas.drawPage(in: paper) { output in
                            output.concatenate(flip)
                            try program.writeRedacted(to: output, masks: masks, style: style)
                        }
                    } catch let error as PDFUnsupported {
                        throw PDFUnsupported("Native redaction failed on page \(number). \(error)")
                    }
                    return
                }
                let scale = Double(resolution.rawValue) / 72
                // Check floating-point dimensions before converting arbitrary DPI values to Int.
                let columns = ceil(paper.width * scale)
                let rows = ceil(paper.height * scale)
                guard columns > 0, rows > 0, columns * rows <= Double(256 << 20) else {
                    throw PDFUnsupported("redaction page pixel budget on page \(number)")
                }
                let width = Int(columns), height = Int(rows)
                let sx = Double(width) / paper.width, sy = Double(height) / paper.height
                let transform = geometry.pageTransform.concatenating(
                    Affine2D(a: 1, b: 0, c: 0, d: -1, tx: 0, ty: paper.height))
                var masks = [Rect2D]()
                var pixelMasks = [Rect2D]()
                for rect in regions[number] ?? [] {
                    guard [rect.minX, rect.minY, rect.maxX, rect.maxY].allSatisfy({ $0.isFinite && abs($0) <= 1e7 }),
                          !rect.isEmpty else { throw PDFUnsupported("redaction bounds") }
                    let clipped = rect.intersection(geometry.bounds2D)
                    guard !clipped.isEmpty else { throw PDFUnsupported("redaction outside crop") }
                    // Include every touched pixel and one extra pixel on each side.
                    let pixels = clipped.applying(transform).applying(Affine2D(scaleX: sx, y: sy))
                    let expanded = pixels.integral.insetBy(dx: -1, dy: -1)
                    pixelMasks.append(.init(origin: .init(x: expanded.minX, y: Double(height) - expanded.maxY),
                                            size: .init(width: expanded.width, height: expanded.height)))
                    let mask = expanded
                        .applying(Affine2D(scaleX: 1 / sx, y: 1 / sy)).intersection(paper)
                    guard !mask.isEmpty else { throw PDFUnsupported("empty redaction") }
                    masks.append(mask)
                }
                if !masks.isEmpty { applied[number] = masks }
                try canvas.drawPage(in: paper) { output in
                    guard let renderBody else { throw PDFUnsupported("missing raster renderer") }
                    let side = 2048
                    for y in stride(from: 0, to: height, by: side) {
                        for x in stride(from: 0, to: width, by: side) {
                            try Task.checkCancellation()
                            try autoreleasepool {
                                let w = min(side, width - x), h = min(side, height - y)
                                let top = height - y - h
                                let request = try PDFPageRaster(geometry, annotations: .omitted, columns: width, rows: height,
                                                                x: x, y: top, width: w, height: h)
                                let bitmap = try request.render(page, using: renderBody)
                                let tile = Rect2D(x: Double(x), y: Double(y), width: Double(w), height: Double(h))
                                    .applying(Affine2D(scaleX: 1 / sx, y: 1 / sy))
                                let rgb = try bitmap.bytes.withUnsafeBytes {
                                    try RasterPixels.opaqueRGB(width: w, height: h, rgbx: $0,
                                        stride: bitmap.bytesPerRow, origin: .init(x: Double(x), y: Double(top)),
                                        masks: pixelMasks, gray: style == .blackout ? 0 : 255)
                                }
                                // Preserve display resampling so high-DPI tiles can be decoded at viewport scale.
                                try output.paintSamples(rgb, alpha: nil, width: w, height: h, interpolate: true, in: tile)
                            }
                            guard canvas.byteCount < 512 << 20 else { throw PDFUnsupported("redaction output size") }
                        }
                    }
                }
            }
            guard canvas.byteCount < 512 << 20 else { throw PDFUnsupported("redaction output size") }
        }
        try Task.checkCancellation()
        let bytes = try canvas.finish()
        guard bytes.count <= 512 << 20, try PDFDocumentRef(data: bytes).numberOfPages == pages.count else {
            throw PDFUnsupported("redaction verification")
        }
        data = bytes
        maskBounds = applied
    }
}


extension PDFRedactedCopy {
    @_spi(PDFRendering) public func intersectsOCRMask(page: Int, start: Point2D, dx: Double, dy: Double,
                                                     length: Double, height: Double) throws -> Bool {
        let transform = Affine2D(a: dx / length, b: dy / length, c: -dy / length, d: dx / length,
                                 tx: start.x, ty: start.y)
        let bounds = try Geometry64.checked(Rect2D(x: 0, y: -0.2 * height, width: length, height: 1.1 * height)
            .applying(transform).insetBy(dx: -0.1, dy: -0.1))
        return (maskBounds[page] ?? []).contains { $0.intersects(bounds) }
    }
}
