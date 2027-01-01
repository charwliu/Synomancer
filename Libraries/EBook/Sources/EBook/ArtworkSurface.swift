import GraphicsCore
import EBookLayout

package struct EBookArtworkSurface: Sendable {
    package struct Viewport: Sendable {
        package let crop: Rect2D
        package let pixelsPerPoint: Double
        package let pixelWidth: Int
        package let pixelHeight: Int
        package let pageToPixels: Affine2D

        package init(bounds: Rect2D, crop: Rect2D?, pixelsPerPoint: Double, fillsPixelExtent: Bool = false) throws {
            let crop = (crop ?? bounds).intersection(bounds)
            let width = (crop.width * pixelsPerPoint).rounded(.up)
            let height = (crop.height * pixelsPerPoint).rounded(.up)
            guard pixelsPerPoint.isFinite, pixelsPerPoint > 0, !crop.isEmpty,
                  crop.minX.isFinite, crop.minY.isFinite, width > 0, height > 0,
                  width <= 16384, height <= 16384, width * height <= Double((64 << 20) / 4)
            else { throw EBookError.invalidConfiguration }
            // A preview tile is presented in its exact logical frame. Fit both edges
            // to the raster extent so a fractional trailing pixel cannot clip the grid.
            let scaleX = fillsPixelExtent ? width / crop.width : pixelsPerPoint
            let scaleY = fillsPixelExtent ? height / crop.height : pixelsPerPoint
            let x = -crop.minX * scaleX, y = -crop.minY * scaleY
            guard scaleX.isFinite, scaleY.isFinite, x.isFinite, y.isFinite else { throw EBookError.invalidConfiguration }
            pageToPixels = Affine2D(a: scaleX, b: 0, c: 0, d: scaleY, tx: x, ty: y)
            self.crop = crop
            self.pixelsPerPoint = pixelsPerPoint
            pixelWidth = Int(width)
            pixelHeight = Int(height)
        }

        func localRects(_ pageRects: [Rect2D]) -> [Rect2D] {
            // Preserve the size of a fully visible fragment across translations.
            pageRects.map { crop.contains($0) ? $0 : $0.intersection(crop) }.filter { !$0.isEmpty }
                .map { $0.offsetBy(dx: -crop.minX, dy: -crop.minY) }
        }
    }

    package let artwork: EBookPageArtwork
    package let viewport: Viewport
    package var crop: Rect2D { viewport.crop }
    package var pixelsPerPoint: Double { viewport.pixelsPerPoint }
    package var pixelWidth: Int { viewport.pixelWidth }
    package var pixelHeight: Int { viewport.pixelHeight }

}
