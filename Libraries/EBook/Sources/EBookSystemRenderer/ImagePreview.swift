import EBookLayout
import EBookStyles
import GraphicsCore
import Foundation

public extension EBookSVGImages {
    func preview(_ reference: EBookReference, fitting limit: Size2D = .init(width: 2048, height: 2048),
                 background: RGBColor? = nil) -> RasterPixels? {
        SystemCanvas.withSurfaces { renderPreview(reference, fitting: limit, background: background) }
    }
}

public extension EBookLayout.ImagePreview {
    @concurrent func load() async -> RasterPixels? {
        if package.isSVGImage(reference) {
            return EBookSVGImages(publication: package).preview(reference)
        }
        return EBookLayout.decodedImage(reference, in: package, maxSize: 4096)
    }
}
