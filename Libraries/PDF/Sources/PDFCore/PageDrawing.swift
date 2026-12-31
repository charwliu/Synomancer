import CoreGraphics
import Foundation
@_spi(PDFRendering) @_spi(Rendering) import GraphicsCore
import os
#if os(macOS)
import AppKit
public typealias PDFThumbnailImage = NSImage
#else
import UIKit
public typealias PDFThumbnailImage = UIImage
#endif

/// The host installs its page renderer before opening documents. Keep PDFCore
/// usable without a dependency on the viewer or a Metal device.
@_spi(PDFRendering) public enum PDFPageDrawing {
    // Scope sampling to this view draw. Concurrent readers and offscreen
    // exports retain the interpolation specified in the source PDF.
    @TaskLocal public static var shouldAntiAlias = true
    @TaskLocal public static var greekingThreshold: Double = 0
    public enum ImageQuality: Sendable, Equatable { case `default`, none, low, high }
    @TaskLocal public static var imageQuality: ImageQuality = .default

    #if os(macOS)
    /// Bind a legacy override to the caller's CGContext without saving its CTM.
    /// In particular transformContext(for:) must change that CTM on return.
    public static func withCurrentContext(_ context: CGContext, _ body: () -> Void) {
        let previous = NSGraphicsContext.current
        if previous?.cgContext === context { return body() }
        NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
        defer { NSGraphicsContext.current = previous }
        body()
    }
    #endif

    public typealias CompatibilityDriver = @Sendable (PDFPageRef, PDFDisplayBox, AnnotationMode, CGContext) throws -> Void
    private static let driver = OSAllocatedUnfairLock<CompatibilityDriver?>(initialState: nil)

    public static func installCompatibilityDrawing(_ draw: @escaping CompatibilityDriver) {
        driver.withLock { if $0 == nil { $0 = draw } }
    }

    static func replay(_ page: PDFPageRef, box: PDFDisplayBox, mode: AnnotationMode, in context: CGContext) throws {
        let geometry = try PageGeometry(page, box: box)
        let program = try PageProgram(source: .stored(page), geometry: geometry, cache: PageFontCache(),
                                      annotations: mode, redactionCuts: [])
        context.saveGState()
        defer { context.restoreGState() }
        context.concatenate(geometry.userToPage.inverted())
        try program.writeRedacted(to: context, masks: [], style: .erase)
    }

    static var current: CompatibilityDriver? { driver.withLock { $0 } }
}

extension PDFAnnotation {
    /// Draw an isolated overlay with the installed page driver. Apply page rotation
    /// and box origin exactly once, even when the caller supplies a scaled context.
    func drawNative(with box: PDFDisplayBox, in context: CGContext) {
        guard let draw = PDFPageDrawing.current, canDrawAppearance,
              !bounds.isEmpty, !bounds.isInfinite, !bounds.isNull else { return }
        context.saveGState()
        defer { context.restoreGState() }
        if let page = attachedPage {
            page.transform(context, for: box)
            try? drawOverlay(on: page, box: box, in: context, using: draw)
        } else {
            // Detached drafts have no page transform. Use a temporary media box
            // around the artwork without taking ownership of the caller's object.
            let sheet = PDFPage()
            let frame = bounds.insetBy(dx: -8, dy: -8)
            sheet.setBounds(frame, for: .mediaBox)
            guard let mark = copy() as? PDFAnnotation else { return }
            sheet.addAnnotation(mark)
            guard mark.page === sheet else { return }
            try? mark.drawOverlay(on: sheet, box: .mediaBox, in: context, using: draw)
        }
    }

    private func drawOverlay(on page: PDFPage, box: PDFDisplayBox, in context: CGContext,
                             using draw: PDFPageDrawing.CompatibilityDriver) throws {
        context.clip(to: page.bounds(for: box))
        // Stamp artwork is mapped into its annotation rectangle. Limit the
        // Metal raster to that area even if the overlay covers a whole page.
        if type == "Stamp" { context.clip(to: bounds) }
        guard !context.boundingBoxOfClipPath.isEmpty else { return }
        let source = try require(page.pageRef?.dictionary)
        let slot = sourceSlot ?? source["Annots"]?.count ?? 0
        let pdf = try page.drawingRevision(only: self).1
        let revision = try require(pdf.page(at: page.index + 1))
        let mode: AnnotationMode = isHighlighted ? .pressed([slot], only: slot) : .single(slot)
        try draw(revision, box, mode, context)
    }
}

extension PDFPage {
    public func transform(for box: PDFDisplayBox) -> CGAffineTransform {
        PDFPagePreview.transform(nativeBounds(for: box), rotation: rotation).platform
    }

    func drawContents(with box: PDFDisplayBox, to context: CGContext) {
        let rect = bounds(for: box)
        guard let pageRef, !rect.isEmpty, !rect.isInfinite else { return }
        if displaysAnnotations, marks == nil, document?.usesAnnotationFactory == true {
            _ = annotations
        }
        // Batch only the native prefix. A custom imported mark replaces its source appearance.
        // Snapshot the suffix before calling user code, without modifying marks.
        guard displaysAnnotations, PDFPageDrawing.current != nil, let marks,
              let first = marks.firstIndex(where: {
                  type(of: $0) != PDFAnnotation.self || ($0.isHighlighted && $0.sourceSlot == nil)
              }) else {
            drawBody(with: box, in: context, pageRef: pageRef, rect: rect, before: nil)
            return
        }
        let overlays = marks.suffix(from: first)
        context.saveGState()
        defer { context.restoreGState() }
        context.clip(to: rect.applying(transform(for: box)))
        drawBody(with: box, in: context, pageRef: pageRef, rect: rect, before: first)
        for mark in overlays where mark.attachedPage === self && mark.visibleForDrawing {
            context.saveGState()
            mark.draw(with: box, in: context)
            context.restoreGState()
        }
    }

    private func drawBody(with box: PDFDisplayBox, in context: CGContext, pageRef: PDFPageRef,
                          rect: CGRect, before limit: Int?) {
        context.saveGState()
        defer { context.restoreGState() }
        transform(context, for: box)
        context.clip(to: rect)
        if let draw = PDFPageDrawing.current {
            // PDFKit's nonthrowing API cannot report an unsupported page. Never
            // retry it on the system renderer or silently drop its annotations.
            try? drawRevision(with: box, in: context, using: draw, before: limit)
            return
        }
        do {
            let revision = try screenRevision(before: limit)
            let page = try require(revision.document.page(at: index + 1))
            try PDFPageDrawing.replay(page, box: box, mode: revision.mode, in: context)
        } catch {
            // A malformed appearance must not hide the page body.
            if displaysAnnotations { try? PDFPageDrawing.replay(pageRef, box: box, mode: .omitted, in: context) }
        }
    }

    private func drawRevision(with box: PDFDisplayBox, in context: CGContext,
                              using draw: PDFPageDrawing.CompatibilityDriver, before limit: Int?) throws {
        let revision = try screenRevision(before: limit)
        guard let page = revision.document.page(at: index + 1) else { throw PDFUnsupported("page index") }
        try draw(page, box, revision.mode, context)
    }

    // Share only immutable page data with the renderer. An already unlocked
    // document must not be reopened without its credentials.
    @_spi(PDFRendering) public struct ScreenRevision: @unchecked Sendable, Equatable {
        fileprivate let baseDocument: PDFDocumentRef
        public let document: PDFDocumentRef
        public let bytes: Data
        public let mode: AnnotationMode

        public func makeRendererDocument() -> PDFDocumentRef {
            PDFDocumentRef(renderingCopy: document)
        }

        public static func == (lhs: Self, rhs: Self) -> Bool {
            // Serializing overlay edits again can produce the same bytes with
            // a new document reference. The viewport still shows the same page.
            lhs.baseDocument === rhs.baseDocument && lhs.mode == rhs.mode
                && (lhs.document === rhs.document || lhs.bytes == rhs.bytes)
        }
    }

    @_spi(PDFRendering) public func screenRevision() throws -> ScreenRevision {
        try screenRevision(before: nil)
    }

    private func screenRevision(before limit: Int?) throws -> ScreenRevision {
        let base = try require(reader.documentRef)
        var discarded = IndexSet()
        let (bytes, pdf) = try displaysAnnotations ? drawingRevision(before: limit, screenOnly: true) { number, slots in
            if number == self.index + 1 { discarded = slots }
        } : (source, base)
        var mode: AnnotationMode = displaysAnnotations ? .screen : .omitted
        if displaysAnnotations, let marks {
            // Map source slots to the actual compacted /Annots array, including
            // indirect removals that are absent from the page's pending edits.
            let slots = marks.prefix(limit ?? marks.count).compactMap { mark -> Int? in
                guard mark.isHighlighted, mark.visibleForDrawing, let slot = mark.sourceSlot,
                      !discarded.contains(slot) else { return nil }
                return slot - discarded.count(in: 0..<slot)
            }
            if let limit, let first = marks[limit].sourceSlot {
                let count = first - discarded.count(in: 0..<first)
                mode = .prefix(count, pressed: Set(slots))
            } else if !slots.isEmpty {
                mode = .pressed(Set(slots), only: nil)
            }
        }
        return ScreenRevision(baseDocument: base, document: pdf, bytes: bytes, mode: mode)
    }

    /// Export a fresh one-page graph, including local annotation drafts.
    public var dataRepresentation: Data? {
        guard reader.allowsCopying, !reader.isEncrypted else { return nil }
        return try? PDFEditingDocument.exportPages([index + 1], from: drawingRevision().0)
    }

    // Limit the preview to this page so a pending edit elsewhere cannot affect it.
    fileprivate func drawingRevision(only: PDFAnnotation? = nil, before limit: Int? = nil,
                                     screenOnly: Bool = false,
                                     reportRemovedSlots: ((Int, IndexSet) -> Void)? = nil) throws -> (Data, PDFDocumentRef) {
        var edits = [PDFEdit]()
        var added = [PDFSnapshotAnnotation]()
        try collect(edits: &edits, added: &added, only: only, before: limit, screenOnly: screenOnly)
        let widgets = only?.isNewWidget ?? (marks?.prefix(limit ?? Int.max).contains(where: { $0.isNewWidget }) == true)
        if edits.isEmpty && added.isEmpty && !widgets { return (source, try require(reader.documentRef)) }
        let source = try WidgetDraft.adding(to: self.source, pages: [self], only: only, before: limit)
        let base = try edits.isEmpty ? source : PDFEditingDocument.applying(
            edits, to: source, calculation: nil, reportRemovedSlots: reportRemovedSlots)
        let data = try added.isEmpty ? base : PDFEditingDocument.snapshotting(base, removing: [:], adding: added)
        return (data, try PDFDocumentRef(data: data))
    }

    public func thumbnail(of size: CGSize, for box: PDFDisplayBox) -> PDFThumbnailImage {
        thumbnail(of: size, for: box, scale: 2)
    }

    fileprivate var canRasterThumbnail: Bool {
        guard PDFPageRaster.hasDriver, type(of: self) == PDFPage.self else { return false }
        if !displaysAnnotations { return true }
        guard document?.usesAnnotationFactory != true else { return false }
        return marks?.contains(where: {
            type(of: $0) != PDFAnnotation.self || ($0.isHighlighted && $0.sourceSlot == nil)
        }) != true
    }

    fileprivate func thumbnail(of size: CGSize, for box: PDFDisplayBox, scale: Double) -> PDFThumbnailImage {
        let crop = nativeBounds(for: box)
        let rect = crop.applying(PDFPagePreview.transform(crop, rotation: rotation))
        if canRasterThumbnail {
            do {
                let revision = try screenRevision()
                let page = try require(revision.document.page(at: index + 1))
                let geometry = try PageGeometry(bounds: crop.intersection(page.bounds2D(.mediaBox)), rotation: rotation)
                guard let dimensions = PDFThumbnailDimensions(target: Size2D(size), page: geometry.pageSize,
                                                               backingScale: scale) else { return PDFThumbnailImage() }
                let pixels = try PDFPageRaster.snapshot(page, geometry: geometry, annotations: revision.mode,
                                                        width: dimensions.width, height: dimensions.height)
                return dimensions.platformImage(try PDFPlatformImage.make(pixels))
            } catch { return PDFThumbnailImage() }
        }
        return PDFThumbnailDimensions.drawCompatibility(size, rect: rect.platform, backingScale: scale) { draw(with: box, to: $0) }
    }

}

extension PDFPage {
    /// Live page previews resolve the current revision when sampled. The private
    /// preview API never invokes a subclass's PDFKit drawing callback.
    @_spi(PDFRendering) public func rasterPreview(for box: PDFDisplayBox, body: PDFPage? = nil, crop region: Rect2D? = nil,
                                                   foreground: @escaping () -> [PDFAnnotation] = { [] },
                                                   overlaysOnly: Bool = false) -> PDFPagePreview {
        let crop = region ?? nativeBounds(for: box)
        let rotation = self.rotation
        let layout = try? PageGeometry(bounds: crop, rotation: rotation)
        return PDFPagePreview(id: ObjectIdentifier(self), label: label, layout: layout) { [self] in
            guard let layout else { return [] }
            let extra = foreground()
            var layers: [PDFPagePreview.Layer] = []
            if overlaysOnly {
                return try extra.compactMap { try previewLayer(for: $0, layout: layout) }
            }
            if let body {
                if let source = body.pageRef { layers.append(.init(page: source, mode: .omitted)) }
                if displaysAnnotations {
                    layers += annotations.filter(\.shouldDisplay).compactMap { try? previewLayer(for: $0, layout: layout) }
                }
            } else {
                let revision = try screenRevision()
                layers.append(.init(page: try require(revision.document.page(at: index + 1)), mode: revision.mode))
            }
            let visible = displaysAnnotations ? Set(annotations.filter(\.shouldDisplay).map(ObjectIdentifier.init)) : []
            var seen = visible
            for mark in extra where seen.insert(ObjectIdentifier(mark)).inserted {
                if let layer = try? previewLayer(for: mark, layout: layout) { layers.append(layer) }
            }
            return layers
        }
    }

    private func previewLayer(for annotation: PDFAnnotation, layout: PageGeometry) throws -> PDFPagePreview.Layer? {
        guard annotation.canDrawAppearance else { return nil }
        if let owner = annotation.attachedPage, let slot = annotation.sourceSlot {
            let source = try require(owner.pageRef)
            let pdf = try owner.drawingRevision(only: annotation).1
            let mode: AnnotationMode = annotation.isHighlighted ? .pressed([slot], only: slot) : .single(slot)
            return .init(page: try require(pdf.page(at: source.pageNumber)), mode: mode)
        }
        // New annotations already have independent ownership. Rendering a
        // one-mark graph also avoids inspecting every annotation in the book.
        let sheet = PDFPage()
        sheet.setBounds(layout.bounds2D.platform, for: .mediaBox)
        guard let mark = annotation.copy() as? PDFAnnotation else { return nil }
        sheet.addAnnotation(mark)
        let pdf = try sheet.drawingRevision(only: mark).1
        return .init(page: try require(pdf.page(at: 1)), mode: .single(0))
    }
}

/// Live page and overlay layers in the same rotated page coordinate system.
@_spi(PDFRendering) public struct PDFPagePreview {
    public let id: ObjectIdentifier
    public let label: String?
    public var pageSize: Size2D { layout?.pageSize ?? .zero }
    public var size: CGSize { pageSize.platform }
    private let layout: PageGeometry?
    fileprivate struct Layer {
        let page: PDFPageRef
        let mode: AnnotationMode
    }
    private let layers: () throws -> [Layer]

    fileprivate init(id: ObjectIdentifier, label: String?, layout: PageGeometry?, layers: @escaping () throws -> [Layer]) {
        self.id = id
        self.label = label
        self.layout = layout
        self.layers = layers
    }

    public init(body: PDFPageRef, box: PDFDisplayBox = .cropBox) throws {
        self.init(id: ObjectIdentifier(body), label: nil, layout: try PageGeometry(body, box: box)) {
            [.init(page: body, mode: .omitted)]
        }
    }

    fileprivate static func transform(_ rect: Rect2D, rotation: Int) -> Affine2D {
        guard !rect.isEmpty, !rect.isInfinite else { return .identity }
        switch (rotation % 360 + 360) % 360 {
        case 90: return .init(a: 0, b: -1, c: 1, d: 0, tx: -rect.minY, ty: rect.maxX)
        case 180: return .init(a: -1, b: 0, c: 0, d: -1, tx: rect.maxX, ty: rect.maxY)
        case 270: return .init(a: 0, b: 1, c: -1, d: 0, tx: rect.maxY, ty: -rect.minX)
        default: return .init(translationX: -rect.minX, y: -rect.minY)
        }
    }

    /// Project PDF user coordinates onto this preview's top-down page axes.
    public func previewBounds(for userBounds: Rect2D) -> Rect2D? {
        layout.map { userBounds.applying($0.pageTransform) }
    }

    /// Paint a subsection of the page into a bounded pixel surface. Keep the
    /// phase of the full page transform when the viewport crops it.
    public func draw(into canvas: inout RasterCanvas, frame: Rect2D, opaque: Bool = true) throws {
        guard let layout else { return }
        let frame = try Geometry64.checked(frame)
        guard frame.size.width > 0, frame.size.height > 0 else { return }
        let bounds = Rect2D(x: 0, y: 0, width: Double(canvas.width), height: Double(canvas.height))
        let hit = frame.intersection(bounds).integral
        guard !hit.isEmpty else { return }
        let width = Int(hit.width), height = Int(hit.height)
        let transform = Affine2D(a: frame.width / pageSize.width, b: 0, c: 0, d: frame.height / pageSize.height,
                                 tx: frame.minX - hit.minX, ty: frame.minY - hit.minY)
        for (index, layer) in try layers().enumerated() {
            let pixels = try PDFPageRaster.window(layer.page, geometry: layout, annotations: layer.mode,
                pageToPixels: transform, width: width, height: height, opaque: opaque && index == 0)
            try canvas.draw(pixels, x: Int(hit.minX), y: Int(hit.minY))
        }
    }

    public func thumbnail(of target: CGSize, scale: Double = 2) -> PDFThumbnailImage {
        guard let dimensions = PDFThumbnailDimensions(target: Size2D(target), page: pageSize, backingScale: scale)
        else { return PDFThumbnailImage() }
        do {
            var canvas = try RasterCanvas(width: dimensions.width, height: dimensions.height)
            let frame = Rect2D(x: 0, y: 0, width: Double(dimensions.width), height: Double(dimensions.height))
            try draw(into: &canvas, frame: frame)
            return dimensions.platformImage(try PDFPlatformImage.make(canvas.pixels()))
        } catch { return PDFThumbnailImage() }
    }
}

private struct PDFThumbnailDimensions {
    let width, height: Int
    let logical: Size2D
    let scale: Double

    init?(target: Size2D, page: Size2D, backingScale: Double) {
        guard target.width.isFinite, target.height.isFinite, target.width >= 1, target.height >= 1,
              page.width.isFinite, page.height.isFinite, page.width > 0, page.height > 0,
              backingScale.isFinite, backingScale > 0 else { return nil }
        let fit = min(target.width / page.width, target.height / page.height)
        let w = max(1, (page.width * fit).rounded(.down))
        let h = max(1, (page.height * fit).rounded(.down))
        scale = min(backingScale, 8192 / max(w, h), sqrt(12_000_000 / (w * h)))
        guard scale.isFinite, scale > 0 else { return nil }
        width = max(1, Int(w * scale))
        height = max(1, Int(h * scale))
        logical = Size2D(width: w, height: h)
    }

    static func drawCompatibility(_ size: CGSize, rect: CGRect, backingScale: Double = 2,
                                   draw: (CGContext) -> Void) -> PDFThumbnailImage {
        guard let dimensions = PDFThumbnailDimensions(target: Size2D(size), page: Size2D(rect.size),
                                                       backingScale: backingScale) else { return PDFThumbnailImage() }
        let w = dimensions.width, h = dimensions.height
        guard let context = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return PDFThumbnailImage() }
        context.setFillColor(gray: 1, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: w, height: h))
        context.scaleBy(x: Double(w) / rect.width, y: Double(h) / rect.height)
        draw(context)
        guard let image = context.makeImage() else { return PDFThumbnailImage() }
        return dimensions.platformImage(image)
    }

    func platformImage(_ image: CGImage) -> PDFThumbnailImage {
        #if os(macOS)
        return NSImage(cgImage: image, size: logical.platform)
        #else
        return UIImage(cgImage: image, scale: scale, orientation: .up)
        #endif
    }

}

extension PDFPage {
    @_spi(PDFRendering) public var screenBase: ScreenRevision? {
        reader.documentRef.map { ScreenRevision(baseDocument: $0, document: $0, bytes: source, mode: .screen) }
    }

    /// Only immutable, unencrypted source pages can share the screen renderer.
    /// Live appearance edits, pressed widgets and custom drawing stay with draw(with:to:).
    @_spi(PDFRendering) public func screenSource(for box: PDFDisplayBox) -> (Data, PDFDisplayBox)? {
        guard type(of: self) == PDFPage.self, displaysAnnotations, !reader.isEncrypted,
              removed.isEmpty, document?.usesAnnotationFactory != true else { return nil }
        if let marks {
            guard marks.allSatisfy({ type(of: $0) == PDFAnnotation.self && !$0.isHighlighted && !$0.isNewWidget }) else { return nil }
            var edits = [PDFEdit]()
            var added = [PDFSnapshotAnnotation]()
            do { try collect(edits: &edits, added: &added) } catch { return nil }
            guard edits.isEmpty, added.isEmpty else { return nil }
        }
        return (source, box)
    }
}
