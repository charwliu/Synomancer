import CoreGraphics
import Foundation
@_spi(PDFRendering) import GraphicsCore
@_spi(PDFRendering) import PDFCore
import Metal
import class PDFRenderer.PDFMetalDocument

/// The lease keeps the MVG tile out of the reuse pool until GPU completion.
struct ReaderTurnPage {
    let texture: any MTLTexture
    var rightTexture: (any MTLTexture)? = nil
    let lease: any Sendable
    #if os(macOS)
    // Already published by the Metal reader. Never request a readback to turn.
    var displayedPixels: CGImage? = nil
    #endif
    let region: SIMD4<Float>
    let paper: SIMD4<Float>
}

/// Compose Metal page images on a top-down pixel grid.
struct ReaderPageTurnScene {
    let viewport: CGSize
    let background: SIMD4<UInt8>
    let draw: (inout RasterCanvas, Size2D) throws -> Void

    static func color(_ value: CGColor) -> SIMD4<UInt8> {
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let components = value.converted(to: space, intent: .defaultIntent, options: nil)?.components,
              components.count == 4, components.allSatisfy(\.isFinite) else { return .zero }
        let a = min(1, max(0, components[3]))
        func byte(_ value: CGFloat) -> UInt8 { UInt8((min(1, max(0, value)) * 255).rounded()) }
        return SIMD4(byte(components[0] * a), byte(components[1] * a), byte(components[2] * a), byte(a))
    }

    static func pixelFrame(_ rect: CGRect, scale: Size2D) -> Rect2D {
        Rect2D(origin: Point2D(x: rect.minX * scale.width, y: rect.minY * scale.height),
               size: Size2D(width: rect.width * scale.width, height: rect.height * scale.height))
    }

    func framed(in windowImage: RasterPixels, size: CGSize, pageOrigin: CGPoint) -> Self {
        Self(viewport: size, background: background) { canvas, scale in
            try canvas.draw(windowImage, in: Self.pixelFrame(CGRect(origin: .zero, size: size), scale: scale))
            let overlay = try raster(scale: scale)
            try canvas.draw(overlay, in: Self.pixelFrame(CGRect(origin: pageOrigin, size: viewport), scale: scale))
        }
    }

    private func raster(scale: Size2D) throws -> RasterPixels {
        let width = Int(ceil(viewport.width * scale.width)), height = Int(ceil(viewport.height * scale.height))
        var canvas = try RasterCanvas(width: width, height: height, background: background)
        try draw(&canvas, Size2D(width: Double(width) / viewport.width, height: Double(height) / viewport.height))
        return try canvas.pixels()
    }

    func pixels(scale displayScale: CGFloat, maximumDimension: CGFloat = 4096) throws -> RasterPixels {
        guard viewport.width.isFinite, viewport.height.isFinite, viewport.width > 0, viewport.height > 0,
              displayScale.isFinite, displayScale > 0, maximumDimension.isFinite, maximumDimension >= 1
        else { throw PDFUnsupported("snapshot dimensions") }
        let scale = min(displayScale, min(4096, maximumDimension) / max(viewport.width, viewport.height))
        return try raster(scale: Size2D(width: scale, height: scale))
    }

    /// Crop on the final display grid before downsampling or compositing in SwiftUI.
    static func pagePixels(_ page: PDFPagePreview, frame: CGRect, visible: CGRect, scale: CGFloat,
                           opaque: Bool = true, background: SIMD4<UInt8> = .zero,
                           maximumDimension: CGFloat = 4096) -> (RasterPixels, CGRect)? {
        let area = frame.intersection(visible)
        guard !area.isNull, !area.isEmpty else { return nil }
        let local = frame.offsetBy(dx: -area.minX, dy: -area.minY)
        let scene = Self(viewport: area.size, background: background) { canvas, grid in
            try page.draw(into: &canvas, frame: pixelFrame(local, scale: grid), opaque: opaque)
        }
        guard let pixels = try? scene.pixels(scale: scale, maximumDimension: maximumDimension) else { return nil }
        return (pixels, area)
    }

    /// Isolate one native annotation on its page's display grid. Clip the
    /// translated artwork against the stationary paper and scrolling viewport.
    @MainActor
    static func annotationPixels(_ annotation: PDFAnnotation, on page: PDFPage, box: PDFDisplayBox,
                                 paper: CGRect, visible: CGRect, offset: CGSize = .zero,
                                 scale: CGFloat) -> (RasterPixels, CGRect)? {
        PDFMetalDocument.installPageDrawing()
        let isolated = page.rasterPreview(for: box, foreground: { [annotation] }, overlaysOnly: true)
        let moved = paper.offsetBy(dx: offset.width, dy: offset.height)
        let size = isolated.pageSize
        let outset = max(8, annotation.border?.lineWidth ?? 0)
        guard size.width > 0, size.height > 0,
              let bounds = try? PDFGeometry.rect(annotation.bounds.insetBy(dx: -outset, dy: -outset)),
              let ink = isolated.previewBounds(for: bounds) else { return nil }
        let x = moved.width / size.width, y = moved.height / size.height
        let mark = CGRect(x: moved.minX + ink.origin.x * x, y: moved.minY + ink.origin.y * y,
                          width: ink.size.width * x, height: ink.size.height * y)
        return pagePixels(isolated, frame: moved, visible: visible.intersection(paper).intersection(mark),
                          scale: scale, opaque: false)
    }

}

struct ReaderMetalTurnScene {
    let identity: UUID
    let viewport: CGSize
    let paper: CGRect
    let page: ReaderTurnPage
}

struct ReaderPageTurnDestination {
    let scene: ReaderMetalTurnScene
    /// A prepared destination can be published once its origin is still the displayed page.
    let commit: @MainActor () -> Bool
}

enum ReaderPageTurnMotion {
    static func pixelAligned(_ point: CGPoint, scale: CGFloat) -> CGPoint {
        CGPoint(x: (point.x * scale).rounded() / scale, y: (point.y * scale).rounded() / scale)
    }

    enum SlideAction { case follow, complete, rebound }

    struct SlideThresholds {
        var release: CGFloat = 0.35
        var earlyMovingRight: CGFloat = 0.60
        var earlyMovingLeft: CGFloat = 0.60

        func action(distance: CGFloat, width: CGFloat, movingRight: Bool, released: Bool) -> SlideAction {
            guard width > 0 else { return released ? .rebound : .follow }
            let early = movingRight ? earlyMovingRight : earlyMovingLeft
            if distance > width * early { return .complete }
            if released { return distance >= width * release ? .complete : .rebound }
            return .follow
        }
    }

    static func slideCanvasOrigin(viewport: CGSize, canvas: CGSize, centeredVertically: Bool) -> CGPoint {
        CGPoint(x: max(0, (viewport.width - canvas.width) / 2),
                y: centeredVertically ? max(0, (viewport.height - canvas.height) / 2) : 0)
    }

    static func slidePageOrigins(width: CGFloat, travel: CGFloat, right: Bool) -> (foreground: CGFloat, background: CGFloat) {
        if right { return (-travel, (width - travel) * 0.12) }
        return (travel - width, travel * 0.12)
    }

    static func completes(distance: CGFloat, velocity: CGFloat, width: CGFloat) -> Bool {
        guard width > 0, distance >= min(40, width * 0.07) else { return false }
        if velocity < -340, distance < width * 0.65 { return false }
        return distance >= width * 0.32 || distance + max(0, velocity) * 0.18 >= width * 0.32
    }
}
