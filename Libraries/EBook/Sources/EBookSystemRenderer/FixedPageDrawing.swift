import CoreGraphics
import Foundation
import GraphicsCore
import GraphicsCoreCG
#if EBOOK_HB_ONLY
import SVGHBRenderer
@_spi(Reader) import EBookHB
#else
@_spi(EBook) import GraphicsCoreCT
import SVGSystemRenderer
@_spi(Reader) import EBook
#endif

@_spi(Reader) extension SystemPageRenderer {
    /// Produces a complete image in a private context. The caller receives no partial surface on failure.
    public func render(_ snapshot: EBookFixedPageSnapshot) throws -> CGImage {
        try render(snapshot.surface)
    }

    public func render(_ snapshot: EBookTextPageSnapshot) throws -> CGImage {
        try render(snapshot.surface)
    }

    public func render(_ snapshot: EBookTextSpreadSnapshot) throws -> CGImage {
        try render(viewport: snapshot.viewport) { canvas in
            try paint(snapshot.leading.surface, in: canvas)
            try paint(snapshot.following.surface, in: canvas)
        }
    }

    public func render(_ snapshot: EBookFixedViewportSnapshot) throws -> CGImage {
        try render(viewport: snapshot.viewport) { canvas in
            for item in snapshot.placements {
                try Task.checkCancellation()
                canvas.saveGState()
                defer { canvas.restoreGState() }
                canvas.translateBy(x: item.origin.x - item.page.crop.minX, y: item.origin.y - item.page.crop.minY)
                try paint(item.page.surface, in: canvas)
            }
        }
    }

    public func render(_ snapshot: EBookTextViewportSnapshot) throws -> CGImage {
        try render(viewport: snapshot.viewport) { canvas in
            for fragment in snapshot.fragments {
                try Task.checkCancellation()
                let origin = fragment.originInViewport
                canvas.saveGState()
                defer { canvas.restoreGState() }
                canvas.translateBy(x: origin.x, y: origin.y)
                try paint(fragment.placement.page.surface, in: canvas)
            }
        }
    }

    /// Draw a complete page or scroll row into its native backing view after rasterization succeeds.
    public func draw(_ page: EBookTextPageSnapshot, at origin: CGPoint = .zero, in context: CGContext) throws {
        try blit(render(page), scale: page.pixelsPerPoint, at: origin, in: context)
    }

    private func render(_ snapshot: EBookArtworkSurface) throws -> CGImage {
        try render(viewport: snapshot.viewport) { canvas in try paint(snapshot, in: canvas) }
    }

    private func render(viewport: EBookArtworkSurface.Viewport, paint: (CGContext) throws -> Void) throws -> CGImage {
        try Task.checkCancellation()
        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        guard let sRGB = CGColorSpace(name: CGColorSpace.sRGB),
              let canvas = CGContext(data: nil, width: viewport.pixelWidth, height: viewport.pixelHeight,
                                     bitsPerComponent: 8, bytesPerRow: viewport.pixelWidth * 4,
                                     space: sRGB, bitmapInfo: bitmapInfo) else { throw EBookError.resourceLimit }
        #if os(macOS)
        // Match the Metal glyph atlas coverage in snapshot output.
        canvas.setShouldSmoothFonts(false)
        #endif
        canvas.translateBy(x: 0, y: CGFloat(viewport.pixelHeight))
        canvas.scaleBy(x: viewport.pixelsPerPoint, y: -viewport.pixelsPerPoint)
        canvas.translateBy(x: -viewport.crop.minX, y: -viewport.crop.minY)
        canvas.clip(to: viewport.crop)
        try paint(canvas)
        try Task.checkCancellation()
        guard let image = canvas.makeImage() else { throw EBookError.resourceLimit }
        return image
    }

    private func paint(_ snapshot: EBookArtworkSurface, in canvas: CGContext) throws {
        canvas.saveGState()
        defer { canvas.restoreGState() }
        canvas.clip(to: snapshot.crop)
        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        guard let sRGB = canvas.colorSpace else { throw EBookError.invalidConfiguration }
        var images: [ImageID: CGImage] = [:]
        for command in snapshot.artwork.commands {
            try Task.checkCancellation()
            switch command {
            case .beginGroup(let bounds, let opacity, let blend):
                canvas.saveGState()
                canvas.setAlpha(opacity)
                canvas.setBlendMode(blend)
                canvas.beginTransparencyLayer(in: bounds, auxiliaryInfo: nil)
            case .endGroup:
                canvas.endTransparencyLayer()
                canvas.restoreGState()
            case .save: canvas.saveGState()
            case .restore: canvas.restoreGState()
            case .clip(let path):
                canvas.addPath(try GraphicsCG.path(path))
                canvas.clip()
            case .transform(let transform): canvas.concatenate(transform)
            case .fill(let color, let rect):
                canvas.setFillColor(try GraphicsCG.color(color))
                canvas.fill(rect)
            case .fillPath(let color, let path):
                canvas.setFillColor(try GraphicsCG.color(color))
                canvas.beginPath()
                canvas.addPath(try GraphicsCG.path(path))
                canvas.fillPath()
            case .text(let text, let color):
                canvas.setFillColor(try GraphicsCG.color(color))
                #if EBOOK_HB_ONLY
                let path = CGMutablePath()
                for run in text.runs {
                    for glyph in run.glyphs {
                        guard let outline = try text.fonts.outline(glyph.id, in: run.font) else {
                            throw EBookError.unsupportedFeature
                        }
                        let transform = CGAffineTransform(scaleX: run.fontSize, y: run.fontSize)
                            .concatenating(try glyph.transform.map(GraphicsCG.transform) ?? .identity)
                            .concatenating(.init(translationX: glyph.position.x, y: glyph.position.y))
                            .concatenating(try GraphicsCG.transform(run.runToUser))
                        path.addPath(try GraphicsCG.path(outline), transform: transform)
                    }
                }
                canvas.beginPath()
                canvas.addPath(path)
                canvas.fillPath()
                #else
                try CoreTextFonts.drawPositioned(text, in: canvas)
                #endif
            case .svg(let scene): try SVGSystemRenderer.draw(scene, in: canvas)
            case .image(let id, let rect):
                let image: CGImage
                if let cached = images[id] {
                    image = cached
                } else {
                    let source = try snapshot.artwork.resources.image(id)
                    guard let provider = CGDataProvider(data: Data(source.bytes) as CFData),
                          let decoded = CGImage(width: source.width, height: source.height, bitsPerComponent: 8,
                                                bitsPerPixel: 32, bytesPerRow: source.rowBytes, space: sRGB,
                                                bitmapInfo: .init(rawValue: bitmapInfo), provider: provider,
                                                decode: nil, shouldInterpolate: true, intent: .defaultIntent)
                    else { throw EBookError.missingResource }
                    images[id] = decoded
                    image = decoded
                }
                canvas.saveGState()
                canvas.translateBy(x: rect.minX, y: rect.maxY)
                canvas.scaleBy(x: 1, y: -1)
                canvas.draw(image, in: CGRect(origin: .zero, size: rect.size))
                canvas.restoreGState()
            }
        }
    }

    private func blit(_ image: CGImage, scale: CGFloat, at origin: CGPoint,
                      in context: CGContext) throws {
        try Task.checkCancellation()
        let size = CGSize(width: CGFloat(image.width) / scale, height: CGFloat(image.height) / scale)
        context.saveGState()
        defer { context.restoreGState() }
        context.translateBy(x: origin.x, y: origin.y + size.height)
        context.scaleBy(x: 1, y: -1)
        context.interpolationQuality = .none
        context.draw(image, in: CGRect(origin: .zero, size: size))
    }
}

@_spi(Reader) extension SystemPageRenderer: EBookNativeSpreadDrawing {
    public func draw(_ spread: EBookTextSpreadSnapshot, at origin: CGPoint, in context: CGContext) throws {
        let image = try render(spread)
        context.saveGState()
        defer { context.restoreGState() }
        context.clip(to: CGRect(origin: origin, size: spread.crop.size))
        try blit(image, scale: spread.pixelsPerPoint, at: origin, in: context)
    }
}
