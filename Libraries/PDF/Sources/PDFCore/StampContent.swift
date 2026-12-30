import GraphicsCore
import Foundation

public enum PDFStamp: Sendable, Equatable {
    case named(String)
    case vector(PDFVectorStamp)
    case image(PDFStampImage)
}

/// A visible mark, independent of certificate-based signature fields.
public enum PDFSignatureAppearance: Sendable, Equatable {
    case handwritten([[Point2D]])
    case typed(String, fontName: String)
    case image(PDFStampImage)
}

/// Keep the original PDF alive across detached copies and page moves.
/// Resolve pixels only when a client actually reads or rebuilds the stamp.
final class StampImageSource {
    private let reader: PDFReadingSnapshot
    private let page, index: Int
    private var cached: PDFStampImage?

    init(reader: PDFReadingSnapshot, page: Int, index: Int) {
        self.reader = reader
        self.page = page
        self.index = index
    }

    func image() throws -> PDFStampImage {
        if let cached { return cached }
        let data = try require(StampSamples.read(page: require(reader.documentRef?.page(at: page)), index: index))
        let image = try PDFStampImage(width: data.width, height: data.height, samples: data.rgb, alpha: data.mask)
        cached = image
        return image
    }
}
