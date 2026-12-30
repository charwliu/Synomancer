import CoreGraphics
import Foundation
@_spi(PDFRendering) @testable import PDFCore
@testable import PDFViewer

// The system rasterizer is an independent test oracle, never a viewer option.
enum PDFReferenceBackend { case mvg, quartz }

extension ViewerRevision {
    func image(_ number: Int, width: CGFloat, annotations: AnnotationMode = .screen,
               backend: PDFReferenceBackend, displayScale: CGFloat? = nil) async throws -> CGImage {
        if backend == .mvg {
            return try await image(number, width: width, annotations: annotations, displayScale: displayScale)
        }
        return try referenceImage(number, width: width, annotations: annotations, displayScale: displayScale)
    }

    func referenceImage(_ number: Int, width: CGFloat, annotations: AnnotationMode = .screen,
                        displayScale: CGFloat? = 1) throws -> CGImage {
        try referencePage(copy.data, number, width: width, size: sizes[number - 1],
                          annotations: annotations, displayScale: displayScale)
    }
}

func referencePage(_ data: Data, _ number: Int, width: CGFloat, size: CGSize,
                   annotations: AnnotationMode, displayScale: CGFloat? = nil) throws -> CGImage {
    guard let provider = CGDataProvider(data: data as CFData), let document = CGPDFDocument(provider) else {
        throw PDFUnsupported("reference document")
    }
    let scale = min(
        width / size.width, sqrt(12_000_000 / (size.width * size.height)), 8192 / max(size.width, size.height))
    let rounding: FloatingPointRoundingRule = annotations == .print ? .down : .up
    let w = max(1, Int((size.width * scale).rounded(rounding)))
    let h = max(1, Int((size.height * scale).rounded(rounding)))
    let pixels = CGSize(width: w, height: h)
    let displayZoom = displayScale.map { Double(width / $0 / size.width) }
    guard document.page(at: number) != nil, let rgb = CGColorSpace(name: CGColorSpace.sRGB),
          let context = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                  space: rgb, bitmapInfo: CGBitmapInfo.byteOrder32Little.rawValue |
                                      CGImageAlphaInfo.premultipliedFirst.rawValue) else {
        throw PDFUnsupported("Quartz bitmap")
    }
    context.setFillColor(red: 1, green: 1, blue: 1, alpha: 1)
    context.fill(CGRect(x: 0, y: 0, width: w, height: h))
    context.translateBy(x: 0, y: CGFloat(h))
    context.scaleBy(x: 1, y: -1)
    context.scaleBy(x: pixels.width / size.width, y: pixels.height / size.height)
    context.concatenate(try PageGeometry(require(PDFDocumentRef(data: data).page(at: number))).userToPage)
    try drawQuartzPage(number, bytes: data, document: document, in: context, annotations: annotations,
                       displayZoom: displayZoom)
    try Task.checkCancellation()
    guard let image = context.makeImage() else { throw PDFUnsupported("Quartz pixels") }
    return image
}

// Keep the system oracle isolated from production page replay.
private func drawQuartzPage(_ number: Int, bytes: Data, document: CGPDFDocument,
                            in context: CGContext, annotations: AnnotationMode, displayZoom: Double?) throws {
    let ref = try PDFDocumentRef(data: bytes)
    var selected = number
    var data: Data?
    if ref.catalog["OCProperties"] != nil {
        data = try PDFRedactedCopy.resolvedLayers(ref, pages: number...number, annotations: annotations,
                                                  displayZoom: displayZoom)
        let geometry = try PageGeometry(require(ref.page(at: number)))
        let flip = CGAffineTransform(a: 1, b: 0, c: 0, d: -1, tx: 0, ty: geometry.size.height)
        context.concatenate(flip.concatenating(geometry.userToPage.inverted()))
        selected = 1
    } else if annotations != .omitted {
        data = try drawingSource(bytes, document: ref, pages: number...number, printing: annotations == .print,
                                 displayZoom: annotations == .screen ? displayZoom : nil)
    }
    let source: CGPDFDocument
    if let data, let provider = CGDataProvider(data: data as CFData) {
        source = try require(CGPDFDocument(provider))
    } else { source = document }
    context.drawPDFPage(try require(source.page(at: selected)))
}

// Raw dictionaries and streams are inspected independently of the writer.
// Retain the document for the lifetime of the tested revision.
private nonisolated(unsafe) var oracleKey: UInt8 = 0
extension PDFCore.PDFDocument {
    var oracleDocument: CGPDFDocument? {
        guard let ref = documentRef else { return nil }
        if let cached = objc_getAssociatedObject(ref, &oracleKey) { return (cached as! CGPDFDocument) }
        guard let data = page(at: 0)?.source, let provider = CGDataProvider(data: data as CFData),
              let result = CGPDFDocument(provider) else { return nil }
        objc_setAssociatedObject(ref, &oracleKey, result, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        return result
    }
}
extension PDFCore.PDFPage {
    var oraclePage: CGPDFPage? {
        guard let provider = CGDataProvider(data: source as CFData) else { return nil }
        if let cached = objc_getAssociatedObject(reader, &oracleKey) { return (cached as! CGPDFDocument).page(at: index + 1) }
        guard let pdf = CGPDFDocument(provider) else { return nil }
        objc_setAssociatedObject(reader, &oracleKey, pdf, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        return pdf.page(at: index + 1)
    }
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
func decoded(_ s: Stream) throws -> Data {
    var format = CGPDFDataFormat.raw
    let data = try require(CGPDFStreamCopyData(s, &format), "stream filter") as Data
    guard format == .raw, data.count <= 32 << 20 else { throw PDFUnsupported("compressed or oversized stream") }
    return data
}
func annotationDate(_ annotation: Dict, _ key: String) -> Date? {
    var value: CGPDFStringRef?
    guard CGPDFDictionaryGetString(annotation, key, &value), let value,
          CGPDFStringGetLength(value) <= 128 else { return nil }
    return CGPDFStringCopyDate(value) as Date?
}

func string(_ d: Dict, _ key: String, limit: Int = 1 << 20) -> String? {
    var item: CGPDFStringRef?
    guard CGPDFDictionaryGetString(d, key, &item), let item, CGPDFStringGetLength(item) <= limit,
        let value = CGPDFStringCopyTextString(item)
    else { return nil }
    return value as String
}
