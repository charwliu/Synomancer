import CoreGraphics
import Foundation
import struct GraphicsCore.RasterCanvas
import struct GraphicsCore.Rect2D
import PDFRenderer
import XCTest
@_spi(PDFRendering) import PDFCore

final class StampDisplayTests: XCTestCase {
    @MainActor func testCopiedStampBordersPreserveOriginalArtworkThroughMetalPreviewAndSave() throws {
        PDFMetalDocument.installPageDrawing()
        let artwork = "/Faded gs 0.8 0.1 0.3 rg 2 1 18 8 re f 0.1 0.7 0.4 rg 23 13 12 7 re f"
        let source = try XCTUnwrap(PDFDocument(data: fixture("", annotation: "/Annots [10 0 R 11 0 R]", extraObjects: [
            "<< /Subtype /Stamp /Rect [8 12 48 35] /Name /VendorProof /BS << /W 3 /S /D /D [3 2] >> /AP << /N 12 0 R >> >>",
            "<< /Subtype /Stamp /Rect [8 38 48 61] /Name /Signature /ReaddleSignType 1 /Border [0 0 0 [3 2]] /AP << /N 12 0 R >> >>",
            "<< /Type /XObject /Subtype /Form /BBox [0 0 40 23] /Resources << /ExtGState << /Faded << /ca 0.65 >> >> >> /Length \(artwork.utf8.count) >>\nstream\n\(artwork)\nendstream"
        ])))
        let originalPage = try XCTUnwrap(source.page(at: 0))
        XCTAssertEqual(originalPage.annotations.count, 2)

        func pixels(_ annotation: PDFAnnotation, on page: PDFPage) throws -> Data {
            let preview = page.rasterPreview(for: .mediaBox, crop: try PDFGeometry.rect(annotation.bounds),
                                             foreground: { [annotation] }, overlaysOnly: true)
            var canvas = try RasterCanvas(width: 40, height: 23)
            try preview.draw(into: &canvas, frame: Rect2D(x: 0, y: 0, width: 40, height: 23), opaque: false)
            return try canvas.pixels().bytes
        }

        for (index, original) in originalPage.annotations.enumerated() {
            let border = try XCTUnwrap(original.border)
            XCTAssertEqual(border.lineWidth, index == 0 ? 3 : 0)
            XCTAssertEqual(border.style, .dashed)
            XCTAssertEqual(original.isHandwrittenSignature, index == 1)
            let expected = try pixels(original, on: originalPage)
            XCTAssertTrue(stride(from: 3, to: expected.count, by: 4).contains { expected[$0] != 0 })

            let target = try XCTUnwrap(PDFDocument(data: fixture("")))
            let page = try XCTUnwrap(target.page(at: 0))
            let copy = try XCTUnwrap(original.copy() as? PDFAnnotation)
            copy.bounds = original.bounds.offsetBy(dx: 9, dy: 5)
            page.addAnnotation(copy)
            XCTAssertEqual(try pixels(copy, on: page), expected)

            let reopened = try XCTUnwrap(PDFDocument(data: target.serialized()))
            let reopenedPage = try XCTUnwrap(reopened.page(at: 0))
            let saved = try XCTUnwrap(reopenedPage.annotations.first)
            XCTAssertEqual(saved.bounds, copy.bounds)
            XCTAssertEqual(saved.isHandwrittenSignature, original.isHandwrittenSignature)
            XCTAssertTrue(saved.hasAppearanceStream)
            XCTAssertEqual(try pixels(saved, on: reopenedPage), expected)
        }
    }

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

            for scale in [1, 48] {
                // At high zoom, a page-sized raster exceeds the Metal bitmap
                // budget. The stamp's own rectangle still fits.
                let width = 96 * scale
                let height = 80 * scale
                let painted = try autoreleasepool {
                    let context = try XCTUnwrap(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                        bytesPerRow: 4 * width, space: CGColorSpaceCreateDeviceRGB(),
                        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
                    context.scaleBy(x: CGFloat(scale), y: CGFloat(scale))
                    replacement.draw(with: .mediaBox, in: context)
                    let rgba = try XCTUnwrap(context.data).assumingMemoryBound(to: UInt8.self)
                    return stride(from: 0, to: width * height, by: scale * 11).contains { rgba[4 * $0 + 3] != 0 }
                }
                XCTAssertTrue(painted, " stamp at \(scale) pixels per point")
            }
            XCTAssertFalse(replacement.shouldDisplay)
        }
    }
}
