import CoreGraphics
import Foundation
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
    @TaskLocal public static var greekingThreshold: CGFloat = 0
    @TaskLocal public static var imageQuality: CGInterpolationQuality = .default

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

    public typealias Driver = @Sendable (PDFPageRef, CGPDFBox, AnnotationMode, CGContext) throws -> Void
    private static let driver = OSAllocatedUnfairLock<Driver?>(initialState: nil)

    public static func install(_ draw: @escaping Driver) {
        driver.withLock { if $0 == nil { $0 = draw } }
    }

    static func replay(_ page: PDFPageRef, box: PDFDisplayBox, mode: AnnotationMode, in context: CGContext) throws {
        let geometry = try PageGeometry(page, box: box)
        let program = try PageProgram(source: .stored(page), geometry: geometry, cache: PageFontCache(),
                                      annotations: mode, redactionCuts: [])
        context.saveGState()
        defer { context.restoreGState() }
        context.concatenate(geometry.userToPage.inverted())
        var ramps = RedactionRamps()
        _ = try program.writeRedacted(to: context, masks: [], style: .erase, ramps: &ramps, bitmap: true)
    }

    static var current: Driver? { driver.withLock { $0 } }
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
                             using draw: PDFPageDrawing.Driver) throws {
        context.clip(to: page.bounds(for: box))
        guard !context.boundingBoxOfClipPath.isEmpty else { return }
        let source = try require(page.pageRef?.dictionary)
        let slot = sourceSlot ?? source["Annots"]?.count ?? 0
        let pdf = try page.drawingRevision(only: self).1
        let revision = try require(pdf.page(at: page.index + 1))
        let mode: AnnotationMode = isHighlighted ? .pressed([slot], only: slot) : .single(slot)
        try draw(revision, box.box, mode, context)
    }
}

extension PDFPage {
    public func transform(for box: PDFDisplayBox) -> CGAffineTransform {
        let rect = bounds(for: box)
        return PDFPagePreview.transform(rect, rotation: rotation)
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
                              using draw: PDFPageDrawing.Driver, before limit: Int?) throws {
        let revision = try screenRevision(before: limit)
        guard let page = revision.document.page(at: index + 1) else { throw PDFUnsupported("page index") }
        try draw(page, box.box, revision.mode, context)
    }

    // Share only immutable page data with the renderer. An already unlocked
    // document must not be reopened without its credentials.
    @_spi(PDFRendering) public struct ScreenRevision: @unchecked Sendable, Equatable {
        public let document: PDFDocumentRef
        public let bytes: Data
        public let mode: AnnotationMode

        public func makeRendererDocument() -> PDFDocumentRef {
            PDFDocumentRef(renderingCopy: document)
        }

        public static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.document === rhs.document && lhs.mode == rhs.mode
        }
    }

    @_spi(PDFRendering) public func screenRevision() throws -> ScreenRevision {
        try screenRevision(before: nil)
    }

    private func screenRevision(before limit: Int?) throws -> ScreenRevision {
        var discarded = IndexSet()
        let (bytes, pdf) = try displaysAnnotations ? drawingRevision(before: limit) { number, slots in
            if number == self.index + 1 { discarded = slots }
        } : (source, require(reader.documentRef))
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
        return ScreenRevision(document: pdf, bytes: bytes, mode: mode)
    }

    /// Export a fresh one-page graph, including local annotation drafts.
    public var dataRepresentation: Data? {
        guard reader.allowsCopying, !reader.isEncrypted else { return nil }
        return try? PDFEditingDocument.exportPages([index + 1], from: drawingRevision().0)
    }

    // Limit the preview to this page so a pending edit elsewhere cannot affect it.
    fileprivate func drawingRevision(only: PDFAnnotation? = nil, before limit: Int? = nil,
                                     reportRemovedSlots: ((Int, IndexSet) -> Void)? = nil) throws -> (Data, PDFDocumentRef) {
        var edits = [PDFEdit]()
        var added = [PDFSnapshotAnnotation]()
        try collect(edits: &edits, added: &added, only: only, before: limit)
        let widgets = only?.isNewWidget ?? (marks?.prefix(limit ?? Int.max).contains(where: { $0.isNewWidget }) == true)
        if edits.isEmpty && added.isEmpty && !widgets { return (source, try require(reader.documentRef)) }
        let source = try WidgetDraft.adding(to: self.source, pages: [self], only: only, before: limit)
        let base = try edits.isEmpty ? source : PDFEditingDocument.applying(
            edits, to: source, calculation: nil, reportRemovedSlots: reportRemovedSlots)
        let data = try added.isEmpty ? base : PDFEditingDocument.snapshotting(base, removing: [:], adding: added)
        return (data, try PDFDocumentRef(data: data))
    }

    public func thumbnail(of size: CGSize, for box: PDFDisplayBox) -> PDFThumbnailImage {
        let rect = bounds(for: box).applying(transform(for: box))
        return PDFPagePreview.raster(size, rect: rect) { draw(with: box, to: $0) }
    }
}

/// Render a live page with the caller's crop and rotation, which can differ
/// from the saved page dictionary. Overlays use rotated page coordinates.
@_spi(PDFRendering) public struct PDFPagePreview {
    public let id: ObjectIdentifier
    public let label: String?
    private let page: PDFPageRef?
    private let crop: CGRect
    private let matrix: CGAffineTransform
    private let overlay: (CGContext) -> Void
    public var size: CGSize { crop.applying(matrix).size }

    public init(id: ObjectIdentifier, label: String?, page: PDFPageRef?, crop: CGRect, rotation: Int,
                overlay: @escaping (CGContext) -> Void) {
        self.id = id
        self.label = label
        self.page = page
        self.crop = crop
        self.matrix = Self.transform(crop, rotation: rotation)
        self.overlay = overlay
    }

    fileprivate static func transform(_ rect: CGRect, rotation: Int) -> CGAffineTransform {
        guard !rect.isEmpty, !rect.isInfinite else { return .identity }
        switch (rotation % 360 + 360) % 360 {
        case 90: return .init(a: 0, b: -1, c: 1, d: 0, tx: -rect.minY, ty: rect.maxX)
        case 180: return .init(a: -1, b: 0, c: 0, d: -1, tx: rect.maxX, ty: rect.maxY)
        case 270: return .init(a: 0, b: 1, c: -1, d: 0, tx: rect.maxY, ty: -rect.minX)
        default: return .init(translationX: -rect.minX, y: -rect.minY)
        }
    }

    public func draw(in context: CGContext) {
        context.saveGState()
        defer { context.restoreGState() }
        context.clip(to: CGRect(origin: .zero, size: size))
        if let page {
            context.saveGState()
            context.concatenate(matrix)
            context.clip(to: crop)
            if let draw = PDFPageDrawing.current {
                try? draw(page, .mediaBox, .omitted, context)
            } else {
                try? PDFPageDrawing.replay(page, box: .mediaBox, mode: .omitted, in: context)
            }
            context.restoreGState()
        }
        overlay(context)
    }

    public func thumbnail(of target: CGSize, scale: CGFloat = 2) -> PDFThumbnailImage {
        Self.raster(target, rect: CGRect(origin: .zero, size: size), backingScale: scale, draw: draw(in:))
    }

    fileprivate static func raster(_ size: CGSize, rect: CGRect, backingScale: CGFloat = 2,
                                   draw: (CGContext) -> Void) -> PDFThumbnailImage {
        guard size.width.isFinite, size.height.isFinite, size.width >= 1, size.height >= 1,
              !rect.isEmpty, !rect.isInfinite else { return PDFThumbnailImage() }
        let fit = min(size.width / rect.width, size.height / rect.height)
        let width = max(1, (rect.width * fit).rounded(.down))
        let height = max(1, (rect.height * fit).rounded(.down))
        // Bound backing storage independently of the requested logical size.
        let scale = min(backingScale, 8192 / max(width, height), sqrt(12_000_000 / (width * height)))
        guard scale.isFinite, scale > 0 else { return PDFThumbnailImage() }
        let w = max(1, Int(width * scale)), h = max(1, Int(height * scale))
        guard let context = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return PDFThumbnailImage() }
        context.setFillColor(gray: 1, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: w, height: h))
        context.scaleBy(x: CGFloat(w) / rect.width, y: CGFloat(h) / rect.height)
        draw(context)
        guard let image = context.makeImage() else { return PDFThumbnailImage() }
        #if os(macOS)
        return NSImage(cgImage: image, size: CGSize(width: width, height: height))
        #else
        return UIImage(cgImage: image, scale: scale, orientation: .up)
        #endif
    }
}

extension PDFPage {
    @_spi(PDFRendering) public var screenBase: ScreenRevision? {
        reader.documentRef.map { ScreenRevision(document: $0, bytes: source, mode: .screen) }
    }

    @_spi(PDFRendering) public func screenBox(_ box: PDFDisplayBox) -> CGPDFBox { box.box }

    /// Only immutable, unencrypted source pages can share the screen renderer.
    /// Live appearance edits, pressed widgets and custom drawing stay with draw(with:to:).
    @_spi(PDFRendering) public func screenSource(for box: PDFDisplayBox) -> (Data, CGPDFBox)? {
        guard type(of: self) == PDFPage.self, displaysAnnotations, !reader.isEncrypted,
              removed.isEmpty, document?.usesAnnotationFactory != true else { return nil }
        if let marks {
            guard marks.allSatisfy({ type(of: $0) == PDFAnnotation.self && !$0.isHighlighted && !$0.isNewWidget }) else { return nil }
            var edits = [PDFEdit]()
            var added = [PDFSnapshotAnnotation]()
            do { try collect(edits: &edits, added: &added) } catch { return nil }
            guard edits.isEmpty, added.isEmpty else { return nil }
        }
        return (source, box.box)
    }
}
