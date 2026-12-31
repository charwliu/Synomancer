import CoreGraphics
import Foundation
import PDFRenderer
import XCTest
@_spi(PDFRendering) import PDFCore

final class StampDisplayTests: XCTestCase {
    @MainActor func testAdoptedStampsAndSignaturesWithZeroWidthBorderDrawInOverlay() throws {
        PDFMetalDocument.installPageDrawing()
        let artwork = "1 0 0 rg 1 1 38 21 re f"
        let document = try XCTUnwrap(PDFDocument(data: fixture("", annotation: "/Annots [10 0 R 11 0 R]",
            extraObjects: [
                "<< /Subtype /Stamp /Rect [8 12 48 35] /Name /Approved /BS << /W 0 >> /AP << /N 12 0 R >> >>",
                "<< /Subtype /Stamp /Rect [8 38 48 61] /Name /Signature /ReaddleSignType 1 /BS << /W 0 >> /AP << /N 12 0 R >> >>",
                "<< /Type /XObject /Subtype /Form /BBox [0 0 40 23] /Length \(artwork.utf8.count) >>\nstream\n\(artwork)\nendstream"
            ])))
        let page = try XCTUnwrap(document.page(at: 0))
        let originals = page.annotations
        XCTAssertEqual(originals.count, 2)
        XCTAssertTrue(originals[1].isHandwrittenSignature)

        for original in originals {
            let appearance = try XCTUnwrap(original.importedAppearance)
            let replacement = PDFAnnotation(bounds: original.bounds, forType: .stamp, withProperties: nil)
            replacement.stampName = original.stampName
            replacement.appearance = .imported(appearance)
            if original.isHandwrittenSignature {
                XCTAssertTrue(replacement.setValue(NSNumber(value: 1), forAnnotationKey: .init(rawValue: "/SynoSignType")))
            }
            let border = PDFBorder()
            border.lineWidth = 0
            replacement.border = border
            replacement.shouldDisplay = false
            page.removeAnnotation(original)
            page.addAnnotation(replacement)

            let context = try XCTUnwrap(CGContext(data: nil, width: 96, height: 96, bitsPerComponent: 8,
                bytesPerRow: 384, space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
            replacement.draw(with: .mediaBox, in: context)
            let rgba = try XCTUnwrap(context.data).assumingMemoryBound(to: UInt8.self)
            XCTAssertGreaterThan((0..<96 * 96).count { rgba[4 * $0 + 3] != 0 }, 200)
            XCTAssertFalse(replacement.shouldDisplay)
        }
    }
}
