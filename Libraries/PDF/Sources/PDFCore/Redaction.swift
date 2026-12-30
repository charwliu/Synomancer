import CoreGraphics
import Foundation
import PDFCatalogCore
import PDFObjectStore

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
    public let masks: [Int: [CGRect]]

    public init(source: Data, pageCount: Int, regions: [Int: [CGRect]], style: Style) throws {
        try self.init(source: source, pageCount: pageCount, regions: regions, style: style,
                      resolution: .native, renderBody: nil)
    }

    @_spi(PDFRendering) public init(source: Data, pageCount: Int, regions: [Int: [CGRect]], style: Style,
                                    resolution: Resolution, renderBody: ((CGPDFPage, CGContext) throws -> Void)?) throws {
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
        let raster = try resolution == .native ? nil : PDFEditingDocument.open(drawing.catalog.store.source)
        try self.init(drawing: { number in
            if let raster { return raster.page(at: number).map(ResourcePage.borrowed) }
            return drawing.page(at: number).map(ResourcePage.stored)
        }, pages: 1...pageCount, regions: regions, style: style,
                      resolution: resolution, annotations: .omitted, displayZoom: nil, renderBody: renderBody)
    }

    // Temporary, already-resolved vector pages for Quartz. Never substitute
    // these outlines for the editable document or its searchable text.
    static func resolvedLayers(_ document: CGPDFDocument, pages: ClosedRange<Int>, annotations: AnnotationMode,
                               displayZoom: CGFloat? = nil) throws -> Data {
        guard !document.isEncrypted, pages.lowerBound > 0, pages.upperBound <= document.numberOfPages,
              annotations != .print || document.allowsPrinting else { throw PDFUnsupported("layer drawing source") }
        return try Self(drawing: { document.page(at: $0).map(ResourcePage.borrowed) }, pages: pages, regions: [:], style: .erase, resolution: .native,
                        annotations: annotations, displayZoom: displayZoom).data
    }

    static func resolvedLayers(_ document: PDFDocumentRef, pages: ClosedRange<Int>, annotations: AnnotationMode) throws -> Data {
        guard document.catalog.store.authenticatedProtection == nil, pages.lowerBound > 0,
              pages.upperBound <= document.numberOfPages else { throw PDFUnsupported("layer drawing source") }
        return try Self(drawing: { document.page(at: $0).map(ResourcePage.stored) }, pages: pages,
                        regions: [:], style: .erase, resolution: .native, annotations: annotations, displayZoom: nil).data
    }

    private init(drawing: (Int) -> ResourcePage?, pages: ClosedRange<Int>, regions: [Int: [CGRect]], style: Style,
                 resolution: Resolution, annotations: AnnotationMode, displayZoom: CGFloat?,
                 renderBody: ((CGPDFPage, CGContext) throws -> Void)? = nil) throws {
        let buffer = NSMutableData()
        guard let consumer = CGDataConsumer(data: buffer),
              let output = CGContext(consumer: consumer, mediaBox: nil, nil) else {
            throw PDFUnsupported("redaction output")
        }
        var closed = false
        defer { if !closed { output.closePDF() } }
        let cache = PageFontCache()
        var ramps = RedactionRamps()
        var hairlines = [Int: Int]()
        var interpolatedPages = [Int]()
        var applied = [Int: [CGRect]]()
        for (offset, number) in pages.enumerated() {
            try Task.checkCancellation()
            try autoreleasepool {
                let page = try require(drawing(number))
                let geometry: PageGeometry
                switch page {
                case .stored(let ref): geometry = try PageGeometry(ref)
                case .borrowed(let ref): geometry = try PageGeometry(ref)
                }
                var paper = CGRect(origin: .zero, size: geometry.size)
                if resolution == .native {
                    let flip = CGAffineTransform(a: 1, b: 0, c: 0, d: -1, tx: 0, ty: paper.height)
                    let masks = try (regions[number] ?? []).map { rect in
                        guard [rect.minX, rect.minY, rect.maxX, rect.maxY].allSatisfy({ $0.isFinite && abs($0) <= 1e7 }),
                              !rect.isEmpty else { throw PDFUnsupported("redaction bounds") }
                        let clipped = rect.intersection(geometry.userBounds)
                        guard !clipped.isEmpty else { throw PDFUnsupported("redaction outside crop") }
                        return clipped.applying(geometry.userToPage).insetBy(dx: -0.01, dy: -0.01).intersection(paper)
                    }
                    if !masks.isEmpty { applied[number] = masks.map { $0.applying(flip) } }
                    do {
                        let program = try PageProgram(source: page, geometry: geometry, cache: cache, annotations: annotations,
                                                      displayZoom: displayZoom, redactionCuts: masks)
                        let box = Data(bytes: &paper, count: MemoryLayout<CGRect>.size)
                        output.beginPDFPage([kCGPDFContextMediaBox: box] as CFDictionary)
                        defer { output.endPDFPage() }
                        output.concatenate(flip)
                        let count = try program.writeRedacted(to: output, masks: masks, style: style, ramps: &ramps)
                        if count > 0 { hairlines[offset + 1] = count }
                        if program.commands.contains(where: {
                            if case .image(_, _, false) = $0 { return true }
                            return false
                        }) { interpolatedPages.append(offset + 1) }
                    } catch let error as PDFUnsupported {
                        throw PDFUnsupported("Native redaction failed on page \(number). \(error)")
                    }
                    return
                }
                let scale = CGFloat(resolution.rawValue) / 72
                // Check floating-point dimensions before converting arbitrary DPI values to Int.
                let columns = ceil(paper.width * scale)
                let rows = ceil(paper.height * scale)
                guard columns > 0, rows > 0, columns * rows <= CGFloat(256 << 20) else {
                    throw PDFUnsupported("redaction page pixel budget on page \(number)")
                }
                let width = Int(columns), height = Int(rows)
                let sx = CGFloat(width) / paper.width, sy = CGFloat(height) / paper.height
                let transform = geometry.userToPage.concatenating(
                    CGAffineTransform(a: 1, b: 0, c: 0, d: -1, tx: 0, ty: paper.height))
                var masks = [CGRect]()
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
                    masks.append(mask)
                }
                if !masks.isEmpty { applied[number] = masks }
                let box = Data(bytes: &paper, count: MemoryLayout<CGRect>.size)
                output.beginPDFPage([kCGPDFContextMediaBox: box] as CFDictionary)
                guard case .borrowed(let page) = page, let renderBody else { throw PDFUnsupported("missing raster renderer") }
                let side = 2048
                for y in stride(from: 0, to: height, by: side) {
                    for x in stride(from: 0, to: width, by: side) {
                        try Task.checkCancellation()
                        try autoreleasepool {
                            let w = min(side, width - x), h = min(side, height - y)
                            guard let bitmap = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8,
                                bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else {
                                throw PDFUnsupported("redaction bitmap")
                            }
                            // All tiles share one pixel grid, including the rounded final row and column.
                            let tile = CGRect(x: x, y: y, width: w, height: h)
                                .applying(CGAffineTransform(scaleX: 1 / sx, y: 1 / sy))
                            bitmap.setFillColor(gray: 1, alpha: 1)
                            bitmap.fill(CGRect(x: 0, y: 0, width: w, height: h))
                            bitmap.translateBy(x: -CGFloat(x), y: -CGFloat(y))
                            bitmap.scaleBy(x: sx, y: sy)
                            bitmap.saveGState()
                            bitmap.concatenate(transform)
                            bitmap.clip(to: geometry.userBounds)
                            try renderBody(page, bitmap)
                            bitmap.restoreGState()
                            bitmap.setShouldAntialias(false)
                            bitmap.setBlendMode(.copy)
                            bitmap.setFillColor(gray: style == .blackout ? 0 : 1, alpha: 1)
                            for mask in masks where mask.intersects(tile) { bitmap.fill(mask) }
                            output.draw(try require(bitmap.makeImage()), in: tile)
                        }
                        guard buffer.length < 512 << 20 else { throw PDFUnsupported("redaction output size") }
                    }
                }
                output.endPDFPage()
            }
            guard buffer.length < 512 << 20 else { throw PDFUnsupported("redaction output size") }
        }
        output.closePDF()
        closed = true
        try Task.checkCancellation()
        let restored = try Self.restoreDrawingOptions(buffer as Data, counts: hairlines, interpolatedPages: interpolatedPages)
        let bytes = try ramps.finalize(restored)
        guard bytes.count <= 512 << 20, try PDFDocumentRef(data: bytes).numberOfPages == pages.count else {
            throw PDFUnsupported("redaction verification")
        }
        data = bytes
        masks = applied
    }

    /// Only inspect streams produced by writeRedacted. The original PDF
    /// and its resources never enter the replacement or compaction step.
    private static func restoreDrawingOptions(_ sanitized: Data, counts: [Int: Int],
                                              interpolatedPages: [Int]) throws -> Data {
        guard !counts.isEmpty || !interpolatedPages.isEmpty else { return sanitized }
        let store = try PDFObjectStore(sanitized)
        // The PDF writer splits RGBA into an image and a gray SMask,
        // but can omit Interpolate on the latter. Both streams came from
        // the same sanitized grid and need the same sampling at the edge.
        var visited = Set<PDFObjectReference>()
        var storeHasMaskChanges = false
        let yes = Data("true".utf8)
        func restoreMasks(_ ref: PDFObjectReference) throws {
            guard visited.insert(ref).inserted,
                  let resources = try store.object(ref).dictionary?["Resources"],
                  let objects = try store.dictionary(resources)["XObject"] else { return }
            for item in try store.dictionary(objects).values {
                let fields = try store.dictionary(item)
                if fields["Subtype"]?.name == "Form", let child = item.reference {
                    try restoreMasks(child)
                    continue
                }
                guard fields["Subtype"]?.name == "Image", fields["Interpolate"]?.raw == yes,
                      let id = fields["SMask"]?.reference, visited.insert(id).inserted else { continue }
                let mask = try store.object(id)
                guard let info = mask.dictionary, info["Subtype"]?.name == "Image",
                      info["Interpolate"]?.raw != yes,
                      let samples = try store.encodedStream(id, value: mask) else { continue }
                var body = try PDFObjectStore.encode(info, replacing: ["Interpolate": yes])
                body.append(Data("\nstream\n".utf8))
                body.append(samples)
                body.append(Data("\nendstream".utf8))
                try store.replace(id, with: body)
                storeHasMaskChanges = true
            }
        }
        for number in interpolatedPages {
            guard store.pages.indices.contains(number - 1) else { throw PDFUnsupported("interpolated image page") }
            try restoreMasks(store.pages[number - 1])
        }
        if counts.isEmpty && !storeHasMaskChanges { return sanitized }
        for number in counts.keys.sorted() {
            try Task.checkCancellation()
            guard store.pages.indices.contains(number - 1),
                  let ref = try store.object(store.pages[number - 1]).dictionary?["Contents"]?.reference else {
                throw PDFUnsupported("hairline page stream")
            }
            let input = try PDFObjectRef(store, ref.value).decodedResource()
            var result = Data("0 w\n".utf8)
            var start = 0, strokes = 0
            try input.withUnsafeBytes { raw in
                var lexer = Lexer(data: raw)
                while let token = try lexer.next() {
                    guard case .op(let op) = token else { continue }
                    switch op {
                    case "S", "s": strokes += 1
                    case "w":
                        result.append(input[start..<lexer.i])
                        result.append(Data(" 0 w ".utf8))
                        start = lexer.i
                    case "BI", "B", "B*", "b", "b*": throw PDFUnsupported("unexpected hairline output")
                    default: break
                    }
                }
            }
            guard strokes == counts[number] else { throw PDFUnsupported("hairline stroke count") }
            result.append(input[start...])
            var body = Data("<< /Length \(result.count) >>\nstream\n".utf8)
            body.append(result)
            body.append(Data("\nendstream".utf8))
            try store.replace(ref, with: body)
        }
        return try PDFObjectStore(store.export()).mergedCopy()
    }
}
