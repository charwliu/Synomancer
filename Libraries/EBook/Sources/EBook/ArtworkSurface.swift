import GraphicsCore
import EBookLayout

package struct EBookArtworkSurface: Sendable {
    package struct Viewport: Sendable {
        package let crop: Rect2D
        package let pixelsPerPoint: Double
        package let pixelWidth: Int
        package let pixelHeight: Int

        package init(bounds: Rect2D, crop: Rect2D?, pixelsPerPoint: Double) throws {
            let crop = (crop ?? bounds).intersection(bounds)
            let width = (crop.width * pixelsPerPoint).rounded(.up)
            let height = (crop.height * pixelsPerPoint).rounded(.up)
            guard pixelsPerPoint.isFinite, pixelsPerPoint > 0, !crop.isEmpty,
                  crop.minX.isFinite, crop.minY.isFinite, width > 0, height > 0,
                  width <= 16384, height <= 16384, width * height <= Double((64 << 20) / 4),
                  (crop.minX * pixelsPerPoint).isFinite, (crop.minY * pixelsPerPoint).isFinite
            else { throw EBookError.invalidConfiguration }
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
