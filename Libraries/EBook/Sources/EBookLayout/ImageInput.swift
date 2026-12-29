import GraphicsCore
import EBookStyles

extension LayoutPublication {
    func raster(_ reference: EBookReference, maxSize: Int?) throws -> ImageInput? {
        guard let bytes = try imageData(for: reference) else { return nil }
        return ImageDecoder.decode(bytes, mimeType: reference.inlineImage?.format.rawValue, maxSize: maxSize)
    }
}
