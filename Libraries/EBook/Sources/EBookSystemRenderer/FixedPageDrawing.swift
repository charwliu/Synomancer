import CoreGraphics
import Foundation
import GraphicsCore
import GraphicsCoreCG
import EBookLayout
import GraphicsCoreHB
@_spi(QuartzText) import GraphicsCoreHBCG
import SVGHBRenderer
@_spi(Reader) import EBook

/// Per-call diagnostic counters. Durations use monotonic milliseconds.
@_spi(Reader) public final class EBookQuartzProfile {
    public fileprivate(set) var setup = 0.0, paths = 0.0, fill = 0.0, publish = 0.0
    public fileprivate(set) var pathCount = 0, batches = 0, glyphs = 0
    public fileprivate(set) var prepare = 0.0, show = 0.0
    fileprivate init() {}
    fileprivate func now() -> Double { Double(DispatchTime.now().uptimeNanoseconds) / 1e6 }
}

@_spi(Reader) extension SystemPageRenderer {
    public func profile(_ page: EBookTextPageSnapshot, batch: Bool) throws -> (CGImage, EBookQuartzProfile) {
        let stats = EBookQuartzProfile()
        let image = try render(viewport: page.surface.viewport, stats: stats) { canvas in
            try paint(page.surface, in: canvas, batch: batch, stats: stats)
        }
        return (image, stats)
    }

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

    private func render(viewport: EBookArtworkSurface.Viewport, stats: EBookQuartzProfile? = nil, paint: (CGContext) throws -> Void) throws -> CGImage {
        try Task.checkCancellation()
        let start = stats?.now() ?? 0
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
        canvas.clip(to: try GraphicsCG.rect(viewport.crop))
        if let stats { stats.setup = stats.now() - start }
        try paint(canvas)
        try Task.checkCancellation()
        let publish = stats?.now() ?? 0
        guard let image = canvas.makeImage() else { throw EBookError.resourceLimit }
        if let stats { stats.publish = stats.now() - publish }
        return image
    }

    /// The snapshot records a single translated run per eligible outline.
    /// Reject the whole run before drawing if Quartz cannot reproduce its face.
    private func drawGlyphs(_ blob: TextBlob, in canvas: CGContext, stats: EBookQuartzProfile?) -> Bool {
        let start = stats?.now() ?? 0
        guard blob.runs.count == 1, let run = blob.runs.first, !run.glyphs.isEmpty,
              let fonts = blob.fonts as? HBFonts, let font = fonts.drawingFont(run.font),
              let transform = try? GraphicsCG.transform(run.runToUser) else { return false }
        var ids = [CGGlyph]()
        var positions = [CGPoint]()
        ids.reserveCapacity(run.glyphs.count)
        positions.reserveCapacity(run.glyphs.count)
        for glyph in run.glyphs {
            guard glyph.transform == nil, let id = CGGlyph(exactly: glyph.id.value),
                  id > 0, Int(id) < font.numberOfGlyphs else { return false }
            ids.append(id)
            positions.append(CGPoint(x: glyph.position.x, y: -glyph.position.y))
        }
        let matrix = canvas.textMatrix
        let position = canvas.textPosition
        canvas.saveGState()
        canvas.concatenate(transform)
        canvas.scaleBy(x: 1, y: -1)
        canvas.textMatrix = .identity
        canvas.setFont(font)
        canvas.setFontSize(run.fontSize)
        canvas.setTextDrawingMode(.fill)
        canvas.setAllowsFontSubpixelPositioning(true)
        canvas.setShouldSubpixelPositionFonts(true)
        canvas.setAllowsFontSubpixelQuantization(false)
        canvas.setShouldSubpixelQuantizeFonts(false)
        let ready = stats?.now() ?? 0
        canvas.showGlyphs(ids, at: positions)
        canvas.restoreGState()
        canvas.textMatrix = matrix
        canvas.textPosition = position
        if let stats {
            stats.batches += 1
            stats.glyphs += ids.count
            stats.prepare += ready - start
            stats.show += stats.now() - ready
        }
        return true
    }

    private func paint(_ snapshot: EBookArtworkSurface, in canvas: CGContext, batch: Bool = true, stats: EBookQuartzProfile? = nil) throws {
        canvas.saveGState()
        defer { canvas.restoreGState() }
        canvas.clip(to: try GraphicsCG.rect(snapshot.crop))
        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        guard let sRGB = canvas.colorSpace else { throw EBookError.invalidConfiguration }
        var images: [ImageID: CGImage] = [:]
        // Only substitute positioned runs. Image IDs in the atlas stream
        // belong to a different resource scope, so replay all other originals.
        let runs = batch ? snapshot.artwork.hbAtlas?.commands : nil
        for (index, command) in snapshot.artwork.commands.enumerated() {
            try Task.checkCancellation()
            switch command {
            case .beginGroup(let bounds, let opacity, let blend):
                canvas.saveGState()
                canvas.setAlpha(opacity)
                SystemCanvas(canvas).setBlendMode(blend.drawingMode)
                canvas.beginTransparencyLayer(in: try GraphicsCG.rect(bounds), auxiliaryInfo: nil)
            case .endGroup:
                canvas.endTransparencyLayer()
                canvas.restoreGState()
            case .save: canvas.saveGState()
            case .restore: canvas.restoreGState()
            case .clip(let path):
                canvas.addPath(try GraphicsCG.path(path))
                canvas.clip()
            case .transform(let transform): canvas.concatenate(try GraphicsCG.transform(transform))
            case .fill(let color, let rect):
                canvas.setFillColor(try GraphicsCG.color(color))
                canvas.fill(try GraphicsCG.rect(rect))
            case .fillPath(let color, let path):
                canvas.setFillColor(try GraphicsCG.color(color))
                if let runs, case .text(let blob, _) = runs[index],
                   drawGlyphs(blob, in: canvas, stats: stats) { continue }
                let start = stats?.now() ?? 0
                canvas.beginPath()
                canvas.addPath(try GraphicsCG.path(path))
                let ready = stats?.now() ?? 0
                canvas.fillPath()
                if let stats {
                    stats.pathCount += 1
                    stats.paths += ready - start
                    stats.fill += stats.now() - ready
                }
            case .text(let text, let color):
                canvas.setFillColor(try GraphicsCG.color(color))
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
                canvas.draw(image, in: CGRect(origin: .zero, size: try GraphicsCG.size(rect.size)))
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
