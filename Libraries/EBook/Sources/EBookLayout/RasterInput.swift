import GraphicsCore
import EBookStyles

extension LayoutPublication {
    func raster(_ reference: EBookReference, maxSize: Int?) throws -> RasterInput? {
        guard let bytes = try imageData(for: reference) else { return nil }
        return RasterDecoder.decode(bytes, mimeType: reference.inlineImage?.format.rawValue, maxSize: maxSize)
    }
}
