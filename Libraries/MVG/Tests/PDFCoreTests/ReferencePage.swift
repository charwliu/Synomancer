import CoreGraphics
import Foundation
@_spi(PDFRendering) import PDFCore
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
    let displayZoom = displayScale.map { width / $0 / size.width }
    guard let page = document.page(at: number), let rgb = CGColorSpace(name: CGColorSpace.sRGB),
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
    context.concatenate(try PageGeometry(page).userToPage)
    try drawQuartzPage(number, bytes: data, document: document, in: context, annotations: annotations,
                       displayZoom: displayZoom)
    try Task.checkCancellation()
    guard let image = context.makeImage() else { throw PDFUnsupported("Quartz pixels") }
    return image
}
