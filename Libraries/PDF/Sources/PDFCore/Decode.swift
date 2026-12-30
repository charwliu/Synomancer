import CoreGraphics
import Foundation
@_spi(PDFRendering) import GraphicsCore

public struct PDFUnsupported: Error, CustomStringConvertible {
    public let description: String
    public init(_ reason: String) { description = reason }
}

func require<T>(_ value: T?, _ reason: String = "invalid PDF operand") throws -> T {
    guard let value else { throw PDFUnsupported(reason) }
    return value
}
// The stream reader removes preceding transport filters and leaves the JPEG 2000
// payload compressed. Detect it before interpreting BitsPerComponent or Decode.
enum PDFJPX {
    static func applies(to dictionary: ResourceDict) -> Bool {
        if let filter = name(dictionary, "Filter") { return filter == "JPXDecode" }
        guard let filters = list(dictionary, "Filter") else { return false }
        let count = resourceCount(filters)
        var last: String?
        guard count > 0, resourceName(filters, count - 1, &last), let last else { return false }
        return last == "JPXDecode"
    }

    static func samples(_ data: Data, format: ImagePayloadFormat, dictionary: ResourceDict,
                        width: Int, height: Int, components: Int?) throws -> Data {
        guard format == .jpeg2000,
              try !has(dictionary, "SMaskInData") || integer(dictionary, "SMaskInData") == 0,
              let bytes = ImageDecoder.jpeg2000Samples(data, width: width, height: height, components: components)
        else { throw PDFUnsupported("JPEG 2000 dimensions, color or alpha") }
        return bytes
    }
}
