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
typealias Dict = CGPDFDictionaryRef
typealias List = CGPDFArrayRef
typealias Stream = CGPDFStreamRef

func dict(_ d: Dict, _ key: String) -> Dict? {
    var item: Dict?
    CGPDFDictionaryGetDictionary(d, key, &item)
    return item
}
func list(_ d: Dict, _ key: String) -> List? {
    var item: List?
    CGPDFDictionaryGetArray(d, key, &item)
    return item
}
func stream(_ d: Dict, _ key: String) -> Stream? {
    var item: Stream?
    CGPDFDictionaryGetStream(d, key, &item)
    return item
}
func has(_ d: Dict, _ key: String) -> Bool {
    var item: CGPDFObjectRef?
    return CGPDFDictionaryGetObject(d, key, &item)
}
func name(_ d: Dict, _ key: String) -> String? {
    var ptr: UnsafePointer<CChar>?
    guard CGPDFDictionaryGetName(d, key, &ptr) else { return nil }
    return ptr.map { String(cString: $0) }
}
func integer(_ d: Dict, _ key: String) throws -> Int {
    var n = 0
    guard CGPDFDictionaryGetInteger(d, key, &n), (0...1_000_000).contains(n) else { throw PDFUnsupported(key) }
    return n
}
func number(_ a: List, _ i: Int) throws -> Double {
    var n: CGFloat = 0
    guard i < CGPDFArrayGetCount(a), CGPDFArrayGetNumber(a, i, &n), abs(n) < 1e8 else {
        throw PDFUnsupported("array number")
    }
    return n
}
func numbers(_ a: List?, _ count: Int) throws -> [Double] {
    guard let a, CGPDFArrayGetCount(a) == count else { throw PDFUnsupported("array length") }
    return try (0..<count).map { try number(a, $0) }
}
// CGPDF removes preceding transport filters and leaves the JPEG 2000
// payload compressed. Detect it before interpreting BitsPerComponent or Decode.
enum PDFJPX {
    static func applies(to dictionary: Dict) -> Bool {
        if let filter = name(dictionary, "Filter") { return filter == "JPXDecode" }
        guard let filters = list(dictionary, "Filter") else { return false }
        let count = CGPDFArrayGetCount(filters)
        var last: UnsafePointer<CChar>?
        guard count > 0, CGPDFArrayGetName(filters, count - 1, &last), let last else { return false }
        return String(cString: last) == "JPXDecode"
    }

    static func samples(_ data: Data, format: CGPDFDataFormat, dictionary: Dict,
                        width: Int, height: Int, components: Int?) throws -> Data {
        guard format == .JPEG2000,
              try !has(dictionary, "SMaskInData") || integer(dictionary, "SMaskInData") == 0,
              let bytes = RasterDecoder.jpeg2000Samples(data, width: width, height: height, components: components)
        else { throw PDFUnsupported("JPEG 2000 dimensions, color or alpha") }
        return bytes
    }
}

func decoded(_ s: Stream) throws -> Data {
    var format = CGPDFDataFormat.raw
    let data = try require(CGPDFStreamCopyData(s, &format), "stream filter") as Data
    guard format == .raw, data.count <= 32 << 20 else { throw PDFUnsupported("compressed or oversized stream") }
    return data
}
