import CoreGraphics
import Foundation
import GraphicsCore
import GraphicsCoreCG
@_spi(EBook) import GraphicsCoreCT
import SVGSystemRenderer
@_spi(Reader) import EBook

@_spi(Reader) extension SystemPageRenderer {
    /// Produces a complete image in a private context. The caller receives no partial surface on failure.
    public func render(_ snapshot: EBookFixedPageSnapshot) throws -> CGImage {
        try render(snapshot.surface)
    }

    public func render(_ snapshot: EBookTextPageSnapshot) throws -> CGImage {
        try render(snapshot.surface)
    }

    private func render(_ snapshot: EBookArtworkSurface) throws -> CGImage {
        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        guard let sRGB = CGColorSpace(name: CGColorSpace.sRGB),
              let canvas = CGContext(data: nil, width: snapshot.pixelWidth, height: snapshot.pixelHeight,
                                     bitsPerComponent: 8, bytesPerRow: snapshot.pixelWidth * 4,
                                     space: sRGB, bitmapInfo: bitmapInfo) else { throw EBookError.resourceLimit }
        canvas.translateBy(x: 0, y: CGFloat(snapshot.pixelHeight))
        canvas.scaleBy(x: snapshot.pixelsPerPoint, y: -snapshot.pixelsPerPoint)
        canvas.translateBy(x: -snapshot.crop.minX, y: -snapshot.crop.minY)
        canvas.clip(to: snapshot.crop)
        var images: [ImageID: CGImage] = [:]
        for command in snapshot.artwork.commands {
            try Task.checkCancellation()
            switch command {
            case .save: canvas.saveGState()
            case .restore: canvas.restoreGState()
            case .clip(let path):
                canvas.addPath(try GraphicsCG.path(path))
                canvas.clip()
            case .transform(let transform): canvas.concatenate(transform)
            case .fill(let color, let rect):
                canvas.setFillColor(try GraphicsCG.color(color))
                canvas.fill(rect)
            case .text(let text, let color):
                canvas.setFillColor(try GraphicsCG.color(color))
                try CoreTextFonts.drawHorizontal(text, in: canvas)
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
        try Task.checkCancellation()
        guard let image = canvas.makeImage() else { throw EBookError.resourceLimit }
        return image
    }
}
